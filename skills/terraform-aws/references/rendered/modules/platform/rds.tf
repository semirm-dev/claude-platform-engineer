resource "aws_db_subnet_group" "pg" {
  name       = "${var.env}-pg"
  subnet_ids = local.database_subnets
}

resource "aws_security_group" "pg" {
  name_prefix = "${var.env}-pg-"
  description = "Postgres, reachable from the cluster only"
  vpc_id      = local.vpc_id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "pg" {
  security_group_id            = aws_security_group.pg.id
  referenced_security_group_id = aws_eks_cluster.eks.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_db_parameter_group" "pg" {
  name_prefix = "${var.env}-pg-"
  family      = "postgres16"

  parameter {
    name  = "rds.force_ssl" # TLS only
    value = "1"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# New with every rebuild of the env, so its final snapshot doesn't clash with the last one's.
resource "random_id" "pg_snapshot" {
  byte_length = 4
}

resource "aws_db_instance" "pg" {
  identifier     = "${var.env}-pg"
  engine         = "postgres"
  engine_version = "16" # minor versions follow automatically
  instance_class = var.ha ? "db.m7g.large" : "db.t4g.medium"
  multi_az       = var.ha # a standby in another zone

  storage_type          = "gp3"
  allocated_storage     = 50
  max_allocated_storage = 500 # grows by itself up to here
  storage_encrypted     = true

  username                    = "postgres"
  manage_master_user_password = true # generated and rotated in Secrets Manager, never in the state

  db_subnet_group_name   = aws_db_subnet_group.pg.name
  vpc_security_group_ids = [aws_security_group.pg.id]
  parameter_group_name   = aws_db_parameter_group.pg.name
  publicly_accessible    = false

  backup_retention_period = var.prod ? 30 : 7 # days, with point-in-time recovery
  backup_window           = "02:00-02:30"
  maintenance_window      = "sun:03:00-sun:04:00"
  copy_tags_to_snapshot   = true

  performance_insights_enabled = true # slow-query and load breakdown, 7 days are free

  deletion_protection       = true
  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.env}-pg-final-${random_id.pg_snapshot.hex}"
}

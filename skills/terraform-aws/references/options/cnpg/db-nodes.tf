# Dedicated, tainted nodes so Postgres doesn't fight app pods for CPU, memory and disk I/O.
# One per zone: 3 with HA (one per replica), 1 without.
resource "aws_eks_node_group" "postgres" {
  count           = local.node_zones
  node_group_name = "postgres-${count.index + 1}"
  cluster_name    = aws_eks_cluster.eks.name
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = [local.private_subnets[count.index]]
  version         = aws_eks_cluster.eks.version
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = [var.db_machine_type]

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  scaling_config {
    min_size     = 1
    max_size     = 1
    desired_size = 1
  }

  update_config {
    max_unavailable = 1
  }

  node_repair_config {
    enabled = true
  }

  taint {
    key    = "dedicated"
    value  = "postgres"
    effect = "NO_SCHEDULE"
  }

  labels = {
    workload = "postgres"
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.vpc_cni,
    aws_eks_addon.before_nodes,
    aws_route.private, # nodes need the NAT route to pull images and join
    aws_route_table_association.private,
  ]
}

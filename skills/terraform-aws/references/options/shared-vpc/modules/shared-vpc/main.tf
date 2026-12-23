# One env's network in the network account, shared with that env's account.

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

variable "env" {
  description = "Environment name, e.g. dev or prod. Starts the names of this env's network resources."
  type        = string
}

variable "account_id" {
  description = "The env's account, which gets to use the subnets."
  type        = string
}

variable "account" {
  description = "The env's account name, the start of bucket names."
  type        = string
}

variable "region" {
  description = "AWS region every env shares, e.g. eu-west-1."
  type        = string
}

variable "env_cidr" {
  description = "One block (/16 to /19) per env per region. The module cuts it up with cidrsubnet()."
  type        = string
}

variable "ha" {
  description = "true: a NAT gateway per zone. false: one."
  type        = bool
}

variable "prod" {
  description = "true: production. Keeps flow logs longer."
  type        = bool
}

locals {
  # Offsets are relative to env_cidr, of any size; the comments show a /16. One subnet per zone.
  cidr = {
    private       = [for i in range(3) : cidrsubnet(var.env_cidr, 2, i)]       # x.x.0.0/18, x.x.64.0/18, x.x.128.0/18
    public        = [for i in range(3) : cidrsubnet(var.env_cidr, 6, 48 + i)]  # x.x.192.0/22, ...
    database      = [for i in range(3) : cidrsubnet(var.env_cidr, 6, 52 + i)]  # x.x.208.0/22, ...
    control_plane = [for i in range(3) : cidrsubnet(var.env_cidr, 8, 224 + i)] # x.x.224.0/24, ...
  }
}

# ---------------------------------------------------------------- VPC + subnets

# The zones EKS can't put a control plane in are left out.
data "aws_availability_zones" "this" {
  state            = "available"
  exclude_zone_ids = ["use1-az3", "cac1-az3"]

  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

locals {
  zones = slice(sort(data.aws_availability_zones.this.names), 0, 3)
}

resource "aws_vpc" "vpc" {
  cidr_block           = var.env_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "${var.env}-vpc" }
}

# Nodes and pods. No public IPs; they go out through NAT.
resource "aws_subnet" "private" {
  count             = 3
  availability_zone = local.zones[count.index]
  vpc_id            = aws_vpc.vpc.id
  cidr_block        = local.cidr.private[count.index]

  tags = {
    Name                              = "${var.env}-private-${local.zones[count.index]}"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# Load balancers and NAT gateways only.
resource "aws_subnet" "public" {
  count             = 3
  availability_zone = local.zones[count.index]
  vpc_id            = aws_vpc.vpc.id
  cidr_block        = local.cidr.public[count.index]

  tags = {
    Name                     = "${var.env}-public-${local.zones[count.index]}"
    "kubernetes.io/role/elb" = "1"
  }
}

# Where the EKS control plane reaches into the VPC. Own subnets, so pods can't use up the IPs
# a cluster upgrade needs. No route table of their own: the VPC's main one only routes locally.
resource "aws_subnet" "control_plane" {
  count             = 3
  availability_zone = local.zones[count.index]
  vpc_id            = aws_vpc.vpc.id
  cidr_block        = local.cidr.control_plane[count.index]

  tags = { Name = "${var.env}-control-plane-${local.zones[count.index]}" }
}

# RDS. Only routed inside the VPC, like the control plane subnets.
resource "aws_subnet" "database" {
  count             = 3
  availability_zone = local.zones[count.index]
  vpc_id            = aws_vpc.vpc.id
  cidr_block        = local.cidr.database[count.index]

  tags = { Name = "${var.env}-database-${local.zones[count.index]}" }
}

# The default security group allows traffic between its members. Emptied, so nothing
# that lands in it by accident can talk to anything.
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.vpc.id
}

# ---------------------------------------------------------------- Routes + NAT

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.vpc.id

  tags = { Name = "${var.env}-igw" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.vpc.id

  tags = { Name = "${var.env}-public" }
}

resource "aws_route" "public" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.igw.id
}

resource "aws_route_table_association" "public" {
  count          = 3
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# One NAT gateway per zone with HA, so a zone outage doesn't cut the others off. One otherwise.
resource "aws_eip" "nat" {
  count  = var.ha ? 3 : 1
  domain = "vpc"

  tags = { Name = "${var.env}-nat-${count.index}" }

  lifecycle {
    prevent_destroy = true # partners allowlist these; a new IP breaks their firewall rules
  }
}

resource "aws_nat_gateway" "nat" {
  count         = var.ha ? 3 : 1
  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id

  tags = { Name = "${var.env}-nat-${local.zones[count.index]}" }

  depends_on = [aws_internet_gateway.igw]
}

resource "aws_route_table" "private" {
  count  = 3
  vpc_id = aws_vpc.vpc.id

  tags = { Name = "${var.env}-private-${local.zones[count.index]}" }
}

resource "aws_route" "private" {
  count                  = 3
  route_table_id         = aws_route_table.private[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.nat[var.ha ? count.index : 0].id
}

resource "aws_route_table_association" "private" {
  count          = 3
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

# Free, and keeps S3 traffic (image layers, backups) off the NAT gateways, which bill per GB.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.vpc.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = aws_route_table.private[*].id

  tags = { Name = "${var.env}-s3" }
}

# ---------------------------------------------------------------- Flow logs

# Who talked to whom, for investigations. S3 is much cheaper than CloudWatch for this.
resource "aws_s3_bucket" "flow_logs" {
  bucket = "${var.account}-flow-logs"
}

resource "aws_s3_bucket_public_access_block" "flow_logs" {
  bucket                  = aws_s3_bucket.flow_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "flow_logs" {
  bucket = aws_s3_bucket.flow_logs.id

  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration {
      days = var.prod ? 90 : 30
    }
  }
}

data "aws_iam_policy_document" "flow_logs" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.flow_logs.arn}/*"]
    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [aws_vpc.vpc.owner_id]
    }
  }
  statement {
    actions   = ["s3:GetBucketAcl", "s3:ListBucket"]
    resources = [aws_s3_bucket.flow_logs.arn]
    principals {
      type        = "Service"
      identifiers = ["delivery.logs.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [aws_vpc.vpc.owner_id]
    }
  }
}

resource "aws_s3_bucket_policy" "flow_logs" {
  bucket = aws_s3_bucket.flow_logs.id
  policy = data.aws_iam_policy_document.flow_logs.json

  depends_on = [aws_s3_bucket_public_access_block.flow_logs]
}

resource "aws_flow_log" "vpc" {
  vpc_id                   = aws_vpc.vpc.id
  traffic_type             = "ALL"
  log_destination_type     = "s3"
  log_destination          = aws_s3_bucket.flow_logs.arn
  max_aggregation_interval = 600

  tags = { Name = "${var.env}-vpc" }

  depends_on = [aws_s3_bucket_policy.flow_logs]
}

# ---------------------------------------------------------------- Share with the env account

# The env account can create clusters, load balancers and databases in the subnets, but can't
# change the network. Routes, NAT and flow logs stay here.
resource "aws_ram_resource_share" "env" {
  name                      = "${var.env}-subnets"
  allow_external_principals = false # only accounts in your organization
}

resource "aws_ram_principal_association" "env" {
  principal          = var.account_id
  resource_share_arn = aws_ram_resource_share.env.arn
}

resource "aws_ram_resource_association" "subnets" {
  for_each = merge(
    { for i, s in aws_subnet.private : "private-${i}" => s.arn },
    { for i, s in aws_subnet.public : "public-${i}" => s.arn },
    { for i, s in aws_subnet.control_plane : "control-plane-${i}" => s.arn },
    { for i, s in aws_subnet.database : "database-${i}" => s.arn },
  )
  resource_arn       = each.value
  resource_share_arn = aws_ram_resource_share.env.arn
}

# Give these to partners who need to allowlist your egress.
output "nat_ips" {
  value = aws_eip.nat[*].public_ip
}

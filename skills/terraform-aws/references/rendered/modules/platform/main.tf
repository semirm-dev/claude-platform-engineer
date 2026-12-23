terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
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

locals {
  vpc_id                = aws_vpc.vpc.id
  private_subnets       = aws_subnet.private[*].id
  control_plane_subnets = aws_subnet.control_plane[*].id
  database_subnets      = aws_subnet.database[*].id
}

resource "aws_budgets_budget" "env" {
  count        = var.budget_amount == null ? 0 : 1
  name         = "${var.env}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.budget_amount)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = [50, 90, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = var.alert_emails
    }
  }
}

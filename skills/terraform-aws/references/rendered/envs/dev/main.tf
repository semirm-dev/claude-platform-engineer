terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket       = "acme-tfstate"
    key          = "platform/dev.tfstate"
    region       = "eu-west-1"
    profile      = "acme-ops"
    use_lockfile = true # one apply at a time; S3 has no locking without this
  }
}

provider "aws" {
  region  = "eu-west-1"
  profile = "acme-dev"

  # Set on every resource that takes tags, so billing and inventory can filter by them.
  # Add team, cost-center, ... as your org needs.
  default_tags {
    tags = {
      env        = "dev"
      platform   = "acme"
      managed-by = "terraform"
    }
  }
}

module "platform" {
  source = "../../modules/platform"

  env                = "dev"
  account            = "acme-dev"
  region             = "eu-west-1"
  env_cidr           = "10.10.0.0/17"
  ha                 = false
  prod               = false
  kubernetes_version = "1.36"
  kubectl_cidrs      = ["203.0.113.0/24"]
  node_machine_types = ["t3a.xlarge"]
  node_spot          = false
  node_min           = 2
  node_max           = 4
  domain             = "app.dev.example.com"
}

output "cluster_name" {
  value = module.platform.cluster_name
}

output "vpc_id" {
  value = module.platform.vpc_id
}

output "nat_ips" {
  value = module.platform.nat_ips
}

output "db_endpoint" {
  value = module.platform.db_endpoint
}

output "db_secret_arn" {
  value = module.platform.db_secret_arn
}

output "cert_dns_record" {
  value = module.platform.cert_dns_record
}

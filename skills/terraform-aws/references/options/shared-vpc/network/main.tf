# The network account for Shared VPC: every env's network lives here. Apply before envs/.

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
    key          = "network.tfstate"
    region       = "eu-west-1"
    profile      = "acme-ops"
    use_lockfile = true # one apply at a time; S3 has no locking without this
  }
}

provider "aws" {
  region  = "eu-west-1"
  profile = "acme-net"

  default_tags {
    tags = {
      platform   = "acme"
      managed-by = "terraform"
    }
  }
}

# Only used to look up dev's account ID.
provider "aws" {
  alias   = "dev"
  region  = "eu-west-1"
  profile = "acme-dev"
}

data "aws_caller_identity" "dev" {
  provider = aws.dev
}

module "dev" {
  source = "../modules/shared-vpc"

  env        = "dev"
  account_id = data.aws_caller_identity.dev.account_id
  account    = "acme-net-dev"
  region     = "eu-west-1"
  env_cidr   = "10.10.0.0/17"
  ha         = false
  prod       = false
}

# Give these to partners who need to allowlist your egress.
output "nat_ips_dev" {
  value = module.dev.nat_ips
}

# Only used to look up prod's account ID.
provider "aws" {
  alias   = "prod"
  region  = "eu-west-1"
  profile = "acme-prod"
}

data "aws_caller_identity" "prod" {
  provider = aws.prod
}

module "prod" {
  source = "../modules/shared-vpc"

  env        = "prod"
  account_id = data.aws_caller_identity.prod.account_id
  account    = "acme-net-prod"
  region     = "eu-west-1"
  env_cidr   = "10.20.0.0/18"
  ha         = true
  prod       = true
}

# Give these to partners who need to allowlist your egress.
output "nat_ips_prod" {
  value = module.prod.nat_ips
}

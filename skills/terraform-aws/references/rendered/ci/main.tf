# What lets GitHub Actions push images to ECR in acme-ops, with no access keys. Apply once,
# after the bootstrap created the repositories. Its own root, so it stays when an env is destroyed.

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
    key          = "ci.tfstate"
    region       = "eu-west-1"
    profile      = "acme-ops"
    use_lockfile = true # one apply at a time; S3 has no locking without this
  }
}

provider "aws" {
  region  = "eu-west-1"
  profile = "acme-ops"

  default_tags {
    tags = {
      platform   = "acme"
      managed-by = "terraform"
    }
  }
}

# How GitHub names the repo in its tokens. Repos created, renamed or transferred after 15 July 2026
# have IDs in it (repo:owner@123/name@456), so STEPS.md looks it up into terraform.tfvars.
variable "github_subject" {
  type = string

  validation {
    condition     = replace(var.github_subject, "/@[0-9]+/", "") == "repo:acme/app"
    error_message = "Must be repo:acme/app, with or without @<id> after each name. See the GitHub Actions step in STEPS.md."
  }
}

data "aws_caller_identity" "ops" {}

# An account has one provider per URL: if acme-ops already has it, import it instead (see STEPS.md)
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# Only app.yaml on main of this one repo can assume the role. Pull requests, forks and every
# other workflow, in this repo too, are rejected here.
data "aws_iam_policy_document" "ci_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_subject}:ref:refs/heads/main"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:job_workflow_ref"
      values   = ["acme/app/.github/workflows/app.yaml@refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "ci" {
  name                 = "github-ci"
  assume_role_policy   = data.aws_iam_policy_document.ci_trust.json
  max_session_duration = 3600
}

# Push to the apps/ repositories, nothing else in the account
resource "aws_iam_role_policy" "ci" {
  name = "push-apps"
  role = aws_iam_role.ci.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability",
          "ecr:BatchGetImage",
          "ecr:CompleteLayerUpload",
          "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload",
          "ecr:PutImage",
          "ecr:UploadLayerPart",
        ]
        Resource = "arn:aws:ecr:eu-west-1:${data.aws_caller_identity.ops.account_id}:repository/apps/*"
      },
    ]
  })
}

output "ci_role_arn" {
  value = aws_iam_role.ci.arn
}

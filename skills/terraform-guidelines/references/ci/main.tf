# What lets GitHub Actions run Terraform in one account, with no access keys.
# Applied by hand, once per account: the pipeline must not be able to change its own access.

terraform {
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # bucket comes from `-backend-config=bucket=...`
  backend "s3" {
    key          = "ci.tfstate"
    region       = "eu-central-1"
    use_lockfile = true
  }
}

variable "env" {
  type = string
}

variable "github_environment" {
  type = string
}

# How GitHub names the repo in its tokens, like repo:acme/infra or repo:acme@123/infra@456
variable "github_sub" {
  type = string
}

locals {
  state_bucket = "arn:aws:s3:::acme-${var.env}-tfstate"
  state        = "${local.state_bucket}/platform.tfstate"

  # Pull requests and main can plan. Only a job in the GitHub environment can apply.
  trust = {
    plan  = ["${var.github_sub}:pull_request", "${var.github_sub}:ref:refs/heads/main"]
    apply = ["${var.github_sub}:environment:${var.github_environment}"]
  }
}

provider "aws" {
  region = "eu-central-1"

  default_tags {
    tags = {
      env        = var.env
      platform   = "acme"
      managed-by = "terraform"
    }
  }
}

# An account holds one per URL. If it's already there, import it.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "trust" {
  for_each = local.trust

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
      values   = each.value
    }
  }
}

resource "aws_iam_role" "ci" {
  for_each = local.trust

  name                 = "terraform-${each.key}"
  assume_role_policy   = data.aws_iam_policy_document.trust[each.key].json
  max_session_duration = each.key == "apply" ? 7200 : 3600
}

# Plan: read settings, but not data. A pull request can run its own code with this role.
resource "aws_iam_role_policy_attachment" "plan" {
  role       = aws_iam_role.ci["plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "plan" {
  statement {
    effect        = "Deny"
    actions       = ["s3:GetObject*"]
    not_resources = [local.state]
  }

  statement {
    effect = "Deny"
    actions = [
      "athena:GetQueryResults",
      "dynamodb:BatchGetItem",
      "dynamodb:GetItem",
      "dynamodb:GetRecords",
      "dynamodb:Query",
      "dynamodb:Scan",
      "kinesis:GetRecords",
      "logs:FilterLogEvents",
      "logs:GetLogEvents",
      "logs:GetQueryResults",
      "secretsmanager:GetSecretValue",
      "sqs:ReceiveMessage",
      "ssm:GetParameter*",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "plan" {
  name   = "no-data"
  role   = aws_iam_role.ci["plan"].id
  policy = data.aws_iam_policy_document.plan.json
}

# Apply: the state, and only what modules/platform creates. Extend it together with the module,
# and don't allow iam:* on terraform-* roles.
data "aws_iam_policy_document" "apply" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [local.state_bucket]
  }

  statement {
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = [local.state, "${local.state}.tflock"]
  }

  statement {
    actions   = ["s3:DeleteObject"]
    resources = ["${local.state}.tflock"]
  }

  statement {
    actions = [
      "s3:CreateBucket",
      "s3:GetAccelerateConfiguration",
      "s3:GetBucket*",
      "s3:GetEncryptionConfiguration",
      "s3:GetLifecycleConfiguration",
      "s3:GetReplicationConfiguration",
      "s3:ListBucket",
      "s3:ListTagsForResource",
      "s3:PutBucketPublicAccessBlock",
      "s3:PutBucketTagging",
      "s3:PutBucketVersioning",
      "s3:PutLifecycleConfiguration",
      "s3:TagResource",
      "s3:UntagResource",
    ]
    resources = ["arn:aws:s3:::acme-${var.env}-uploads"]
  }
}

resource "aws_iam_role_policy" "apply" {
  name   = "platform"
  role   = aws_iam_role.ci["apply"].id
  policy = data.aws_iam_policy_document.apply.json
}

output "plan_role" {
  value = aws_iam_role.ci["plan"].arn
}

output "apply_role" {
  value = aws_iam_role.ci["apply"].arn
}

---
name: terraform-aws
description: The user's rules for Terraform on AWS - EKS with access entries and Pod Identity, small node roles with IMDS hop limit 1, add-ons ordered before nodes, Secrets encrypted with KMS, per-zone subnets and NAT, S3 gateway endpoint, flow logs to S3, RDS with managed master password and deletion protection, one account per env, and keyless GitHub Actions through an OIDC provider and a pinned trust policy. Use this whenever the code has aws_* resources or the task involves EKS, IAM roles or policies, RDS, ECR, VPC networking or an AWS account layout.
---

# Terraform on AWS

> **Not yet proven on a real account.** These rules and the example pass `terraform validate` but were never applied. When you rely on one, check the provider docs for that resource and tell the user what you couldn't confirm. Remove this note once a real project has applied it.

Working code: `references/rendered/`, a two-env plan (dev, prod with HA, RDS Postgres, HTTPS). Start at `envs/prod/main.tf`, then `modules/platform/eks.tf`. `STEPS.md` has the bootstrap and "Before you go live".

## Accounts and bootstrap

- One account per env (`<prefix>-<env>`) plus ops for state and the ECR registry, under an organization. The state bucket is versioned with public access blocked, created at bootstrap.
- Provider `default_tags { tags = { env, platform, managed-by } }`; turn them on as cost allocation tags.
- One ECR registry in ops serves every env, so prod runs the image stg tested.

## Network

- One VPC per env (max `/16`), subnets per zone: private (nodes and pods share them), public (load balancers and NAT only), control plane (own subnets so pods can't use up the IPs an upgrade needs), database (routed only inside the VPC).
- Leave out zones EKS can't place a control plane in.
- `aws_default_security_group` emptied: nothing that lands in it by accident talks to anything.
- One NAT gateway per zone with HA (a zone outage doesn't cut the others off), one otherwise. Private route tables `depends_on` NAT before nodes start.
- `aws_vpc_endpoint` for S3 (gateway, free): image layers and backups stay off NAT, which bills per GB.
- VPC flow logs to S3 (much cheaper than CloudWatch), with a lifecycle rule.

## EKS cluster

- `access_config.authentication_mode = "API"`: access entries in IAM, not the `aws-auth` ConfigMap. `bootstrap_cluster_creator_admin_permissions = true` makes whoever runs the first apply admin.
- `endpoint_private_access = true`; public access only with `public_access_cidrs = var.kubectl_cidrs` (never `0.0.0.0/0`), gated by IAM.
- `deletion_protection = true`. Control plane log group created by Terraform with `retention_in_days` (EKS would keep logs forever).
- `encryption_config` for Secrets with a customer KMS key. **Open question:** the reference keeps the key in the env root; the alternative is `shared/`. Ask before touching the key. The cluster role's policy allows `kms:Encrypt`, `kms:Decrypt`, `kms:ListGrants`, `kms:DescribeKey` on **that key's ARN**, not `*`.
- `upgrade_policy.support_type = "STANDARD"`: EKS upgrades at end of standard support instead of charging 6x for extended.
- Add-ons with versions from `aws_eks_addon_version` (default for the cluster version). `vpc-cni` (`enableNetworkPolicy`, `ENABLE_PREFIX_DELEGATION`), `kube-proxy` and `eks-pod-identity-agent` **before** the node groups; `coredns` and `ebs-csi` after.

## Nodes

- Launch template with `http_put_response_hop_limit = 1` so pods can't reach the node's instance credentials. Pods with `hostNetwork` still can, so app namespaces also need the `baseline` label (see `terraform-guidelines`).
- Node role: `AmazonEKSWorkerNodePolicy`, `AmazonEC2ContainerRegistryPullOnly`, and nothing an app needs.
  - **Open question, ask before any node change:** the reference also attaches `AmazonEKS_CNI_Policy` to this role. The alternative is to move it to the `aws-node` service account via Pod Identity. Any change that adds, edits or reuses the node role or a node group lists this under "Needs your decision".
- One managed node group per zone so the cluster autoscaler can add a node where a pod's EBS volume is.

## Pod identity

- EKS Pod Identity: role trusting `pods.eks.amazonaws.com` with `sts:AssumeRole` and `sts:TagSession`, plus `aws_eks_pod_identity_association` for namespace + service account. No access keys, no annotations in Git.
- Controllers (EBS CSI, cluster autoscaler, AWS Load Balancer Controller) each get their own role. The LBC policy is pinned to the controller version (`lbc-policy.json`); take the new one when you upgrade.

## EC2, other accounts and people

- **EC2:** a role trusting `ec2.amazonaws.com`, wrapped in an `aws_iam_instance_profile`, set as `iam_instance_profile` on the instance. Everything on that instance gets the role.
- **Another account needs a yes from both sides:** our role trusts their role's ARN (not `:root`, which leaves the choice to their admin), and their role is allowed `sts:AssumeRole` on ours. Same for a shared resource: a policy on the resource (like the ECR repository policy) and one on the caller.
- **People:** IAM Identity Center (`aws_ssoadmin_permission_set` + `aws_ssoadmin_account_assignment` to a group), not IAM users. For kubectl, an EKS access entry on the role it creates.

## RDS

- `manage_master_user_password = true`: generated and rotated in Secrets Manager, never in state.
- `storage_encrypted = true`, `publicly_accessible = false`, database subnets only, a security group allowing the port from the cluster only.
- `deletion_protection = true`, `skip_final_snapshot = false`, Multi-AZ with HA, 30-day backups in prod.

## Keyless CI

Example: `references/rendered/ci/main.tf` and `references/rendered/.github/workflows/app.yaml`.

- `aws_iam_openid_connect_provider` for `https://token.actions.githubusercontent.com`, in its own `ci/` root (or a shared one with the ECR repository). An account holds one provider per URL: if ops already has it, `import` it.
- The role's trust policy checks `sub` **and** `job_workflow_ref`: one repo, `main`, one workflow file. Checking only `aud` lets any GitHub repo assume it.
- **`sub` comes from GitHub, not from the repo name.** The example takes it as `var.github_subject`, looked up with the `gh api` command in `STEPS.md` into `ci/terraform.tfvars` (not in the example, it differs per repo) and checked by the variable's validation. Repos created, renamed or transferred after 15 July 2026 have IDs in it (`repo:owner@123/name@456`), and a hardcoded `repo:owner/name` rejects them.
- Allow `ecr:PutImage` (and the layer upload actions) on the one repository ARN. The example allows `apps/*`, because ECR has one repository per image; narrow it if the repo ships one app. Only `ecr:GetAuthorizationToken` needs `*`.

## Open questions (more than one good answer)

If your change creates, edits or reuses a resource named in one of these, list that question under "Needs your decision" in your report, with both options. Don't pick one silently.

- **`AmazonEKS_CNI_Policy` on the node role** (`aws_iam_role.node`, any node group using it). The reference attaches it; the alternative is to give it to the `aws-node` service account via Pod Identity so nodes can't change network interfaces.
- **Where the EKS KMS key lives** (`aws_kms_key`, `encryption_config`). The reference keeps it in the env root; the alternative puts keys, registry, CI role and backups in a `shared/` root that outlives the cluster.

## Review checklist

- `0.0.0.0/0` in `public_access_cidrs`; nodes with public IPs
- IMDS hop limit above 1; app permissions on the node role
- IAM policies with `Resource = "*"` beyond `ecr:GetAuthorizationToken`; KMS permissions not scoped to the key
- `aws-auth` ConfigMap instead of access entries; static access keys anywhere
- OIDC trust policy checking only `aud`, `sub` without `job_workflow_ref`, or a `sub` format the repo doesn't send
- RDS public, unencrypted, without deletion protection, or with a password in variables/state
- add-ons not ordered before node groups; no log retention on the control plane log group
- missing S3 gateway endpoint; single NAT with HA

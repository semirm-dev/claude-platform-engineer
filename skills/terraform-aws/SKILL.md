---
name: terraform-aws
description: The user's rules for Terraform on AWS - EKS with access entries and Pod Identity, small node roles with IMDS hop limit 1, add-ons ordered before nodes, Secrets encrypted with KMS, per-zone subnets and NAT, S3 gateway endpoint, flow logs to S3, RDS with managed master password and deletion protection, one account per env, Shared VPC through RAM, Spot nodes, Postgres or MySQL in the cluster (CloudNativePG, MOCO), and keyless GitHub Actions through an OIDC provider and a pinned trust policy. Use this whenever the code has aws_* resources or the task involves EKS, IAM roles or policies, RDS, ECR, VPC networking or an AWS account layout.
---

# Terraform on AWS

> **Not yet proven on a real account.** These rules and the example pass `terraform validate` but were never applied. When you rely on one, check the provider docs for that resource and tell the user what you couldn't confirm. Remove this note once a real project has applied it.

Working code: `references/rendered/`, a two-env plan (dev, prod with HA, RDS Postgres, HTTPS). Start at `envs/prod/main.tf`, then `modules/platform/eks.tf`. `STEPS.md` has the bootstrap and "Before you go live". `references/options/` has what to add for CloudNativePG, MOCO or a Shared VPC.

## Accounts and bootstrap

- One account per env (`<prefix>-<env>`) plus ops for state and the ECR registry, under an organization. The state bucket is versioned with public access blocked, created at bootstrap.
- Provider `default_tags { tags = { env, platform, managed-by } }`; turn them on as cost allocation tags.
- Turn on CloudTrail and GuardDuty for the whole organization, outside the env roots.
- Budget: `aws_budgets_budget` in the module, `count` 0 without an amount.
- One ECR registry in ops serves every env, so prod runs the image stg tested.

## Network

- One VPC per env (max `/16`), subnets per zone: private (nodes and pods share them), public (load balancers and NAT only), control plane (own subnets so pods can't use up the IPs an upgrade needs), database (routed only inside the VPC).
- Leave out zones EKS can't place a control plane in.
- `aws_default_security_group` emptied: nothing that lands in it by accident talks to anything.
- One NAT gateway per zone with HA (a zone outage doesn't cut the others off), one otherwise. Private route tables `depends_on` NAT before nodes start.
- `aws_vpc_endpoint` for S3 (gateway, free): image layers and backups stay off NAT, which bills per GB.
- VPC flow logs to S3 (much cheaper than CloudWatch), with a lifecycle rule.

### Shared VPC (only when asked)

Files: `references/options/shared-vpc/`. A network account owns one VPC per env and shares the subnets with that env's account through RAM. The env can build in them, but can't change routes, NAT or flow logs.

- Once per organization: `aws ram enable-sharing-with-aws-organization`. Keep `allow_external_principals = false`.
- Apply `network/` before the envs. If an env can't find a subnet, the share hasn't arrived yet: wait a minute and apply again.
- **Subnet tags don't cross accounts.** The env looks subnets up by CIDR, and the Gateway needs their IDs in `loadBalancerSubnets`, or the load balancer controller finds none.
- All NAT IPs count against the network account's Elastic IP quota (5 by default).

## EKS cluster

- `access_config.authentication_mode = "API"`: access entries in IAM, not the `aws-auth` ConfigMap. `bootstrap_cluster_creator_admin_permissions = true` makes whoever runs the first apply admin.
- `endpoint_private_access = true`; public access only with `public_access_cidrs = var.kubectl_cidrs` (never `0.0.0.0/0`, and no default, so Terraform stops until it's set), gated by IAM.
- `deletion_protection = true`. Control plane log group created by Terraform with `retention_in_days` (EKS would keep logs forever).
- `encryption_config` with a customer KMS key in the env root, without `prevent_destroy`: the cluster depends on the key and has `deletion_protection`, so a destroy can't take the key first, and AWS keeps a deleted key for 30 days. Since Kubernetes 1.28 it encrypts all API data, so losing it loses the cluster. The cluster role's policy allows `kms:Encrypt`, `kms:Decrypt`, `kms:ListGrants`, `kms:DescribeKey` on **that key's ARN**, not `*`.
- `upgrade_policy.support_type = "STANDARD"`: EKS upgrades at end of standard support instead of charging 6x for extended.
- Add-ons with versions from `aws_eks_addon_version` (default for the cluster version). `vpc-cni` (`enableNetworkPolicy`, `ENABLE_PREFIX_DELEGATION`), `kube-proxy` and `eks-pod-identity-agent` **before** the node groups; `coredns` and `ebs-csi` after.

## Nodes

- Launch template with `http_put_response_hop_limit = 1` so pods can't reach the node's instance credentials. Pods with `hostNetwork` still can, so app namespaces also need the `baseline` label (see `terraform-guidelines`).
- Node role: `AmazonEKSWorkerNodePolicy`, `AmazonEC2ContainerRegistryPullOnly`, and nothing an app needs.
  - Not `AmazonEKS_CNI_Policy`: give it to the `aws-node` service account with a `pod_identity_association` on the `vpc-cni` add-on, which then `depends_on` `eks-pod-identity-agent`. Otherwise every `hostNetwork` pod can change network interfaces.
- One managed node group per zone so the cluster autoscaler can add a node where a pod's EBS volume is.
- **Spot:** `capacity_type = "SPOT"` with several `instance_types` of the same size, so there's nearly always capacity. EKS doesn't taint Spot nodes, so add `spot=true:NO_SCHEDULE` yourself, plus the on-demand `system` group (see `terraform-guidelines`). `coredns` and `ebs-csi` `depends_on` both groups.

## Pod identity

- EKS Pod Identity: role trusting `pods.eks.amazonaws.com` with `sts:AssumeRole` and `sts:TagSession`, plus `aws_eks_pod_identity_association` for namespace + service account. No access keys, no annotations in Git.
- Controllers (EBS CSI, cluster autoscaler, AWS Load Balancer Controller) each get their own role. The LBC policy is pinned to the controller version (`lbc-policy.json`); take the new one when you upgrade.

## HTTPS entrypoint

- The AWS Load Balancer Controller's Gateway API, one public Gateway per cluster, `targetType: ip`, and an `sslPolicy` with TLS 1.2 as the minimum. Take the new `lbc-policy.json` **and** apply the new CRDs by hand when you upgrade it: Helm does neither.
- `aws_acm_certificate` with DNS validation and `create_before_destroy`. The controller finds it by hostname.
- Only namespaces labelled `public-gateway=allowed` can attach routes to the public Gateway. The label is a review step: whatever is in that namespace can be published.

## EC2, other accounts and people

- **EC2:** a role trusting `ec2.amazonaws.com`, wrapped in an `aws_iam_instance_profile`, set as `iam_instance_profile` on the instance. Everything on that instance gets the role.
- **Another account needs a yes from both sides:** our role trusts their role's ARN (not `:root`, which leaves the choice to their admin), and their role is allowed `sts:AssumeRole` on ours. Same for a shared resource: a policy on the resource (like the ECR repository policy) and one on the caller.
- **People:** IAM Identity Center (`aws_ssoadmin_permission_set` + `aws_ssoadmin_account_assignment` to a group), not IAM users. For kubectl, an EKS access entry on the role it creates.

## RDS

- `manage_master_user_password = true`: generated and rotated in Secrets Manager, never in state.
- `storage_encrypted = true`, `publicly_accessible = false`, database subnets only, a security group allowing the port from the cluster only.
- `deletion_protection = true`, `skip_final_snapshot = false`, Multi-AZ with HA, 30-day backups in prod.
- A `random_id` in `final_snapshot_identifier`: with a fixed name the second teardown fails, because the first one's snapshot has it. `name_prefix` on a security group with `create_before_destroy`, for the same reason.
- Automated backups stay in the region and go with the instance. Copying them to a second region (`aws_db_instance_automated_backups_replication`) costs extra: suggest it for prod, don't add it unasked.
- **MySQL:** same rules, port 3306, family `mysql8.4`, and `require_secure_transport = 1` instead of `rds.force_ssl` for TLS only.
- **In the cluster instead:** `references/options/{cnpg,moco}/`. The backup role goes into `local.pod_roles` in `pod-identity.tf`, for service account `db/pg` (CNPG) or `db/mysql-backup` (MOCO). A restore into another namespace needs its own association.

## Upgrades and teardown

- **Kubernetes:** one minor version at a time, least important env first, then the autoscaler's image tag to match. Node images don't update themselves: `aws eks update-nodegroup-version`, every few weeks.
- **Teardown:** delete the Gateway first and wait for its load balancer to go, because Terraform doesn't know it and can't delete the network under it. Then `deletion_protection = false`, apply, destroy. Flow log and backup buckets must be emptied by hand.

## Keyless CI

Example: `references/rendered/ci/main.tf` and `references/rendered/.github/workflows/app.yaml`.

- `aws_iam_openid_connect_provider` for `https://token.actions.githubusercontent.com`, in its own `ci/` root (or a shared one with the ECR repository). An account holds one provider per URL: if ops already has it, `import` it.
- The role's trust policy checks `sub` **and** `job_workflow_ref`: one repo, `main`, one workflow file. Checking only `aud` lets any GitHub repo assume it.
- **`sub` comes from GitHub, not from the repo name.** The example takes it as `var.github_subject`, looked up with the `gh api` command in `STEPS.md` into `ci/terraform.tfvars` (not in the example, it differs per repo) and checked by the variable's validation. Repos created, renamed or transferred after 15 July 2026 have IDs in it (`repo:owner@123/name@456`), and a hardcoded `repo:owner/name` rejects them.
- Allow `ecr:PutImage` (and the layer upload actions) on the one repository ARN. The example allows `apps/*`, because ECR has one repository per image; narrow it if the repo ships one app. Only `ecr:GetAuthorizationToken` needs `*`.

## Review checklist

- `0.0.0.0/0` in `public_access_cidrs`; nodes with public IPs
- IMDS hop limit above 1; app permissions or `AmazonEKS_CNI_Policy` on the node role
- IAM policies with `Resource = "*"` beyond `ecr:GetAuthorizationToken`; KMS permissions not scoped to the key
- `aws-auth` ConfigMap instead of access entries; static access keys anywhere
- OIDC trust policy checking only `aud`, `sub` without `job_workflow_ref`, or a `sub` format the repo doesn't send
- RDS public, unencrypted, without deletion protection, or with a password in variables/state
- add-ons not ordered before node groups; no log retention on the control plane log group
- Spot node groups without a taint; a Shared VPC Gateway without `loadBalancerSubnets`
- missing S3 gateway endpoint; single NAT with HA

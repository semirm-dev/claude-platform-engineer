---
name: terraform-guidelines
description: The user's Terraform guidelines for any cloud - repo layout (one shared module, thin env roots, separate roots for what must outlive an env), remote state, version pinning, default labels/tags, naming, explicit depends_on on IAM grants and APIs, protecting stateful resources, attributes that force replacement, keyless identities and least privilege, and how to verify with fmt, validate, tfdep and plan. Use this whenever writing, reviewing, refactoring or designing ANY Terraform or OpenTofu code, adding a resource or module, laying out a new infrastructure repo, or deciding where a resource's state should live - even if the user doesn't mention guidelines or style.
---

# Terraform guidelines

Infrastructure code is judged by what the next `apply` does on a fresh env and on a live one. Most damage comes from a destroy or replace nobody expected, a grant on the whole project, or a resource that races the API or IAM grant it needs. Write so `plan` is boring.

Validated examples for each cloud live in `~/.claude/skills/terraform-{gcp,aws,azure}/references/rendered/`. The layout below is exactly what they use.

## Layout: one module, thin roots

```
modules/platform/        one module for all envs, one file per thing: network.tf, cluster.tf, database.tf, ingress.tf, backups.tf
envs/<env>/main.tf       backend, provider, default labels, and the module call with that env's sizes and CIDR. Nothing else.
kms/<env>/main.tf        keys that must survive a destroy of the env (GCP key rings can never be deleted)
shared/ or network/      what several envs use or must outlive a cluster: image registry, CI identity, Shared VPC, backups
```

- **Envs differ only in values,** never in code. `dev` and `prod` call the same module; `ha`, `prod`, sizes and CIDR are inputs.
- **A separate root for anything that must outlive the env.** If `terraform destroy` of an env would delete the images, the backups, the CI identity or a key you can't recreate, it lives in its own root.
- **One state per env otherwise.** Network, cluster and database in one root means one apply and no values passed between states. Split only for a reason (another team owns it, slow plans). Start with the database when you do: move it with `removed { lifecycle { destroy = false } }` in the old root and `import` blocks in the new one, and apply only if the plan imports all and destroys nothing.
- **Shared module blast radius:** a change to `modules/platform` hits every env at its next apply. Once live, pin envs to a tag (`source = "git::...//modules/platform?ref=v1.2.0"`) and promote dev → prod.
- **One file per thing** in the module, not `main.tf` with everything. `main.tf` holds APIs/providers-level setup, `variables.tf` and `outputs.tf` the interface.

## State and versions

- Remote backend in the ops project/account, bucket created at bootstrap (not by Terraform), **versioned**, with public access blocked. One `prefix`/`key` per root: `platform/<env>`, `kms/<env>`.
- `required_version` is the lowest version whose features the root uses: `">= 1.6"` baseline, `1.7` for `removed` blocks, `1.11` for `ephemeral` resources and write-only (`*_wo`) arguments. Every provider pinned with `~>` (`version = "~> 7.0"`). Commit `.terraform.lock.hcl`; gitignore `.terraform/`, `*.tfplan`, `*.tfstate*`.
- No secrets in state if you can avoid it: let the cloud generate DB admin passwords into its secret store, or set them outside Terraform.

## Naming and labels

- Resource names start with the env: `"${var.env}-gke"`, `"${var.env}-vpc"`, `"${var.env}-uploads"`. Globally unique names (projects, buckets, storage accounts) use `<prefix>-<env>-<thing>`. Azure storage accounts and container registries allow no hyphens (lowercase letters and digits, storage accounts max 24): `acmedevlogs`.
- Terraform addresses are short and say what it is: `google_container_cluster.gke`, `aws_eks_cluster.eks`.
- Labels/tags on the provider, not per resource: `default_labels` (GCP) / `default_tags` (AWS) / a `tags` local (Azure) with `env`, `platform`, `managed-by = "terraform"`.

## depends_on: what plan can't see

Terraform orders resources by references. It cannot see that a resource needs an **API enabled** or an **IAM grant** that it doesn't reference. Those pass `plan`, often pass `apply` on an old env, and fail on a fresh one.

- Every resource that uses a service gets `depends_on = [<the API enablement>]`.
- Every resource that acts as an identity (node pool, cluster, workload) gets `depends_on` on the grants that identity needs: the node pool waits for the node service account's roles, the cluster waits for the KMS key grant.
- Run `tfdep .` after every change: it flags these. If it isn't installed, check by hand.

## Protect state you can't recreate

- Databases, clusters: `deletion_protection = true` (and the cloud's own delete lock where it has one).
- Static IPs, NAT IPs others allowlisted, buckets with user data: `lifecycle { prevent_destroy = true }` or `force_destroy = false` plus versioning/soft delete.
- APIs: `disable_on_destroy = false`, so destroying one root can't switch off a service another root uses.
- **Know what forces replacement** before changing it: cluster location/zone, subnet and secondary ranges, DB instance names, KMS key names, and most `name` attributes. If `plan` says `must be replaced` on something stateful, stop and tell the user.

## Identity: keyless and least privilege

- **No long-lived keys anywhere:** no service account JSON keys, access keys or client secrets in CI or in Kubernetes. CI uses OIDC federation; pods use the cloud's workload identity.
- **Grant on the one resource,** not the project/account/subscription: `artifactregistry.writer` on the repository, `ecr:PutImage` on the one repository ARN, `AcrPush` on the one registry.
- **Nodes get the minimum** (logs/metrics + image pull). Anything an app needs goes to the app's own identity.
- **Federation trust is pinned** to repo, branch and workflow file, never just the issuer or audience.
- `0.0.0.0/0` on a control plane or admin port is a red flag. Prefer identity-gated endpoints over IP allowlists.

## Verify

From every root you touched:
```bash
terraform fmt -check -recursive
terraform init -backend=false -input=false && terraform validate
tfdep .
tflint            # only if the repo has .tflint.hcl
terraform plan    # only with real credentials and state; read it for replace/destroy
```
Never `apply`, `destroy`, `import`, `state rm/mv` or `force-unlock` unless the user asked. When reporting, say what the next plan should show: adds, changes, and anything replaced or destroyed.

## Review checklist

When reviewing Terraform, flag:
- a destroy or replace of something stateful (DB, cluster, bucket, key, static IP), or an attribute change that forces one
- grants on the project/account/subscription where one resource would do; `*` resources in IAM policies; nodes with more than pull + logs
- long-lived keys or secrets (JSON keys, access keys, client secrets, passwords in variables or manifests)
- federation trust without a repo/branch/workflow condition
- resources using an API or IAM grant they don't `depends_on`
- stateful resources without deletion protection; APIs with `disable_on_destroy` left true
- things that must outlive the env (keys, registry, CI identity, backups) in the env's root
- env roots with logic or resources of their own; envs that differ in code, not values
- unpinned providers, missing `required_version`, local state, unversioned state bucket
- resources without the default labels/tags, names not starting with the env
- `0.0.0.0/0` on control plane or admin access; public IPs on nodes

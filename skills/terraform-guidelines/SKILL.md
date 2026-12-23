---
name: terraform-guidelines
description: The user's Terraform guidelines for any cloud - repo layout (one shared module, thin env roots, separate roots for what must outlive an env), remote state, version pinning, default labels/tags, naming, explicit depends_on on IAM grants and APIs, protecting stateful resources, attributes that force replacement, keyless identities and least privilege, running plan and apply in CI, recovering from a failed apply or stuck state lock, and how to verify with fmt, validate and plan. Use this whenever writing, reviewing, refactoring or designing ANY Terraform or OpenTofu code, adding a resource or module, laying out a new infrastructure repo, or deciding where a resource's state should live - even if the user doesn't mention guidelines or style.
---

# Terraform guidelines

Infrastructure code is judged by what the next `apply` does on a fresh env and on a live one. Most damage comes from a destroy or replace nobody expected, a grant on the whole project, or a resource that races the API or IAM grant it needs. Write so `plan` is boring.

Validated examples for each cloud live in `~/.claude/skills/terraform-{gcp,aws,azure}/references/rendered/`, in the layout below. `references/options/` next to it has the files to add for a database in the cluster (`cnpg/`, `moco/`), a Shared VPC, or GCP budgets.

## Layout: one module, thin roots

```
modules/platform/        one module for all envs, one file per thing: network.tf, cluster.tf, database.tf, ingress.tf, backups.tf
envs/<env>/main.tf       backend, provider, default labels, and the module call with that env's sizes and CIDR. Nothing else.
network/main.tf          Shared VPC only: every env's network, in its own project/account, applied before the envs
billing/main.tf          GCP only: budgets, which need rights on the billing account
kms/<env>/main.tf        keys that must survive a destroy of the env (GCP key rings can never be deleted)
ci/main.tf               what lets GitHub Actions push images: OIDC trust and an identity with push on the registry only
shared/                  what else several envs use or must outlive a cluster: image registry
```

- **Envs differ only in values,** never in code. `dev` and `prod` call the same module; `ha`, `prod`, sizes and CIDR are inputs.
- **A separate root for anything that must outlive the env.** If `terraform destroy` of an env would delete the images, the CI identity or a key you can't recreate, it lives in its own root. Database backups can stay in the env's root if a destroy can't take them: a bucket without `force_destroy` refuses to go while it holds backups, a storage account needs `prevent_destroy`.
- **One state per env otherwise.** Network, cluster and database in one root means one apply and no values passed between states. Split only for a reason (another team owns it, slow plans). Start with the database when you do: move it with `removed { lifecycle { destroy = false } }` in the old root and `import` blocks in the new one, and apply only if the plan imports all and destroys nothing.
- **Shared module blast radius:** a change to `modules/platform` hits every env at its next apply. Once live, pin envs to a tag (`source = "git::...//modules/platform?ref=v1.2.0"`) and promote dev → prod.
- **One file per thing** in the module, not `main.tf` with everything. `main.tf` holds APIs/providers-level setup, `variables.tf` and `outputs.tf` the interface.

## State and versions

- Remote backend in the ops project/account, bucket created at bootstrap (not by Terraform), **versioned**, with public access blocked. One `prefix`/`key` per root: `platform/<env>`, `kms/<env>`, `ci`.
- **Ops is its own `<prefix>-ops` by default.** One of the envs (say prod) can play that role instead, with one project less to run. The catch: whoever applies another env needs access to that env's project, and deleting it loses every env's state and images.
- State locking is always on. GCS and Azure lock by themselves; S3 needs `use_lockfile = true`.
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
- No Terraform command flags a missing one, so after every change go through each new resource and ask which API and which grants it needs.

## Protect state you can't recreate

- Databases, clusters: `deletion_protection = true` (and the cloud's own delete lock where it has one).
- Static IPs, NAT IPs others allowlisted, buckets with user data: `lifecycle { prevent_destroy = true }` or `force_destroy = false` plus versioning/soft delete.
- APIs: `disable_on_destroy = false`, so destroying one root can't switch off a service another root uses.
- **Know what forces replacement** before changing it: cluster location/zone, subnet and secondary ranges, DB instance names, KMS key names, and most `name` attributes. If `plan` says `must be replaced` on something stateful, stop and tell the user.

## Spot nodes

- For envs that can lose a node at short notice, never prod. Run 2+ replicas with a PodDisruptionBudget.
- **Taint the Spot nodes and keep on-demand system nodes next to them,** one per zone, for DNS, add-ons and operators. Otherwise one reclaim takes DNS down with the apps.
- App pods then need the toleration, which differs per cloud. It does nothing without Spot, so keep it in the manifests of every env. When you turn Spot on for a running env, add the toleration first, or the apps pile up on the system nodes.

## Databases in the cluster

Default to the cloud's managed database. Use CloudNativePG (Postgres) or MOCO (MySQL) when the user asks for it: failover is automatic, but major upgrades, restores and monitoring become their job. Copy from `references/options/{cnpg,moco}/` in the cloud's skill: `backups.tf`, `db-nodes.tf`, the prod manifest, and `STEPS.md` with install, verify and go-live. Then add the `db_machine_type` variable, and take out the managed database's file, subnet and outputs.

- **Its own tainted, on-demand nodes** (`dedicated=postgres|mysql:NoSchedule`), one per zone, and one instance per zone with HA through a required anti-affinity.
- **StorageClass:** SSD, `reclaimPolicy: Retain`, `WaitForFirstConsumer`, `allowVolumeExpansion`.
- **Backups go to a bucket through the pod's identity,** daily plus WAL (CNPG) or binlogs (MOCO), kept 30 days in prod and 7 elsewhere. CNPG prunes its own, so its identity can delete: keep deleted objects restorable for 30 days. MOCO never prunes, so the bucket expires them.
- **NetworkPolicy:** deny all ingress in `db`, then allow the instances, the operator and the app namespaces.
- cert-manager goes in before the operator. Pin the chart versions.
- Not done until a first backup is in the bucket and a restore into a scratch namespace worked.

## Budgets

A monthly budget per env, with emails at 50%, 90% and 100%. It only warns, it stops nothing. If the user gave no amount, leave it off and say so.

## Identity: keyless and least privilege

- **No long-lived keys anywhere:** no service account JSON keys, access keys or client secrets in CI or in Kubernetes. CI uses OIDC federation; pods use the cloud's workload identity.
- **Grant on the one resource,** not the project/account/subscription: `artifactregistry.writer` on the repository, `ecr:PutImage` on the one repository ARN, `AcrPush` on the one registry.
- **Nodes get the minimum** (logs/metrics + image pull). Anything an app needs goes to the app's own identity.
- **App namespaces get the `pod-security.kubernetes.io/enforce: baseline` label.** A pod with `hostNetwork` can use the node's identity even when pods are otherwise kept away from it, and `hostPID`, `hostPath` and `privileged` open the node too. Not on `kube-system`, system pods need them.
- **People get access through groups** (IAM Identity Center on AWS, Google groups, Entra groups), never one by one, and narrower in prod than in dev.
- **Federation trust is pinned** to repo, branch and workflow file, never just the issuer or audience. Azure can only match `sub`, see `terraform-azure`.
- **GitHub's `sub` has two formats.** Repos created, renamed or transferred after 15 July 2026 send `repo:OWNER@OWNER-ID/REPO@REPO-ID:ref:refs/heads/main`; older ones send `repo:OWNER/REPO:ref:refs/heads/main` unless they opted in. A trust on the wrong one rejects every login. Check with `gh api repos/OWNER/REPO/actions/oidc/customization/sub`, don't guess.
- `0.0.0.0/0` on a control plane or admin port is a red flag. Prefer identity-gated endpoints over IP allowlists.

## Terraform in CI

PR: plan dev and prod, each posted as a comment. Merge to `main`: plan and apply dev, then plan prod, approval, apply that exact plan. Example: `references/ci/terraform.yaml`, `terraform-env.yaml`, and `main.tf` with the plan and apply roles (AWS; its Terraform steps were tested on an emulator, not yet on GitHub or a real account).

- **dev before prod, in one run.** Prod is planned after dev is applied, and skipped if dev failed. Dev applies without approval, because its plan was read in the PR; prod always waits for a person. No changes means no apply and no approval.
- **Two identities per env.** The plan one is read-only (plus state read), because a PR can run its own code with it. The apply one is trusted only for its GitHub environment: `environment:dev`, or `environment:production` with required reviewers. Both deploy from `main` only.
- **`ci/` and `kms/` are applied by hand,** never by the pipeline: it must not be able to widen its own access or replace a key.
- **A revert is not a rollback.** Reverting a commit that added something plans a destroy. Fix forward, and read the plan of a revert like any other.
- **Apply the saved plan** (`-out=tfplan`), never a fresh one nobody read. The plan file can hold secrets: keep the artifact for a day at most.
- Plan with `-lock=false` (the plan identity can't write a lock, and Terraform rejects a stale saved plan). Apply with `-lock-timeout=5m`.
- `init -input=false -lockfile=readonly`. Runs on `main` queue and never cancel each other; a newer commit may cancel only a PR's plan. A prod plan waiting for approval holds back the next run, so approve or reject it.
- `errored.tfstate` disappears with the runner: retry `state push` in the job, and if that fails keep it only as an encrypted artifact.

## When an apply goes wrong

Terraform doesn't roll back. Diagnose with read-only commands, then give the user the fix to run: the commands below change state, so don't run them unless asked.

- **Failed halfway:** the state is usually right. Fix the cause and plan again. Resources that failed during setup may be tainted and get replaced, so read the plan.
- **"Error acquiring the state lock":** check `Who` and `Created` in the error. Only if that run is really dead: `terraform force-unlock <ID>`, then `plan`.
- **"Failed to save state":** keep the `errored.tfstate` left in that root and run `terraform state push errored.tfstate`, then `plan`. Without it Terraform doesn't know what it just created. Delete the file afterwards, it holds secrets.
- **"Already exists":** the resource was created but never saved. Bring it in with an `import` block, don't delete it.
- **Damaged state:** restore an older version from the bucket, then `plan` and import what's missing.
- Back up before touching state: `terraform state pull > backup.tfstate` (secrets inside, never commit it).

## Verify

From every root you touched:
```bash
terraform fmt -check -recursive
terraform init -backend=false -input=false && terraform validate
tflint            # only if the repo has .tflint.hcl
terraform plan    # only with real credentials and state; read it for replace/destroy
```
Never `apply`, `destroy`, `import`, `state rm/mv/push` or `force-unlock` unless the user asked. When reporting, say what the next plan should show: adds, changes, and anything replaced or destroyed.

## Review checklist

When reviewing Terraform, flag:
- a destroy or replace of something stateful (DB, cluster, bucket, key, static IP), or an attribute change that forces one
- grants on the project/account/subscription where one resource would do; `*` resources in IAM policies; nodes with more than pull + logs
- Spot nodes without a taint or without on-demand system nodes; Spot in prod
- an in-cluster database on app nodes, without off-cluster backups, or with `reclaimPolicy: Delete`
- app namespaces without the `baseline` Pod Security label; access given to single people instead of groups
- long-lived keys or secrets (JSON keys, access keys, client secrets, passwords in variables or manifests)
- federation trust without a repo/branch/workflow condition, or on a `sub` format the repo doesn't send
- CI where a PR can reach the apply identity, where apply doesn't use the approved plan, or where prod can apply before dev or without a person
- resources using an API or IAM grant they don't `depends_on`
- stateful resources without deletion protection; APIs with `disable_on_destroy` left true
- things that must outlive the env (keys, registry, CI identity) in the env's root, or backups there that a destroy would delete
- env roots with logic or resources of their own; envs that differ in code, not values
- unpinned providers, missing `required_version`, local state, unversioned state bucket
- resources without the default labels/tags, names not starting with the env
- `0.0.0.0/0` on control plane or admin access; public IPs on nodes

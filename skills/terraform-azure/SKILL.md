---
name: terraform-azure
description: The user's rules for Terraform on Azure - AKS with Azure CNI overlay and Cilium, user-assigned identities, Entra ID RBAC and no local accounts, workload identity for pods, AcrPull-only kubelet identity, a system pool apart from zonal app pools, NAT gateway, flow logs, Flexible Server on private DNS with an ephemeral password and a delete lock, Application Gateway for Containers, one subscription per env, Spot nodes, Postgres or MySQL in the cluster (CloudNativePG, MOCO), and keyless GitHub Actions through a managed identity's federated credential. Use this whenever the code has azurerm_* or azapi_* resources or the task involves AKS, Azure RBAC, managed identities, Key Vault, ACR, Postgres Flexible Server or an Azure subscription layout.
---

# Terraform on Azure

> **Not yet proven on a real subscription.** These rules and the example pass `terraform validate` but were never applied. When you rely on one, check the provider docs for that resource and tell the user what you couldn't confirm. Remove this note once a real project has applied it.

Working code: `references/rendered/`, a two-env plan (dev, prod with HA, Flexible Server Postgres, HTTPS). Start at `envs/prod/main.tf`, then `modules/platform/aks.tf`. `STEPS.md` has the bootstrap and "Before you go live". `references/options/` has what to add for CloudNativePG or MOCO.

## Subscriptions and provider

- One subscription per env plus ops for state and the ACR registry. IDs live in `subscriptions.json`, read with `jsondecode(file(...))`, not hardcoded.
- Provider: `subscription_id` set explicitly, `storage_use_azuread = true` (state and storage without account keys), `resource_providers_to_register` listing exactly the services used (new subscriptions have them off), `features {}`.
- No `default_tags` on azurerm: pass a `tags` map into the module and set `tags = var.tags` on every resource that takes it.
- Budget: `azurerm_consumption_budget_subscription` in the module, `count` 0 without an amount. Copy it from the example: it needs a start date and must not show a diff every month.
- No Shared VPC equivalent: each subscription has its own VNet, peered to a hub later.

## Network

- One VNet per env with subnets for nodes, the gateway (Application Gateway for Containers only) and the database (delegated, Flexible Server only). Pods use the overlay range (`100.64.0.0/14`), so the VNet block only needs node IPs.
- NAT gateway (StandardV2 spans zones, so one is enough with HA) with a `prevent_destroy` public IP partners can allowlist.
- Node subnet: `default_outbound_access_enabled = false` (egress only through NAT) and a `Microsoft.Storage` service endpoint so backup traffic stays off NAT.
- A network security group on the database subnet: the database port from the node subnet, everything within the subnet (the standby), and a deny for the rest of `VirtualNetwork`, which by default may reach everything, later peerings included. Leave outbound open: the server needs Storage. The server `depends_on` the association.
- VNet flow logs to a storage account; Network Watcher is one per region and enabled outside Terraform.

## AKS cluster

- `identity { type = "UserAssigned" }` with a user-assigned identity that exists before the cluster, so its role assignments (`Network Contributor` on the **node subnet**, not the VNet or group) are there before AKS needs them.
- `local_account_disabled = true` and `azure_active_directory_role_based_access_control { azure_rbac_enabled = true }`: access through Azure roles (`Azure Kubernetes Service RBAC Cluster Admin/Writer/Reader` plus `Cluster User Role`), granted to groups.
- `network_plugin = "azure"`, `network_plugin_mode = "overlay"`, `network_data_plane = "cilium"`, `network_policy = "cilium"`.
- `oidc_issuer_enabled = true`, `workload_identity_enabled = true`.
- **Open question, ask before changing the cluster resource:** no `key_management_service` in the reference; the alternative is to encrypt Secrets with a Key Vault key from `shared/`. If they choose it, give it a key ID **without a version**: that's AKS's current encryption, with a version you get the old one.
- `automatic_upgrade_channel = "patch"`, `node_os_upgrade_channel = "NodeImage"`, maintenance on Sundays; minor upgrades are the user's call.
- `sku_tier = "Standard"` with HA or prod (uptime SLA), `Free` otherwise.
- `api_server_access_profile.authorized_ip_ranges` when the API is public; never `0.0.0.0/0`. The ranges come from `var.kubectl_cidrs`, without a default, and the module adds the NAT IP, which the nodes come in through.
- `prevent_destroy` on the cluster; control plane `kube-audit-admin` (not `kube-audit`, which logs every read) to Log Analytics.

## Nodes

- System pool (`default_node_pool`): at least 4 vCPUs, no Spot, one node per zone; app pods kept off unless app nodes are Spot.
- App pools: one `azurerm_kubernetes_cluster_node_pool` per zone so the autoscaler can add a node in the zone a disk is in. Spot pools set the label and taint AKS adds itself (`kubernetes.azure.com/scalesetpriority=spot`), or every plan shows a diff. They take no `max_surge`, and `only_critical_addons_enabled` goes off, so add-ons can run on the system pool.
- Kubelet identity gets `AcrPull` on the one registry and nothing else. Apps get their own identities.

## Pod identity

- Workload identity: a user-assigned identity, an `azurerm_federated_identity_credential` with `issuer = azurerm_kubernetes_cluster.aks.oidc_issuer_url` and `subject = "system:serviceaccount:<ns>:<sa>"`, and role assignments scoped to the one resource. No secrets.

## HTTPS entrypoint

- Application Gateway for Containers and its frontend live in Terraform, the frontend with `prevent_destroy`: a new one gets a new name, and DNS points at this one.
- The controller's identity gets three roles: `AppGw for Containers Configuration Manager` on the env's resource group, `Network Contributor` on the gateway subnet, `Reader` on the node resource group.
- cert-manager with Let's Encrypt over HTTP, so the DNS record has to exist first.
- Only namespaces labelled `public-gateway=allowed` can attach routes to the public Gateway. The label is a review step: whatever is in that namespace can be published.

## VMs, other subscriptions and people

- **VMs:** a user-assigned identity in the `identity` block, with role assignments on the one resource. Set `AZURE_CLIENT_ID` for the app so the SDK picks the right identity. Everything on that VM can use it.
- **Another subscription, same Entra tenant:** give the role straight to their identity, scoped to the one resource. Nothing to assume, unlike AWS.
- **People:** role assignments to an Entra group. Reading data needs a Data role (`Storage Blob Data Reader`), `Reader` alone doesn't give it.

## Postgres Flexible Server

- Private access: delegated subnet + private DNS zone linked to the VNet, `public_network_access_enabled = false`.
- Admin password from `ephemeral "random_password"` into the write-only `administrator_password_wo` (bump `administrator_password_wo_version` to change it): Azure needs one at create, but it never lands in state. Needs Terraform `>= 1.11`. Rotate it after first use.
- `prevent_destroy` **and** `azurerm_management_lock` with `CanNotDelete`: a delete from the portal or CLI would take the backups with it.
- Zone-redundant standby with HA; longer backup retention in prod.
- **MySQL:** `azurerm_mysql_flexible_server` with the same rules, port 3306, delegation `Microsoft.DBforMySQL/flexibleServers`, a zone under `private.mysql.database.azure.com`, and `Microsoft.DBforMySQL` registered on the provider.
- **In the cluster instead:** `references/options/{cnpg,moco}/`. Add `backup_account` to the env, and `backup_client_id` (MOCO also `tenant_id`) as outputs. Pods sign in by a label MOCO can't put on its backup jobs, so its manifest mounts the token itself: keep that part. To list the backups yourself you need `Storage Blob Data Reader`.

## Upgrades and teardown

- **Kubernetes:** patches and node images install themselves. Minor versions are one at a time, least important env first.
- **Teardown:** delete the Gateway first. Then remove the `prevent_destroy` lines on a branch, because every env shares the module, and delete the database's lock.

## Keyless CI

Example: `references/rendered/ci/main.tf` and `references/rendered/.github/workflows/app.yaml`.

- A user-assigned managed identity (no app registration, no Entra ID rights needed) with a federated credential for `https://token.actions.githubusercontent.com`, in the subscription with ACR, in its own `ci/` root.
- Azure matches `sub` as one exact string and GitHub's default `sub` is only repo + branch, so every workflow on `main` matches. **Open question, ask before creating or changing the credential:** accept that, or customize the repo's subject (see below).
- **`sub` comes from GitHub, not from the repo name.** The example takes it as `var.github_subject`, looked up with the `gh api` command in `STEPS.md` into `ci/terraform.tfvars` (not in the example, it differs per repo) and checked by the variable's validation. Repos created, renamed or transferred after 15 July 2026 have IDs in it (`repo:owner@123/name@456`), and a hardcoded `repo:owner/name` rejects them.
- `AcrPush` on the one registry, never `Contributor` on the subscription.

## Open questions (more than one good answer)

If your change creates, edits or reuses a resource named in one of these, list that question under "Needs your decision" in your report, with both options. Don't pick one silently.

- **Secrets encryption** (`azurerm_kubernetes_cluster`, `key_management_service`, Key Vault). One option is to encrypt Secrets with a Key Vault key (`key_management_service` with a versionless key ID, control plane identity with `Key Vault Crypto User` on the key, vault with purge protection) in a `shared/` root. The reference doesn't set it.
- **Which workflows may push** (`azurerm_federated_identity_credential`). The reference trusts the default `sub`, so any workflow on `main` of the repo can push, and the repo needs no extra setup. The alternative customizes the repo's OIDC subject to include `job_workflow_ref`, so only one workflow file can; that changes `sub` for every cloud login from that repo.

## Review checklist

- local accounts enabled, or Kubernetes RBAC without Entra ID
- system-assigned identities whose roles race the cluster create
- `Network Contributor`/`Contributor` on a VNet, group or subscription where a subnet or resource would do
- kubelet identity with more than `AcrPull` on one registry; client secrets anywhere
- `authorized_ip_ranges` containing `0.0.0.0/0`, or a public API with no ranges
- a database subnet without a network security group
- Flexible Server with public access, a password in variables or state, or no delete lock
- federated credential on the default `sub` (any workflow on the branch) without the user having chosen that, or on a `sub` format the repo doesn't send
- `key_management_service` with a versioned key ID
- `tags` missing on resources (azurerm has no provider default)

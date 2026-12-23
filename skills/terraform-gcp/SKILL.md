---
name: terraform-gcp
description: The user's rules for Terraform on Google Cloud - private GKE with the DNS endpoint and Dataplane V2, a minimal node service account, Workload Identity for pods, Secrets encrypted with a Cloud KMS key in its own root, VPC-native ranges, Cloud NAT and logged deny-all firewall, Cloud SQL on private IP, Shared VPC, Spot nodes, budgets, Postgres or MySQL in the cluster (CloudNativePG, MOCO), keyless GitHub Actions through Workload Identity Federation, and testing against the floci emulator. Use this whenever the code has google_* resources or the task involves GKE, GCP IAM, Cloud SQL, Cloud KMS, Artifact Registry, Workload Identity (Federation) or a GCP project layout.
---

# Terraform on GCP

Proven on real GKE. Working code:
- `references/rendered/`: a full two-env plan (dev, prod with HA, Cloud SQL Postgres, HTTPS), validated. Start at `envs/prod/main.tf`, then `modules/platform/cluster.tf`. `STEPS.md` has the bootstrap and the "Before you go live" list.
- `references/rendered/ci/main.tf` + `.github/workflows/app.yaml`: keyless GitHub Actions pushing to the `apps` repo made at bootstrap. Use this one by default.
- `references/options/`: what to add for CloudNativePG, MOCO, a Shared VPC or budgets.
- `references/ci-identity/main.tf`: the same trust, for a shared root that also creates the Artifact Registry repo in Terraform.

## Projects and bootstrap

- One project per env (`<prefix>-<env>`) plus `<prefix>-ops` for state and images. Created with `gcloud`, not Terraform, along with the versioned state bucket (`--uniform-bucket-level-access --public-access-prevention`).
- One Artifact Registry repo `apps` in ops serves every env, so prod runs the exact image stg tested.
- A new project's `default` VPC lets SSH/RDP in from anywhere: delete its firewall rules and the network before building. With an org, set `compute.skipDefaultNetworkCreation` and `compute.vmExternalIpAccess` (deny).
- Budgets in their own `billing/` root (`references/options/billing/`): they sit on the billing account, so only whoever applies that root needs `roles/billing.costsManager`. The provider needs `user_project_override` and a `billing_project`.
- APIs in the module via `google_project_service` with `for_each` and `disable_on_destroy = false`; every resource that uses one `depends_on` it.

## Network

- VPC-native: one subnet per env with secondary ranges `pods` and `services`. Ranges can't change without a new cluster: pick them before the first apply and keep them clear of anything you'll peer or VPN to.
- Nodes have no public IPs. `private_ip_google_access = true` reaches Google APIs and Artifact Registry; Cloud Router + Cloud NAT for Docker Hub, ghcr.io, Helm charts. Without NAT the first public image hangs in `ImagePullBackOff`.
- NAT IPs are `google_compute_address` with `prevent_destroy` (partners allowlist them); 2+ in prod.
- GCP's implicit deny logs nothing: add a deny-all ingress at priority `65534` with `log_config`, and subnet flow logs sampled at 10% (more while investigating; billed per GB).
- Private services access range + `google_service_networking_connection` for Cloud SQL on private IP.
- **Private clusters only let the control plane reach nodes on 443 and 10250.** A webhook on another port (CNPG and MOCO use 9443, also Kyverno, Istio) times out until a firewall rule allows it. `references/options/cnpg/STEPS.md` has the commands.

### Shared VPC (only when asked)

Files: `references/options/shared-vpc/`. Needs a GCP organization, and `roles/compute.xpnAdmin` on it for whoever applies. Networks live in `<prefix>-net`, env projects attach as service projects, and `network/` is applied before the envs.

- The env project's GKE agent and Google APIs agent get `compute.networkUser` on **their subnet**. On the host project the GKE agent also gets `container.hostServiceAgentUser` and `compute.securityAdmin`, for its firewall rules.
- Those agents exist only once the APIs are on in the env project. If the first apply says a service account "does not exist", apply again.
- Firewall rules, webhooks included, go in the host project.

## GKE cluster

Everything here is in `references/rendered/modules/platform/cluster.tf`:
- `enable_private_nodes = true` and `enable_private_endpoint = true`. kubectl goes through `control_plane_endpoints_config.dns_endpoint_config.allow_external_traffic = true`: IAM-checked on every call. `gcp_public_cidrs_access_enabled = false`. **Red flag:** `0.0.0.0/0` in `master_authorized_networks_config`.
- `datapath_provider = "ADVANCED_DATAPATH"` (Dataplane V2, enforces NetworkPolicy).
- `remove_default_node_pool = true`, `initial_node_count = 1`; nodes come only from `google_container_node_pool` resources. `deletion_protection = true`.
- `release_channel`: `STABLE` for prod, `REGULAR` otherwise. `maintenance_policy` window: prod on weekends, others Tue/Wed.
- `workload_identity_config.workload_pool = "<project>.svc.id.goog"`; node pool `workload_metadata_config.mode = "GKE_METADATA"` so pods never see node credentials.
- `gateway_api_config.channel = "CHANNEL_STANDARD"`; a `google_compute_ssl_policy` with `min_tls_version = "TLS_1_2"` (GCP's default still allows 1.0).
- **Spot:** `spot = true` plus the taint `cloud.google.com/gke-spot=true:NO_SCHEDULE` (GKE only adds the label), and the on-demand `system` pool (see `terraform-guidelines`).
- Changing `location` replaces the cluster. Zonal for dev (no management fee for one zonal cluster per billing account), regional with HA.

## Identities

- **Node service account**, never the Compute Engine default (it usually has Editor): `roles/container.defaultNodeServiceAccount` on the project and `roles/artifactregistry.reader` on the `apps` repo only. The node pool `depends_on` both grants.
- **VMs** outside GKE: their own service account in the `service_account` block with scope `cloud-platform`; the IAM roles decide the access, not scopes. Everything on that VM gets them.
- **Another project:** give the role straight to their service account, on the one resource. Nothing to assume, unlike AWS.
- **People:** `group:<name>@<domain>` as the member, not `user:`.
- **Pods** get access through Workload Identity, directly on the resource, without a Google service account or key:
  `member = "principal://iam.googleapis.com/projects/<project-number>/locations/global/workloadIdentityPools/<project>.svc.id.goog/subject/ns/<ns>/sa/<ksa>"`
- **CI** (`references/rendered/ci/main.tf`): Workload Identity Federation pool + OIDC provider for `https://token.actions.githubusercontent.com`, a CI service account, `roles/iam.workloadIdentityUser` for the repo's principalSet, and `roles/artifactregistry.writer` **on the one repository**. It lives in its own `ci/` root (or a shared one), not an env root, so destroying a cluster never deletes the images or CI access.
  - `attribute_condition` pins **repository, ref and `job_workflow_ref`** (the workflow file). Repository + branch alone lets every workflow on `main`, including ones added later, push. No condition at all lets any GitHub repo use the pool.
  - A deleted pool keeps its ID for 30 days, so destroying and re-applying that root fails until then.
  - Matching `repository`, not `sub`, means GitHub's newer `sub` format doesn't break it.
  - Workflow side: `permissions: id-token: write`, `google-github-actions/auth` with the provider name and service account.

## Secrets encryption with KMS

- `database_encryption { state = "ENCRYPTED", key_name = ... }` with a Cloud KMS key, 90-day rotation.
- The key ring and key live in **their own root, `kms/<env>`**, applied once before the env and never destroyed: GCP never deletes a key ring and its name stays taken, so in the env root the first apply after a destroy fails with `409 KeyRing already exists`. The env root only looks it up with a `data` source.
- The GKE service agent (`service-<number>@container-engine-robot.iam.gserviceaccount.com`) needs `roles/cloudkms.cryptoKeyEncrypterDecrypter` on that key; the cluster `depends_on` that grant or the create fails.
- Disabling or destroying the key makes every Secret in the cluster unreadable.

## Cloud SQL

- Private IP only (`ipv4_enabled = false`, `private_network`), `depends_on` the service networking connection.
- `deletion_protection = true` (Terraform) **and** `settings.deletion_protection_enabled = true` (API, also blocks console/gcloud).
- Backups + PITR; retention 30 days in prod. HA (`availability_type = "REGIONAL"`) with the `ha` flag. Maintenance window Sunday 03:00.
- Apps connect with the Cloud SQL Auth Proxy and Workload Identity or IAM DB auth. No passwords in manifests.
- **MySQL:** `binary_log_enabled = true` instead of `point_in_time_recovery_enabled`; `REGIONAL` needs it. Set `edition = "ENTERPRISE"` for both engines: Enterprise Plus rejects `db-custom` tiers.
- **In the cluster instead:** `references/options/{cnpg,moco}/`. These operators use a Google service account bound with `roles/iam.workloadIdentityUser`, not the direct `principal://` grant.

## HTTPS entrypoint

- A static IP with `prevent_destroy`, a Certificate Manager certificate with DNS authorization, and a certificate map. The Gateway names the map and the IP, a `GCPGatewayPolicy` attaches the SSL policy.
- Only namespaces labelled `public-gateway=allowed` can attach routes to the public Gateway. The label is a review step: whatever is in that namespace can be published.

## Teardown

Delete the Gateway first and wait until its forwarding rules are gone, because Terraform doesn't know its load balancer. Then turn off the deletion protections (Cloud SQL has two), apply, destroy. Leave `kms/<env>` alone.

## Testing on floci

floci-gcp emulates the GCP APIs locally and starts a real k3s for each GKE cluster. Point the provider with `*_custom_endpoint` per API and a dummy `access_token`, both `var.emulator ? "..." : null` so the same file talks to real GCP with `emulator = false`. Resources floci doesn't support (Cloud Router, NAT, KMS key IAM as of 0.12.0) get `count = var.emulator ? 0 : 1`. floci proves the Terraform applies; it enforces none of private nodes, IAM or KMS, so security is only tested on real GKE.

## Review checklist

- nodes on the default compute service account, or a node SA with more than logs/metrics + repo reader
- `enable_private_endpoint = false`, `0.0.0.0/0` in authorized networks, public node IPs
- no `GKE_METADATA` on node pools; pods using node credentials or JSON keys
- KMS key ring in the env root; cluster not `depends_on` the KMS grant to the GKE service agent
- WIF provider without `attribute_condition`, or one missing `job_workflow_ref`; `artifactregistry.writer` on the project
- Cloud SQL with a public IP or without both deletion protections
- `disable_on_destroy` not false on `google_project_service`; resources not `depends_on` their API
- Spot pools without the taint; a webhook on 9443 without its firewall rule
- no logged deny-all firewall rule; NAT/ingress IPs without `prevent_destroy`
- secondary ranges or `location` changed on an existing cluster (forces replacement)

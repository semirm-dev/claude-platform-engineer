# GKE platform plan: acme

An example for a made-up company, `acme`. Region `europe-west1`. Includes GKE, Cloud SQL (Postgres 16), public HTTPS entrypoint (static IP, Certificate Manager, Gateway).

```
modules/platform/      shared Terraform module, same code for every env
envs/<env>/main.tf     one root per env: backend, provider, sizes, CIDR
kms/<env>/main.tf      the env's Secrets encryption key: applied once, never destroyed
ci/main.tf             lets GitHub Actions in acme/app push images, no key files
.github/workflows/     the app pipeline: copy into acme/app
k8s/<env>/             Gateway + app wiring (HTTPS envs)
```

The files in `k8s/` are a starting point. Adjust them to fit your setup and tools: put them in your Helm charts, sync them with Argo CD or Flux, or apply them with kubectl as shown below.

## Environments

| Env | Project | HA | Cluster location | Nodes min/max | Machine | Pods/node | Max app pods | NAT IPs | Hostname |
|---|---|---|---|---|---|---|---|---|---|
| dev | `acme-dev` | no | `europe-west1-b` (zonal) | 2 / 4 | `e2-standard-4` | 7 | 28 | 1 | `app.dev.example.com` |
| prod | `acme-prod` | yes | `europe-west1` (regional) | 3 / 6 | `n2d-standard-16` | 31 | 186 | 2 | `app.example.com` |

Nodes are sized for these peak app pods (medium pods): dev 20 (7 per node), prod 100 (31 per node). The smallest machine in each env's family that fits peak load on 6 nodes or fewer, plus 25% headroom; the cluster autoscaler moves between min and max.

HA means a regional cluster (control plane and nodes in 3 zones) and a regional Cloud SQL instance with a standby in another zone. Non-HA envs run in one zone. Sizes are starting points; change them in `envs/<env>/main.tf`.

## Address plan

Each env gets its own block from `10.0.0.0/8`, sized for its load: the smallest from `/19` up whose pod range holds 8 times the nodes it needs at peak. Every block is cut up the same way. Nothing overlaps, so you can peer the VPCs or add a VPN later without renumbering.

Half of each block goes to pods. Each node takes twice its max pods in pod IPs, rounded up to a power of 2, so a new pod never gets an IP a deleted one just had: 128 (a `/25`) for 64 pods, 256 (a `/24`) for 110. So max nodes is the pod range's IPs divided by that. The other ranges are small, and about a third of the block stays free for a second pod range or new subnets.

| Env | Env block | Max pods/node | Max nodes | Nodes | Services | Proxy-only | Private services (Cloud SQL) | Pods | Kept free for a 2nd region |
|---|---|---|---|---|---|---|---|---|---|
| dev | `10.10.0.0/19` 8,192 | 64 | 32 | `10.10.0.0/25` 128 | `10.10.4.0/23` 512 | `10.10.1.0/26` 64 | `10.10.2.0/23` 512 | `10.10.16.0/20` 4,096 | `10.10.32.0/19` |
| prod | `10.20.0.0/18` 16,384 | 64 | 64 | `10.20.0.0/24` 256 | `10.20.8.0/22` 1,024 | `10.20.2.0/25` 128 | `10.20.4.0/22` 1,024 | `10.20.32.0/19` 8,192 | `10.20.64.0/18` |

What gets an IP from each: **Nodes** each VM in the cluster · **Services** each Kubernetes Service (its ClusterIP) · **Proxy-only** Google's proxies for regional and internal load balancers, if you add one (the public Gateway is global and doesn't use it) · **Private services** Cloud SQL's private IP · **Pods** each pod, from its node's share as above.

Not used by this plan: `10.0.0.0/16` (hub / VPN transit), `10.128.0.0/9`.

### How far it scales

| Limit | Value | Set by | To go further |
|---|---|---|---|
| App nodes per env | the max above | `node_max` in `envs/<env>/main.tf` (autoscaler ceiling) | raise `node_max`, up to the cluster limit |
| App pods per node | the pods/node above | CPU and memory of the machine type vs. medium pod requests | bigger machine type |
| Pods per node, any size | the max pods/node above (about 10 go to system pods) | `max_pods_per_node` in `envs/<env>/main.tf`: sets each node's share of pod IPs | only with a new node pool, and a higher cap means fewer nodes per block |
| Nodes per cluster | the max nodes above, doubling per block size up | the pod range divided by each node's share | add a second pod range from the free space in the env block, no rebuild |
| Services | 512 in a `/19` block, 4,096 in a `/16` | the Services range | fixed: plan a second cluster |

## 1. One-time bootstrap

Log in twice: once for gcloud, once for the credentials Terraform uses (Application Default Credentials).

```bash
gcloud auth login
gcloud auth application-default login
```

Project IDs and bucket names are global, so someone else may already have one. If so, pick another name and replace the old one in every file here, this one too (`grep -rl <old name> .` lists them).

```bash
gcloud projects create acme-ops
gcloud projects create acme-dev
gcloud projects create acme-prod

gcloud billing accounts list
gcloud billing projects link acme-dev --billing-account=<BILLING_ACCOUNT_ID>
gcloud billing projects link acme-prod --billing-account=<BILLING_ACCOUNT_ID>
gcloud billing projects link acme-ops --billing-account=<BILLING_ACCOUNT_ID>

# Terraform state, versioned so you can recover from a bad apply
gcloud storage buckets create gs://acme-tfstate --project=acme-ops --location=europe-west1 --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update gs://acme-tfstate --versioning
```

**Budgets.** Not part of this example. Set a monthly budget per env before you go live.

**Container images.** One Docker repository in `acme-ops` serves every env, so prod runs the exact image you tested. Each env's apply gives its nodes read access to it:

```bash
gcloud services enable artifactregistry.googleapis.com --project=acme-ops
gcloud artifacts repositories create apps --project=acme-ops --location=europe-west1 --repository-format=docker
```

Images are then `europe-west1-docker.pkg.dev/acme-ops/apps/<image>:<tag>`. Whoever applies an env needs `roles/artifactregistry.admin` on this repository, since that apply grants the read access; as project owner you have it.

If you have an org, also set the org policies `compute.skipDefaultNetworkCreation` and `compute.vmExternalIpAccess` (deny).

## 2. Apply each environment

Start with the least important env. Each env first gets its KMS key from `kms/<env>`, then the rest. The first env apply takes 15-20 minutes, mostly the cluster and Cloud SQL.

```bash
terraform -chdir=kms/dev init
terraform -chdir=kms/dev plan -out=tfplan
terraform -chdir=kms/dev apply tfplan

terraform -chdir=envs/dev init
terraform -chdir=envs/dev plan -out=tfplan
terraform -chdir=envs/dev apply tfplan
```

```bash
terraform -chdir=kms/prod init
terraform -chdir=kms/prod plan -out=tfplan
terraform -chdir=kms/prod apply tfplan

terraform -chdir=envs/prod init
terraform -chdir=envs/prod plan -out=tfplan
terraform -chdir=envs/prod apply tfplan
```

Commit the `.terraform.lock.hcl` that `init` writes in each root, so everyone runs the same provider versions.

**"Error acquiring the state lock"** means another apply is running, or one was killed before it could clean up. Check `Who` and `Created` in the error. Only if that run is really dead, unlock it and see what it left unfinished:

```bash
terraform -chdir=<root> force-unlock <ID from the error>
terraform -chdir=<root> plan
```

If an apply ends with "Failed to save state", keep the `errored.tfstate` it leaves in that root and run `terraform -chdir=<root> state push errored.tfstate`. Without it, Terraform doesn't know about what it just created.

Enabling the Compute API creates a `default` VPC with wide-open firewall rules unless the org policy above is set. Delete it in each project:

```bash
P=<project>
gcloud compute firewall-rules list --project=$P --filter=network:default --format='value(name)' \
  | xargs -r gcloud compute firewall-rules delete --project=$P --quiet
gcloud compute networks delete default --project=$P --quiet
```

## 3. DNS

For each env with HTTPS, read the outputs and create two records at your DNS provider:

```bash
terraform -chdir=envs/<env> output ingress_ip
terraform -chdir=envs/<env> output cert_dns_authorization
```

| Env | Record | Type | Value |
|---|---|---|---|
| dev | `app.dev.example.com` | A | `ingress_ip` |
| dev | `_acme-challenge.app.dev.example.com` | CNAME | `data` from `cert_dns_authorization` |
| prod | `app.example.com` | A | `ingress_ip` |
| prod | `_acme-challenge.app.example.com` | CNAME | `data` from `cert_dns_authorization` |

The certificate is issued once the CNAME is visible, even before the A record points anywhere.

## 4. Cluster access and manifests

You need `roles/container.developer` (or higher) in the project. No VPN or bastion: kubectl goes through the cluster's DNS endpoint. Each env gets a short context name to use with `--context`.

```bash
gcloud container clusters get-credentials dev-gke --location=europe-west1-b --project=acme-dev --dns-endpoint
kubectl config set-context dev --cluster=gke_acme-dev_europe-west1-b_dev-gke --user=gke_acme-dev_europe-west1-b_dev-gke
kubectl --context dev apply -f k8s/dev/gateway.yaml
kubectl --context dev apply -f k8s/dev/app.yaml   # edit the placeholder Service name/ports first
```

```bash
gcloud container clusters get-credentials prod-gke --location=europe-west1 --project=acme-prod --dns-endpoint
kubectl config set-context prod --cluster=gke_acme-prod_europe-west1_prod-gke --user=gke_acme-prod_europe-west1_prod-gke
kubectl --context prod apply -f k8s/prod/gateway.yaml
kubectl --context prod apply -f k8s/prod/app.yaml   # edit the placeholder Service name/ports first
```

## 5. Verify

Run this per env (shown for `dev`):

```bash
kubectl config use-context dev
# nodes Ready, INTERNAL-IP in 10.10.0.0/25, EXTERNAL-IP <none>
kubectl get nodes -o wide
# pod IPs in 10.10.16.0/20
kubectl get pods -A -o wide
# egress goes out through one of the NAT IPs
terraform -chdir=envs/dev output nat_ips
kubectl run nat-test --rm -it --image=curlimages/curl --restart=Never -- curl -s https://ifconfig.me
# Cloud SQL reachable over private IP
kubectl run pg-test --rm -it --image=postgres:16 --restart=Never -- \
  pg_isready -h "$(terraform -chdir=envs/dev output -raw sql_private_ip)" -p 5432
```

HTTPS on dev: certificate ACTIVE, Gateway PROGRAMMED, redirect and TLS working (the load balancer takes 5-10 minutes):

```bash
gcloud certificate-manager certificates describe dev-app-cert --project=acme-dev --format='value(managed.state)'
kubectl --context dev get gateway -n infra external
curl -sI http://app.dev.example.com
curl -s https://app.dev.example.com/healthz
```

HTTPS on prod: certificate ACTIVE, Gateway PROGRAMMED, redirect and TLS working (the load balancer takes 5-10 minutes):

```bash
gcloud certificate-manager certificates describe prod-app-cert --project=acme-prod --format='value(managed.state)'
kubectl --context prod get gateway -n infra external
curl -sI http://app.example.com
curl -s https://app.example.com/healthz
```

## 6. GitHub Actions

`ci/` lets `.github/workflows/app.yaml` on `main` of `acme/app` push to the `apps` repository, and nothing else: no other repo, branch, workflow or pull request, and no access to the env projects. It runs after the bootstrap, since the repository must exist:

```bash
terraform -chdir=ci init
terraform -chdir=ci plan -out=tfplan
terraform -chdir=ci apply tfplan
terraform -chdir=ci output -raw wif_provider
```

Then in `acme/app`:

1. Copy `.github/workflows/app.yaml` there, at the same path. The trust names that path, so a renamed file can't push.
2. Under Settings → Secrets and variables → Actions → Variables, add `WIF_PROVIDER` with the output above. It's an ID, not a secret.
3. Fill in the placeholders in the workflow: your test commands, and if you want them, the e2e and deploy jobs. Images land as `europe-west1-docker.pkg.dev/acme-ops/apps/web:<commit SHA>`; rename `web` to your app.
4. Push to `main` and watch the run. A pull request runs the tests and the build, but never pushes.

## Before you go live

- Kubernetes Secrets are encrypted with the KMS key `gke-secrets` from `kms/<env>` (rotated every 90 days). Don't disable or destroy it: every Secret in the cluster becomes unreadable.
- Every env uses the same local `modules/platform`, so a module change hits all envs at their next apply. Once you're live, pin each env to a tagged version (`source = "git::https://...//modules/platform?ref=v1.2.0"`) and promote changes dev → prod.
- Each env keeps its network, cluster and database in one Terraform state: one apply, and no values to pass between states. Split it only when you have a reason, such as another team owning a part or slow plans. Start with the database: it holds the data and rarely changes, while the cluster changes often.
- **Splitting the database out later**, without recreating it. Try it on your least important env first, with the module pinned per env as above:
  1. Move `modules/platform/cloudsql.tf` and its outputs to a new root, `envs/<env>/database/main.tf`, with its own backend `prefix`. Pass in what it needs from the env: the network's name.
  2. In the module, leave a `removed` block (Terraform 1.7 or newer) with `lifecycle { destroy = false }` for each resource you moved. Apply the env: the plan must say they are no longer managed, not destroyed.
  3. In the new root, add an `import` block for each one. Apply only if the plan imports them all and destroys or replaces nothing.
  4. From then on, apply the env before its database, and tear down the database first.
- Terraform runs as you. For CI, create a service account in `acme-ops` with access to the env projects, and let the pipeline use it through Workload Identity Federation (GitHub Actions, GitLab and others support it), so no key files exist.
- VPC flow logs (every 5s, all metadata) and the logged deny-all firewall rule are billed per GB. If logging costs surprise you, lower `flow_sampling` or drop `log_config` in `modules/platform/network.tf` for non-prod envs.
- All resources carry the labels `env`, `platform` and `managed-by` (`default_labels` in `envs/<env>/main.tf`). Add `team` or `cost-center` there for billing reports.
- Check the maintenance windows (GKE 02:00-08:00 UTC: prod on weekends, other envs Tuesday and Wednesday, Cloud SQL: Sunday 03:00) in `modules/platform/cluster.tf` and `cloudsql.tf`.
- Other admission webhooks (Istio, Kyverno) on ports other than 443/10250 need a firewall rule that lets the control plane reach them. Copy the source range from `gcloud compute firewall-rules list --filter="name~gke-<env>-gke.*master"`.
- Only namespaces labelled `public-gateway=allowed` can attach routes to the public Gateway. Label a namespace on purpose, as a review step: anything in it can be published to the internet.
- `k8s/<env>/app.yaml` is a placeholder for a Service `web` (80 -> 8080, `/healthz`). Change it to match your app.
- Cloud Armor isn't included. Add a `google_compute_security_policy` and attach it with a `GCPBackendPolicy`.
- Use the Cloud SQL Auth Proxy with Workload Identity, or IAM DB auth. No passwords in manifests.
- **Tearing an env down:** delete the Gateway first (`kubectl --context <env> delete gateway -n infra external`) and wait until `gcloud compute forwarding-rules list --project=acme-<env>` no longer shows its load balancer. Terraform doesn't know about it, and can't delete the SSL policy and certificate map it uses. Then set `deletion_protection` on the cluster and Cloud SQL (there also `deletion_protection_enabled`) to `false` in the module, apply, and run `terraform destroy`. Leave `kms/<env>` alone: GCP never deletes key rings, so the key stays and the next apply of `envs/<env>` picks it up again. The NAT IPs and the ingress IP have `prevent_destroy`: `terraform state rm` them to keep the addresses, or remove the lifecycle block to let them go.

## Before you apply a change

After you edit the Terraform, check that every resource waits for the IAM grants and APIs it needs. A missing `depends_on` passes `plan` and often `apply`, and fails on a fresh env. Terraform doesn't warn about it, so read through what you added and compare it with the resources around it.

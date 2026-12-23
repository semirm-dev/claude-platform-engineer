# AKS platform plan: acme

An example for a made-up company, `acme`. Region `northeurope`. Includes AKS, Azure Database for PostgreSQL 16 (Flexible Server), public HTTPS entrypoint (Application Gateway for Containers, Let's Encrypt certificate, Gateway).

```
modules/platform/      shared Terraform module, same code for every env
envs/<env>/main.tf     one root per env: backend, provider, sizes, CIDR
subscriptions.json     the IDs of your subscriptions, filled in during bootstrap
ci/main.tf             lets GitHub Actions in acme/app push images, no secrets
.github/workflows/     the app pipeline: copy into acme/app
k8s/<env>/             Gateway + app wiring (HTTPS envs)
```

The files in `k8s/` are a starting point. Adjust them to fit your setup and tools: put them in your Helm charts, sync them with Argo CD or Flux, or apply them with kubectl as shown below.

## Environments

| Env | Subscription | HA | Zones | App nodes min/max | Machine | Pods/node | Max app pods | Hostname |
|---|---|---|---|---|---|---|---|---|
| dev | `acme-dev` | no | 1 | 2 / 4 | `Standard_D4as_v5` | 7 | 28 | `app.dev.example.com` |
| prod | `acme-prod` | yes | 3 | 3 / 6 | `Standard_D16as_v6` | 30 | 180 | `app.example.com` |

Nodes are sized for these peak app pods (medium pods): dev 20 (7 per node), prod 100 (30 per node). The smallest machine in each env's family that fits peak load on 6 nodes or fewer, plus 25% headroom; the cluster autoscaler moves between min and max.

Every cluster also runs a system pool for CoreDNS and the like: 3 × `Standard_D4as_v5` with HA, 1 without. AKS requires one, with at least 4 vCPUs per node and no Spot.

HA means nodes in 3 zones, with a node pool each, and a standby database in another zone. Non-HA envs run their nodes in one zone. The NAT gateway and the load balancer run in all zones either way. Sizes are starting points; change them in `envs/<env>/main.tf`.

## Address plan

Each env gets its own block from `10.0.0.0/8`, sized for its load: the smallest from `/22` up that holds 8 times the nodes it needs at peak. Every block is cut up the same way. Nothing overlaps, so you can peer the VNets or add a VPN later without renumbering.

Only nodes get an IP from the block, one each. Pods live in an overlay, `100.64.0.0/14`, that exists inside each cluster. They reach the outside with their node's IP.

| Env | Env block | Max nodes | Nodes | Load balancer | Database | Kept free for a 2nd region |
|---|---|---|---|---|---|---|
| dev | `10.10.0.0/22` 1,024 | 503 | `10.10.0.0/23` 512 | `10.10.2.0/24` | `10.10.3.0/26` | `10.10.4.0/22` |
| prod | `10.20.0.0/22` 1,024 | 503 | `10.20.0.0/23` 512 | `10.20.2.0/24` | `10.20.3.0/26` | `10.20.4.0/22` |

Subnets on Azure span all zones. What's left of the second half of each block is free for new subnets.

Pods use `100.64.0.0/14` and Kubernetes Services `172.20.0.0/16` in every cluster. Both only exist inside a cluster, so they can be the same everywhere, but don't connect a network that uses them (Tailscale and some carriers use parts of `100.64.0.0/10`).

Not used by this plan: `10.0.0.0/16` (hub / VPN transit).

### How far it scales

| Limit | Value | Set by | To go further |
|---|---|---|---|
| App nodes per env | the max above | `node_max` in `envs/<env>/main.tf` (autoscaler ceiling) | raise `node_max`, up to the max nodes of the block; multiples of 3 with HA |
| App pods per node | the pods/node above | CPU and memory of the machine type vs. medium pod requests | bigger machine type |
| Pods per node, any size | dev 110, prod 110 (about 10 go to system pods) | `max_pods_per_node` in `envs/<env>/main.tf` | up to 250; Terraform replaces the nodes |
| Nodes per cluster | 1,000 | `100.64.0.0/14`, a `/24` per node | a bigger `pod_cidr` in `modules/platform/aks.tf`; AKS can grow it in place, never shrink it |

## 1. One-time bootstrap

You need the Azure CLI, `kubectl`, `kubelogin` (`az aks install-cli` installs both), Helm and Terraform. Every env gets its own subscription, so a mistake or a leaked credential in dev can't reach prod.

**Subscriptions.** Create these in the portal (Subscriptions → Add), all in the same Entra tenant and **named exactly like this**. You must be Owner on each: Terraform hands out roles.

```
acme-ops
acme-dev
acme-prod
```

Azure calls a subscription by its ID, so write the IDs down once. Run everything from the folder this file is in:

```bash
az login
az account list --output json --query '{"acme-ops": [?name==`"acme-ops"`].id | [0], "acme-dev": [?name==`"acme-dev"`].id | [0], "acme-prod": [?name==`"acme-prod"`].id | [0]}' > subscriptions.json
cat subscriptions.json   # check: an ID for each, no null
```

Commit the file. The IDs aren't secret.

**Terraform state**, versioned so you can recover from a bad apply. Storage account names are global and take only letters and digits, so someone else may already have one. If so, pick another name and replace the old one in every file here, this one too (`grep -rl <old name> .` lists them). The same goes for `flow_logs_account`, set in `envs/<env>/main.tf`.

```bash
az group create --name ops --location northeurope --subscription acme-ops
az storage account create --name acmetfstate --resource-group ops --location northeurope --subscription acme-ops \
  --sku Standard_ZRS --allow-blob-public-access false --allow-shared-key-access false --min-tls-version TLS1_2
az storage account blob-service-properties update --account-name acmetfstate --resource-group ops --subscription acme-ops \
  --enable-versioning true --enable-delete-retention true --delete-retention-days 30
az storage container-rm create --name tfstate --storage-account acmetfstate --resource-group ops --subscription acme-ops

# Being Owner doesn't let you read blobs; this does. It takes a few minutes to work.
az role assignment create --role "Storage Blob Data Contributor" --assignee "$(az ad signed-in-user show --query id --output tsv)" \
  --scope "$(az storage account show --name acmetfstate --resource-group ops --subscription acme-ops --query id --output tsv)"
```

**Container images.** One registry in `acme-ops` serves every env, so prod runs the exact image you tested. Each env's apply lets its nodes pull from it. Its name is global too, so replace it the same way if it's taken:

```bash
az acr create --name acmeimages --resource-group ops --location northeurope --sku Standard --admin-enabled false --subscription acme-ops
```

Images are then `acmeimages.azurecr.io/web:<tag>`. Whoever applies an env needs to hand out roles on this registry (Owner, User Access Administrator or Role Based Access Control Administrator), since that apply grants the pull access; as Owner you can.

**Network Watcher**, which writes the flow logs. Azure allows one per region and subscription, so it's not in Terraform:

```bash
az group create --name NetworkWatcherRG --location northeurope --subscription acme-dev
az network watcher configure --resource-group NetworkWatcherRG --locations northeurope --enabled true --subscription acme-dev
az group create --name NetworkWatcherRG --location northeurope --subscription acme-prod
az network watcher configure --resource-group NetworkWatcherRG --locations northeurope --enabled true --subscription acme-prod
```

**Budgets.** Off in this example. Set `budget_amount` and `alert_emails` in `envs/<env>/main.tf` to get an email at 50%, 90% and 100% of it.

**Quotas and machine types.** New subscriptions start low, and the apply fails when it hits a limit. Check each env subscription, and ask for more in the portal (Quotas → Compute) if needed. You need, per machine family, max nodes × vCPUs per machine, plus 4 vCPUs of Dasv5 per system node, with some spare for upgrades:

```bash
az vm list-usage --location northeurope --subscription acme-dev --output table | grep -iE 'regional|asv5|asv6|dsv6'
az vm list-skus --location northeurope --subscription acme-dev --size Standard_D4as_v5 --zone --output table   # zones 1, 2 and 3, no restrictions
az vm list-usage --location northeurope --subscription acme-prod --output table | grep -iE 'regional|asv5|asv6|dsv6'
az vm list-skus --location northeurope --subscription acme-prod --size Standard_D16as_v6 --zone --output table   # zones 1, 2 and 3, no restrictions
```

Do the same for `Standard_D4as_v5`. If a type is missing or restricted, pick another family.

## 2. Apply each environment

Start with the least important env. The first apply takes 15-30 minutes, mostly the cluster and the database.

```bash
terraform -chdir=envs/dev init
terraform -chdir=envs/dev plan -out=tfplan
terraform -chdir=envs/dev apply tfplan
```

```bash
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

## 3. DNS

Create a record for each env at your DNS provider. The load balancer has no fixed IP, so it's a CNAME. Do this before the public entrypoint: the certificate needs it.

| Env | Record | Type | Value |
|---|---|---|---|
| dev | `app.dev.example.com` | CNAME | `terraform -chdir=envs/dev output -raw gateway_fqdn` |
| prod | `app.example.com` | CNAME | `terraform -chdir=envs/prod output -raw gateway_fqdn` |

<a id="cluster-access"></a>

## 4. Cluster access

Being Owner of the subscription doesn't let you into the cluster, so give yourself the role. No VPN or bastion: kubectl goes through the cluster's public endpoint, gated by Entra ID and by `kubectl_cidrs` in `envs/<env>/main.tf`. Does kubectl time out? Your IP isn't in that list.

```bash
az role assignment create --role "Azure Kubernetes Service RBAC Cluster Admin" \
  --assignee "$(az ad signed-in-user show --query id --output tsv)" --scope "$(terraform -chdir=envs/dev output -raw cluster_id)"
az aks get-credentials --name dev-aks --resource-group dev --context dev --subscription acme-dev
kubelogin convert-kubeconfig -l azurecli --context dev
kubectl --context dev get nodes   # "Forbidden" means the role hasn't arrived yet: wait a few minutes
```

```bash
az role assignment create --role "Azure Kubernetes Service RBAC Cluster Admin" \
  --assignee "$(az ad signed-in-user show --query id --output tsv)" --scope "$(terraform -chdir=envs/prod output -raw cluster_id)"
az aks get-credentials --name prod-aks --resource-group prod --context prod --subscription acme-prod
kubelogin convert-kubeconfig -l azurecli --context prod
kubectl --context prod get nodes   # "Forbidden" means the role hasn't arrived yet: wait a few minutes
```

Let teammates in the same way, ideally with a group's object ID as the assignee. Use `Azure Kubernetes Service RBAC Writer` or `... Reader` for less than admin; they also need `Azure Kubernetes Service Cluster User Role` for `get-credentials`.

## 5. Public entrypoint

The controller connects the Gateway to the load balancer Terraform made, and brings the Gateway API types. cert-manager gets the certificates. It goes in second, because it looks for those types when it starts.

Edit the placeholder Service name and ports in `k8s/<env>/app.yaml` before you apply it.

```bash
helm upgrade --install alb-controller oci://mcr.microsoft.com/application-lb/charts/alb-controller --version 1.13.1 \
  -n azure-alb-helm --create-namespace --kube-context dev --wait \
  --set albController.namespace=azure-alb-system \
  --set albController.podIdentity.clientID="$(terraform -chdir=envs/dev output -raw alb_client_id)"
kubectl --context dev wait --for=create gatewayclass/azure-alb-external --timeout=5m
kubectl --context dev wait --for=condition=Accepted gatewayclass/azure-alb-external --timeout=5m
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 \
  -n cert-manager --create-namespace --kube-context dev --wait \
  --set crds.enabled=true --set config.gatewayAPI.enabled=true
sed "s|ALB_ID|$(terraform -chdir=envs/dev output -raw alb_id)|" k8s/dev/gateway.yaml | kubectl --context dev apply -f -
kubectl --context dev apply -f k8s/dev/app.yaml
kubectl --context dev wait -n infra certificate/external-tls --for=condition=Ready --timeout=10m
kubectl --context dev wait -n infra gateway/external --for=condition=Programmed --timeout=10m
```

```bash
helm upgrade --install alb-controller oci://mcr.microsoft.com/application-lb/charts/alb-controller --version 1.13.1 \
  -n azure-alb-helm --create-namespace --kube-context prod --wait \
  --set albController.namespace=azure-alb-system \
  --set albController.podIdentity.clientID="$(terraform -chdir=envs/prod output -raw alb_client_id)"
kubectl --context prod wait --for=create gatewayclass/azure-alb-external --timeout=5m
kubectl --context prod wait --for=condition=Accepted gatewayclass/azure-alb-external --timeout=5m
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 \
  -n cert-manager --create-namespace --kube-context prod --wait \
  --set crds.enabled=true --set config.gatewayAPI.enabled=true
sed "s|ALB_ID|$(terraform -chdir=envs/prod output -raw alb_id)|" k8s/prod/gateway.yaml | kubectl --context prod apply -f -
kubectl --context prod apply -f k8s/prod/app.yaml
kubectl --context prod wait -n infra certificate/external-tls --for=condition=Ready --timeout=10m
kubectl --context prod wait -n infra gateway/external --for=condition=Programmed --timeout=10m
```

Until the certificate is ready the Gateway serves a temporary one, which browsers warn about. If it doesn't get ready, `kubectl get challenges -n infra` says why. Usually it's the DNS record.

If you sync `k8s/` with Argo CD or Flux, replace `ALB_ID` in the file itself.

## 6. Database password

Terraform created each server with a random password it didn't keep, so it's in no file and not in the state. Set your own, and put it in your password manager:

```bash
PASSWORD="$(openssl rand -hex 16)Aa1-"; echo "dev: $PASSWORD"
az postgres flexible-server update --name acme-dev-pg --resource-group dev --subscription acme-dev \
  --admin-password "$PASSWORD" --output none
PASSWORD="$(openssl rand -hex 16)Aa1-"; echo "prod: $PASSWORD"
az postgres flexible-server update --name acme-prod-pg --resource-group prod --subscription acme-prod \
  --admin-password "$PASSWORD" --output none
```

The admin user is `pgadmin`. Server names are global: if one is taken, change `name` in `modules/platform/flexible-server.tf` and here.

## 7. Verify

Run this per env (shown for `dev`):

```bash
kubectl config use-context dev
# nodes Ready, INTERNAL-IP in 10.10.0.0/23, EXTERNAL-IP <none>
kubectl get nodes -o wide -L topology.kubernetes.io/zone -L agentpool
# pod IPs in 100.64.0.0/14; system pods that share their node's network show its IP
kubectl get pods -A -o wide
# egress goes out through the NAT IP
terraform -chdir=envs/dev output nat_ip
kubectl run nat-test --rm -it --image=curlimages/curl --restart=Never -- curl -s https://ifconfig.me
# the database is reachable from the cluster
kubectl run pg-test --rm -it --image=postgres:16 --restart=Never -- \
  pg_isready -h "$(terraform -chdir=envs/dev output -raw db_endpoint)" -p 5432
```

HTTPS on dev: Gateway PROGRAMMED, redirect and TLS working:

```bash
kubectl --context dev get gateway -n infra external
curl -sI http://app.dev.example.com
curl -s https://app.dev.example.com/healthz
```

HTTPS on prod: Gateway PROGRAMMED, redirect and TLS working:

```bash
kubectl --context prod get gateway -n infra external
curl -sI http://app.example.com
curl -s https://app.example.com/healthz
```

## 8. GitHub Actions

`ci/` creates the identity `github-ci` in `acme-ops` and lets GitHub Actions on `main` of `acme/app` use it to push to `acmeimages`, and nothing else: no other repo, branch or pull request, and no access to the env subscriptions. Unlike GCP and AWS, Azure can't check which workflow file runs, so any workflow on `main` of that repo can push. It runs after the bootstrap, since the registry must exist.

First look up how GitHub names your repo in its tokens. Newer repos have IDs in there, and the trust must match exactly. You need the GitHub CLI (`gh`), logged in with access to the repo:

```bash
gh api repos/acme/app/actions/oidc/customization/sub \
  --jq '"github_subject = \"\(.sub_claim_prefix)\""' > ci/terraform.tfvars
cat ci/terraform.tfvars   # repo:acme/app, maybe with @<id> after each name
```

Commit that file, it holds no secrets. If you ever rename or transfer the repo, change its name in `ci/main.tf` too, then run this again and apply `ci/`.

```bash
terraform -chdir=ci init
terraform -chdir=ci plan -out=tfplan
terraform -chdir=ci apply tfplan
terraform -chdir=ci output
```

Then in `acme/app`:

1. Copy `.github/workflows/app.yaml` there, at the same path.
2. Under Settings → Secrets and variables → Actions → Variables, add `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID` with the outputs above. They're IDs, not secrets.
3. Fill in the placeholders in the workflow: your test commands, and if you want them, the e2e and deploy jobs. Images land as `acmeimages.azurecr.io/web:<commit SHA>`; rename `web` to your app.
4. Push to `main` and watch the run. A pull request runs the tests and the build, but never pushes.

## Before you go live

- **Keep `kubectl_cidrs` narrow**, for prod at least: only your office or VPN ranges. It's per env, in `envs/<env>/main.tf`. The module adds the env's NAT IP, which the nodes come in through.
- **Minor Kubernetes upgrades are yours to start.** Raise `kubernetes_version` by one minor version in `envs/<env>/main.tf` and apply, least important env first. Terraform upgrades the control plane, then the node pools. AKS supports a version for about a year. Don't let one run out: the cluster loses support, and Azure may upgrade it for you.
- Patches and node images install themselves on Sundays 03:00-07:00 UTC. Change the `maintenance_window` blocks in `modules/platform/aks.tf` if that's your busy time.
- Azure encrypts Kubernetes Secrets, disks and storage with keys it manages. If you must hold the keys yourself, look at `key_management_service` (etcd) and `disk_encryption_set_id` on the cluster. Give the first a key ID without a version: that's AKS's current encryption, with a version you get the old one.
- Every env uses the same local `modules/platform`, so a module change hits all envs at their next apply. Once you're live, pin each env to a tagged version (`source = "git::https://...//modules/platform?ref=v1.2.0"`) and promote changes dev → prod.
- Each env keeps its network, cluster and database in one Terraform state: one apply, and no values to pass between states. Split it only when you have a reason, such as another team owning a part or slow plans. Start with the database: it holds the data and rarely changes, while the cluster changes often.
- **Splitting the database out later**, without recreating it. Try it on your least important env first, with the module pinned per env as above:
  1. Move `modules/platform/flexible-server.tf` and its outputs to a new root, `envs/<env>/database/main.tf`, with its own backend `key`. Pass in what it needs from the env: the resource group, the VNet and the database subnet.
  2. In the module, leave a `removed` block with `lifecycle { destroy = false }` for each resource you moved. Apply the env: the plan must say they are no longer managed, not destroyed.
  3. In the new root, add an `import` block for each one. On the server, add `administrator_password_wo_version` to `ignore_changes` first, or the import sets a new random admin password. Apply only if the plan imports them all and destroys or replaces nothing.
  4. From then on, apply the env before its database, and tear down the database first.
- Terraform runs as you. For CI, create an app registration per env with a federated credential that trusts your CI's OIDC tokens (GitHub Actions, GitLab and others support it), so no secrets exist.
- NAT gateways are billed per GB. Traffic to storage in this region doesn't go through it.
- VNet flow logs go to the `...flow` storage accounts and the cluster's audit log to the Log Analytics workspace `<env>-aks`. Both expire: 90 days in prod, 30 elsewhere.
- Resources carry the tags `env`, `platform` and `managed-by`. Add `team` or `cost-center` in `envs/<env>/main.tf` if you need them. AKS's own resource groups (`MC_...`) are created by Azure; leave them alone.
- Only namespaces labelled `public-gateway=allowed` can attach routes to the public Gateway. Label a namespace on purpose, as a review step: anything in it can be published to the internet.
- `k8s/<env>/app.yaml` is a placeholder for a Service `web` (80 -> 8080, `/healthz`). Change it to match your app.
- Azure WAF isn't included. Create a WAF policy and attach it with a `WebApplicationFirewallPolicy` in the cluster.
- Create a user per app in the database, and don't run apps as the admin user. Connections must use TLS.
- Azure patches the database on Sundays from 03:00 UTC. Change `maintenance_window` on the server if that's your busy time.
- **Tearing an env down:** the cluster, the NAT IP, the load balancer's frontend and the database have `prevent_destroy`, so `terraform destroy` refuses on purpose. Remove those lifecycle lines from the module first, on a branch: every env shares it. Delete the Gateway before that (`kubectl delete gateway -n infra external`), so the controller lets go of the load balancer. Cancelling the subscription afterwards catches anything left behind.

## Before you apply a change

After you edit the Terraform, check that every resource waits for the IAM grants and APIs it needs. A missing `depends_on` passes `plan` and often `apply`, and fails on a fresh env. Terraform doesn't warn about it, so read through what you added and compare it with the resources around it.

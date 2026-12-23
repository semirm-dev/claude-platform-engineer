# EKS platform plan: acme

An example for a made-up company, `acme`. Region `eu-west-1`. Includes EKS with managed node groups, RDS (Postgres 16), public HTTPS entrypoint (load balancer, ACM certificate, Gateway).

```
modules/platform/      shared Terraform module, same code for every env
envs/<env>/main.tf     one root per env: backend, provider, sizes, CIDR
ci/main.tf             lets GitHub Actions in acme/app push images, no access keys
.github/workflows/     the app pipeline: copy into acme/app
k8s/<env>/             Gateway + app wiring (HTTPS envs)
```

The files in `k8s/` are a starting point. Adjust them to fit your setup and tools: put them in your Helm charts, sync them with Argo CD or Flux, or apply them with kubectl as shown below.

## Environments

| Env | Account | HA | Zones | Nodes min/max | Machine | Pods/node | Max app pods | NAT IPs | Hostname |
|---|---|---|---|---|---|---|---|---|---|
| dev | `acme-dev` | no | 1 | 2 / 4 | `t3a.xlarge` | 7 | 28 | 1 | `app.dev.example.com` |
| prod | `acme-prod` | yes | 3 | 3 / 6 | `m6a.4xlarge` | 31 | 186 | 3 | `app.example.com` |

Nodes are sized for these peak app pods (medium pods): dev 20 (7 per node), prod 100 (31 per node). The smallest machine in each env's family that fits peak load on 6 nodes or fewer, plus 25% headroom; the cluster autoscaler moves between min and max.

The EKS control plane always runs in several zones. HA means the nodes do too, in 3 zones with a node group and a NAT gateway each, and RDS keeps a standby in another zone. Non-HA envs run their nodes in one zone. Sizes are starting points; change them in `envs/<env>/main.tf`.

## Address plan

Each env gets its own block from `10.0.0.0/8`, sized for its load: the smallest from `/19` up that holds 8 times the nodes it needs at peak, or a `/16`, the most a VPC takes. Every block is cut up the same way. Nothing overlaps, so you can peer the VPCs or add a VPN later without renumbering.

Pods get their IPs from the same subnets as the nodes. Each zone's private subnet is a quarter of the block, and a node takes at most 144 IPs from it: 110 pods, a spare block of 16 and its own addresses. The last quarter holds the small subnets, and part of it stays free.

| Env | Env block | Max nodes | Private, one per zone (nodes + pods) | Public | Database | Control plane | Kept free for a 2nd region |
|---|---|---|---|---|---|---|---|
| dev | `10.10.0.0/17` 32,768 | 56 | `10.10.0.0/19`, `10.10.32.0/19`, `10.10.64.0/19` 8,192 each | `10.10.96.0/21` | `10.10.104.0/21` | `10.10.112.0/23` | `10.10.128.0/17` |
| prod | `10.20.0.0/18` 16,384 | 84 | `10.20.0.0/20`, `10.20.16.0/20`, `10.20.32.0/20` 4,096 each | `10.20.48.0/22` | `10.20.52.0/22` | `10.20.56.0/24` | `10.20.64.0/18` |

What gets an IP from each: **Private** every node and pod · **Public** load balancers and NAT gateways, nothing else · **Database** RDS, not routed to the internet · **Control plane** the network interfaces EKS uses to reach the nodes. Public, database and control plane are each cut into one subnet per zone.

Kubernetes Services use `172.20.0.0/16` in every cluster. It only exists inside a cluster, so it can be the same everywhere, but don't connect a network that uses it.

Not used by this plan: `10.0.0.0/16` (hub / VPN transit).

### How far it scales

| Limit | Value | Set by | To go further |
|---|---|---|---|
| App nodes per env | the max above | `node_max` in `envs/<env>/main.tf` (autoscaler ceiling) | raise `node_max`, up to the cluster limit; multiples of 3 with HA |
| App pods per node | the pods/node above | CPU and memory of the machine type vs. medium pod requests | bigger machine type |
| Pods per node, any size | 110 (about 10 go to system pods) | EKS, for machines with fewer than 30 vCPUs | machines with 30 vCPUs or more |
| Nodes per cluster | the max nodes above, doubling per block size up | each zone's private subnet divided by 144 | add a second range to the VPC with more private subnets, no rebuild |

## 1. One-time bootstrap

You need an AWS Organization with IAM Identity Center (SSO) turned on. Run the `organizations` commands from its management account, and nothing else there. Every env gets its own account, so a mistake or a leaked credential in dev can't reach prod.

Each account needs an email address nobody used for AWS before. `you+acme-dev@example.com` style addresses work with most providers.

```bash
aws sso login --profile <management>
aws organizations create-account --account-name acme-ops --email <EMAIL> --profile <management>
aws organizations create-account --account-name acme-dev --email <EMAIL> --profile <management>
aws organizations create-account --account-name acme-prod --email <EMAIL> --profile <management>
aws organizations list-accounts --query 'Accounts[].[Name,Id,Status]' --output table --profile <management>
```

In IAM Identity Center, give yourself `AdministratorAccess` on the new accounts. Then make one CLI profile per account, **named exactly like the account**: Terraform and the commands below use these names.

```bash
aws configure sso --profile acme-ops   # use region eu-west-1
aws configure sso --profile acme-dev
aws configure sso --profile acme-prod

aws sts get-caller-identity --profile acme-dev   # check: the right account ID
```

**Terraform state**, versioned so you can recover from a bad apply. Bucket names are global, so someone else may already have one. If so, pick another name and replace the old one in every file here, this one too (`grep -rl <old name> .` lists them). These buckets need free names too:

- Flow logs, `acme-<env>-flow-logs`: set in `modules/platform/network.tf`.

```bash
aws s3 mb s3://acme-tfstate --region eu-west-1 --profile acme-ops
aws s3api put-bucket-versioning --bucket acme-tfstate --versioning-configuration Status=Enabled --profile acme-ops
aws s3api put-public-access-block --bucket acme-tfstate --profile acme-ops \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
```

**Budgets.** Off in this example. Set `budget_amount` and `alert_emails` in `envs/<env>/main.tf` to get an email at 50%, 90% and 100% of it.

**Quotas.** New accounts start low, and the apply hangs or fails when it hits one. Check each env account, and ask for more in the Service Quotas console if needed (it can take a day):

```bash
P=<account profile>
# vCPUs of regular and Spot machines. You need node max × vCPUs per machine, with some spare
aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query Quota.Value --region eu-west-1 --profile $P
aws service-quotas get-service-quota --service-code ec2 --quota-code L-34B43A08 --query Quota.Value --region eu-west-1 --profile $P
```

**Container images.** One registry in `acme-ops` serves every env, so prod runs the exact image you tested. ECR has one repository per image; repeat this for each. The policy lets every account in your organization pull:

```bash
ORG=$(aws organizations describe-organization --query Organization.Id --output text --profile acme-ops)
aws ecr create-repository --repository-name apps/web --image-tag-mutability IMMUTABLE \
  --image-scanning-configuration scanOnPush=true --region eu-west-1 --profile acme-ops
aws ecr set-repository-policy --repository-name apps/web --region eu-west-1 --profile acme-ops --policy-text '{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": "*",
    "Action": ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"],
    "Condition": {"StringEquals": {"aws:PrincipalOrgID": "'"$ORG"'"}}
  }]
}'
```

Images are then `<acme-ops account ID>.dkr.ecr.eu-west-1.amazonaws.com/apps/web:<tag>`.

**Machine types.** Not every region has every type in every zone, and Terraform uses the first 3 zones EKS supports. Zone names can differ per account, so this checks each one. It should list each type 3 times per account; if a zone is missing, pick another family (envs without HA only need the first zone):

```bash
for P in acme-dev acme-prod; do
  ZONES=$(aws ec2 describe-availability-zones --region eu-west-1 --profile $P --filters Name=zone-type,Values=availability-zone Name=state,Values=available \
    --query 'AvailabilityZones[?!contains(`["use1-az3","cac1-az3"]`, ZoneId)].[ZoneName]' --output text | sort | head -3 | paste -sd, -)
  echo "$P: $ZONES"
  aws ec2 describe-instance-type-offerings --location-type availability-zone --region eu-west-1 --profile $P \
    --filters Name=location,Values=$ZONES Name=instance-type,Values=t3a.xlarge,m6a.4xlarge \
    --query 'InstanceTypeOfferings[].[InstanceType,Location]' --output text | sort -u
done
```

## 2. Apply each environment

Start with the least important env. The first apply takes 20-30 minutes, mostly the cluster and RDS.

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

Every new account comes with a default VPC that has public subnets. Nothing here uses it, so delete it in each account (VPC console → Your VPCs → Delete).

## 3. Certificates

Each env with HTTPS has a certificate waiting for proof that you own the name. Read the record and create it at your DNS provider, then wait until it's issued:

```bash
terraform -chdir=envs/dev output cert_dns_record   # CNAME for app.dev.example.com
aws acm wait certificate-validated --region eu-west-1 --profile acme-dev --certificate-arn \
  "$(aws acm list-certificates --query "CertificateSummaryList[?DomainName=='app.dev.example.com'].CertificateArn | [0]" --output text --region eu-west-1 --profile acme-dev)"
```

```bash
terraform -chdir=envs/prod output cert_dns_record   # CNAME for app.example.com
aws acm wait certificate-validated --region eu-west-1 --profile acme-prod --certificate-arn \
  "$(aws acm list-certificates --query "CertificateSummaryList[?DomainName=='app.example.com'].CertificateArn | [0]" --output text --region eu-west-1 --profile acme-prod)"
```

Keep the record: AWS checks it again every time it renews the certificate.

## 4. Cluster access and add-ons

Whoever ran the apply is cluster admin. No VPN or bastion: kubectl goes through the cluster's public endpoint, gated by IAM and by `kubectl_cidrs` in `envs/<env>/main.tf`. Does kubectl time out? Your IP isn't in that list.

The autoscaler adds and removes nodes between min and max. Its version must match the cluster's Kubernetes version (1.36):

```bash
helm repo add autoscaler https://kubernetes.github.io/autoscaler
helm repo add eks https://aws.github.io/eks-charts
helm repo update
```

```bash
aws eks update-kubeconfig --name dev-eks --alias dev --region eu-west-1 --profile acme-dev
helm upgrade --install cluster-autoscaler autoscaler/cluster-autoscaler --version 9.61.0 -n kube-system --kube-context dev --wait \
  --set image.tag=v1.36.2 \
  --set autoDiscovery.clusterName=dev-eks \
  --set awsRegion=eu-west-1 \
  --set rbac.serviceAccount.name=cluster-autoscaler \
  --set extraArgs.balance-similar-node-groups=true
```

```bash
aws eks update-kubeconfig --name prod-eks --alias prod --region eu-west-1 --profile acme-prod
helm upgrade --install cluster-autoscaler autoscaler/cluster-autoscaler --version 9.61.0 -n kube-system --kube-context prod --wait \
  --set image.tag=v1.36.2 \
  --set autoDiscovery.clusterName=prod-eks \
  --set awsRegion=eu-west-1 \
  --set rbac.serviceAccount.name=cluster-autoscaler \
  --set extraArgs.balance-similar-node-groups=true
```

To let a teammate in, give their IAM role an access entry. Change the policy to `AmazonEKSEditPolicy` or `AmazonEKSViewPolicy` for less than admin:

```bash
aws eks create-access-entry --cluster-name <env>-eks --principal-arn <ROLE_ARN> --region eu-west-1 --profile acme-<env>
aws eks associate-access-policy --cluster-name <env>-eks --principal-arn <ROLE_ARN> --region eu-west-1 --profile acme-<env> \
  --policy-arn arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy --access-scope type=cluster
```

## 5. Public entrypoint

The AWS Load Balancer Controller turns the Gateway into an Application Load Balancer. The Gateway API types go in first, because the controller looks for them when it starts.

Edit the placeholder Service name and ports in `k8s/<env>/app.yaml` before you apply it.

```bash
kubectl --context dev apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version 3.7.1 -n kube-system --kube-context dev --wait \
  --set clusterName=dev-eks \
  --set region=eu-west-1 \
  --set vpcId="$(terraform -chdir=envs/dev output -raw vpc_id)" \
  --set serviceAccount.name=aws-load-balancer-controller
kubectl --context dev apply -f k8s/dev/gateway.yaml
kubectl --context dev apply -f k8s/dev/app.yaml
kubectl --context dev wait -n infra gateway/external --for=condition=Programmed --timeout=10m
kubectl --context dev get gateway -n infra external -o jsonpath='{.status.addresses[0].value}'
```

```bash
kubectl --context prod apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.0/standard-install.yaml
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller --version 3.7.1 -n kube-system --kube-context prod --wait \
  --set clusterName=prod-eks \
  --set region=eu-west-1 \
  --set vpcId="$(terraform -chdir=envs/prod output -raw vpc_id)" \
  --set serviceAccount.name=aws-load-balancer-controller
kubectl --context prod apply -f k8s/prod/gateway.yaml
kubectl --context prod apply -f k8s/prod/app.yaml
kubectl --context prod wait -n infra gateway/external --for=condition=Programmed --timeout=10m
kubectl --context prod get gateway -n infra external -o jsonpath='{.status.addresses[0].value}'
```

The last command prints the load balancer's name. Create a record for each env at your DNS provider. It has no fixed IP, so use a CNAME, or an alias record in Route 53:

| Env | Record | Type | Value |
|---|---|---|---|
| dev | `app.dev.example.com` | CNAME | the printed name |
| prod | `app.example.com` | CNAME | the printed name |

Deleting the Gateway deletes the load balancer, and a new one gets a new name.

## 6. Verify

Run this per env (shown for `dev`):

```bash
kubectl config use-context dev
# nodes Ready, INTERNAL-IP in 10.10.0.0/19, EXTERNAL-IP <none>
kubectl get nodes -o wide -L topology.kubernetes.io/zone
# pod IPs from the same subnets
kubectl get pods -A -o wide
# the autoscaler runs and found the node groups
kubectl logs -n kube-system -l app.kubernetes.io/instance=cluster-autoscaler --tail=20
# egress goes out through one of the NAT IPs
terraform -chdir=envs/dev output nat_ips
kubectl run nat-test --rm -it --image=curlimages/curl --restart=Never -- curl -s https://checkip.amazonaws.com
# RDS reachable from the cluster
kubectl run pg-test --rm -it --image=postgres:16 --restart=Never -- \
  pg_isready -h "$(terraform -chdir=envs/dev output -raw db_endpoint)" -p 5432
# the admin user and password
aws secretsmanager get-secret-value --query SecretString --output text --region eu-west-1 --profile acme-dev \
  --secret-id "$(terraform -chdir=envs/dev output -raw db_secret_arn)"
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

## 7. GitHub Actions

`ci/` lets `.github/workflows/app.yaml` on `main` of `acme/app` push to the `apps/*` ECR repositories in `acme-ops`, and nothing else: no other repo, branch, workflow or pull request, and no access to the env accounts. It runs after the bootstrap, since the repositories must exist. An account holds one GitHub OIDC provider: if `acme-ops` already has one, import it first with `terraform -chdir=ci import aws_iam_openid_connect_provider.github arn:aws:iam::<account ID>:oidc-provider/token.actions.githubusercontent.com`.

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
terraform -chdir=ci output -raw ci_role_arn
```

Then in `acme/app`:

1. Copy `.github/workflows/app.yaml` there, at the same path. The trust names that path, so a renamed file can't push.
2. Under Settings → Secrets and variables → Actions → Variables, add `AWS_ROLE_ARN` with the output above. It's an ID, not a secret.
3. Fill in the placeholders in the workflow: your test commands, and if you want them, the e2e and deploy jobs. Images land in `apps/web` tagged with the commit SHA; rename `web` to your app, and create one ECR repository per app as in the bootstrap.
4. Push to `main` and watch the run. A pull request runs the tests and the build, but never pushes.

## Before you go live

- **Keep `kubectl_cidrs` narrow**, for prod at least: only your office or VPN ranges. It's per env, in `envs/<env>/main.tf`.
- **Turn on CloudTrail and GuardDuty for the whole organization.** CloudTrail records who did what in every account, GuardDuty flags suspicious activity. This example sets up neither, since they belong to the organization and not to one env.
- **Kubernetes upgrades are yours to start.** Raise `kubernetes_version` by one minor version in `envs/<env>/main.tf` and apply, least important env first. Terraform upgrades the control plane, then the nodes one by one, then the add-ons. Then raise the autoscaler's `image.tag` to match. EKS supports a version for 14 months. After that it upgrades the cluster by itself (`upgrade_policy`), so don't let it come to that in prod.
- **Node images don't update by themselves either.** EKS releases patched ones every few weeks. Roll them out with `aws eks update-nodegroup-version --cluster-name <env>-eks --nodegroup-name app-1` (and the other groups), dev first.
- Everything the Kubernetes API stores, Secrets included, is encrypted with the KMS key `<env>-eks-secrets` (rotated yearly). Don't disable or delete it while the cluster exists: without it the cluster stops working, and once it's deleted can't be recovered.
- Every env uses the same local `modules/platform`, so a module change hits all envs at their next apply. Once you're live, pin each env to a tagged version (`source = "git::https://...//modules/platform?ref=v1.2.0"`) and promote changes dev → prod.
- Each env keeps its network, cluster and database in one Terraform state: one apply, and no values to pass between states. Split it only when you have a reason, such as another team owning a part or slow plans. Start with the database: it holds the data and rarely changes, while the cluster changes often.
- **Splitting the database out later**, without recreating it. Try it on your least important env first, with the module pinned per env as above:
  1. Move `modules/platform/rds.tf` and its outputs to a new root, `envs/<env>/database/main.tf`, with its own backend `key`. Pass in what it needs from the env: the VPC, the database subnets and the cluster's security group.
  2. In the module, leave a `removed` block with `lifecycle { destroy = false }` for each resource you moved. Apply the env: the plan must say they are no longer managed, not destroyed.
  3. In the new root, add an `import` block for each one except `random_id`, which may be created again. Apply only if the plan imports the rest and destroys or replaces nothing.
  4. From then on, apply the env before its database, and tear down the database first.
- Terraform runs as you. For CI, create a role per env account that trusts your CI's OIDC tokens (GitHub Actions, GitLab and others support it), so no access keys exist. CI then needs profiles with the same names, or drop `profile` from the providers.
- NAT gateways and traffic between zones are billed per GB. If a service moves a lot of data, keep its calls inside a zone (`trafficDistribution: PreferClose` on the Service).
- VPC flow logs go to `acme-<env>-flow-logs` and the cluster's audit log to CloudWatch. Both expire: 90 days in prod, 30 elsewhere.
- Resources carry the tags `env`, `platform` and `managed-by` (`default_tags` in `envs/<env>/main.tf`). Turn them on as cost allocation tags in the billing console, and add `team` or `cost-center` there if you need them.
- The cluster has no default StorageClass. Name one in each PersistentVolumeClaim, with provisioner `ebs.csi.aws.com`.
- Only namespaces labelled `public-gateway=allowed` can attach routes to the public Gateway. Label a namespace on purpose, as a review step: anything in it can be published to the internet.
- `k8s/<env>/app.yaml` is a placeholder for a Service `web` (80 -> 8080, `/healthz`). Change it to match your app.
- AWS WAF isn't included. Create a web ACL and set it under `wafV2` in the LoadBalancerConfiguration in `k8s/<env>/gateway.yaml`.
- When you upgrade the load balancer controller, take its new IAM policy into `modules/platform/lbc-policy.json` and apply its CRDs by hand: Helm doesn't upgrade them.
- Create a user per app in the database, and don't run apps as the admin user. Connections must use TLS.
- Database backups stay in this region and account, and the automated ones go when the database is deleted. If prod must survive losing a region, copy them to a second one with `aws_db_instance_automated_backups_replication`, which costs extra.
- RDS patches itself on Sundays 03:00-04:00 UTC. Change `maintenance_window` in `modules/platform/rds.tf` if that's your busy time.
- **Tearing an env down:** delete the Gateway first (`kubectl delete gateway -n infra external`) and wait until its load balancer is gone, since Terraform doesn't know about it and can't delete the network under it. Then set `deletion_protection = false` on the cluster and the database in the module, apply, and run `terraform destroy`. The NAT IPs have `prevent_destroy`: `terraform state rm` them to keep them, or remove the lifecycle block to let them go. The flow logs bucket can't be deleted while it holds logs: empty it first (S3 console → Empty), and again if the destroy still stops on it, since the last logs arrive late.

## Before you apply a change

After you edit the Terraform, check that every resource waits for the IAM grants and APIs it needs. A missing `depends_on` passes `plan` and often `apply`, and fails on a fresh env. Terraform doesn't warn about it, so read through what you added and compare it with the resources around it.

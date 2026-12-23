# Postgres with CloudNativePG

Run this once per env. **Watch out:** Helm installs into whichever cluster kubectl points at, so switch first with `kubectl config use-context <env>`.

**Let the control plane reach the CNPG webhook.** The operator's admission webhook listens on 9443. Private GKE clusters only let the control plane reach nodes on 443 and 10250, so without this rule `kubectl apply` of a `Cluster` fails with `failed calling webhook ... context deadline exceeded`. The rule copies its source range from GKE's own control-plane rule:

```bash
ENV=<env>; P=acme-$ENV
SRC=$(gcloud compute firewall-rules list --project=$P \
  --filter="name~^gke-$ENV-gke-.*-master$" --format='value(sourceRanges.list())')
echo "control plane range: $SRC"   # empty? see the note below
gcloud compute firewall-rules create $ENV-allow-cp-webhooks --project=$P --network=$ENV-vpc \
  --direction=INGRESS --source-ranges="$SRC" --target-tags=gke-$ENV --allow=tcp:9443
```

If `SRC` comes back empty, your cluster has no separate control-plane rule. Apply the manifests below anyway: if they go through, you don't need the rule. If they time out, get the range from `gcloud container clusters describe $ENV-gke --location=<location> --project=$P --format='yaml(privateClusterConfig)'`.

**Install the add-ons** (cert-manager is needed by the Barman Cloud plugin):

```bash
helm repo add jetstack https://charts.jetstack.io
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm repo update

helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --set crds.enabled=true --wait
helm upgrade --install cnpg cnpg/cloudnative-pg -n cnpg-system --create-namespace --wait
helm upgrade --install barman-cloud cnpg/plugin-barman-cloud -n cnpg-system --wait
```

Pin chart versions (`--version`) once this works, so a re-run doesn't silently upgrade the operator.

**Create the database:**

```bash
kubectl --context dev apply -f k8s/dev/postgres.yaml
```

```bash
kubectl --context prod apply -f k8s/prod/postgres.yaml
```

Apps connect to `pg-rw.db.svc.cluster.local:5432` (read-write) or `pg-ro` (read-only replicas). CNPG writes credentials to the secret `pg-app` in namespace `db`. Apps in other namespaces can't read it directly: copy it with External Secrets / Secret Manager, or create app-specific users. The NetworkPolicy only lets namespace `app` reach port 5432. Add your namespaces there.

## Verify

Per env, shown for `dev`:

```bash
# Postgres: STATUS "Cluster in healthy state", 1 ready instance(s)
kubectl get cluster -n db pg
kubectl get pods -n db -L topology.kubernetes.io/zone -o wide
# WAL archiving works and a first backup lands in GCS
kubectl get cluster -n db pg -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'   # True
kubectl apply -f - <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: pg-first
  namespace: db
spec:
  cluster:
    name: pg
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
kubectl get backup -n db pg-first   # PHASE completed
gcloud storage ls gs://acme-dev-pg-backups/
```

## Before you go live

- **Do a restore drill** before you trust the backups: create a second `Cluster` with `bootstrap.recovery` pointing at the `pg-backups` ObjectStore, in a scratch namespace, and check the data.
- Add monitoring: CNPG exposes metrics on port 9187. Enable `spec.monitoring.enablePodMonitor` if you run the Prometheus operator, and alert on replication lag and failed backups.
- Disk is `pd-ssd` with `allowVolumeExpansion`. Grow it by raising `storage.size` in the Cluster, not by resizing disks by hand.
- The StorageClass uses `reclaimPolicy: Retain`, so deleting the Cluster leaves its disks behind. Clean them up on purpose with `kubectl get pv` and `gcloud compute disks list`.
- Postgres major upgrades are your job now: test them in a non-prod env first.

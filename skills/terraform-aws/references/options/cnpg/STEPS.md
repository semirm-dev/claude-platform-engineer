# Postgres with CloudNativePG

Run this once per env. **Watch out:** Helm installs into whichever cluster kubectl points at, so switch first with `kubectl config use-context <env>`.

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

Apps connect to `pg-rw.db.svc.cluster.local:5432` (read-write) or `pg-ro` (read-only replicas). CNPG writes credentials to the secret `pg-app` in namespace `db`. Apps in other namespaces can't read it directly: copy it with External Secrets / Secrets Manager, or create app-specific users. The NetworkPolicy only lets namespace `app` reach port 5432. Add your namespaces there.

## Verify

Per env, shown for `dev`:

```bash
# Postgres: STATUS "Cluster in healthy state", 1 ready instance(s)
kubectl get cluster -n db pg
kubectl get pods -n db -L topology.kubernetes.io/zone -o wide
# WAL archiving works and a first backup lands in S3
kubectl get cluster -n db pg -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'   # True
kubectl apply -f - <<'YAML'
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
YAML
kubectl get backup -n db pg-first   # PHASE completed
aws s3 ls --recursive s3://acme-dev-pg-backups/ --profile acme-dev
```

## Before you go live

- **Do a restore drill** before you trust the backups: create a second `Cluster` with `bootstrap.recovery` pointing at the `pg-backups` ObjectStore, in a scratch namespace, and check the data. It needs the same S3 access, so add a Pod Identity association for its service account.
- Add monitoring: CNPG exposes metrics on port 9187. Enable `spec.monitoring.enablePodMonitor` if you run the Prometheus operator, and alert on replication lag and failed backups.
- Postgres major upgrades are your job now: test them in a non-prod env first.
- Disks are `gp3` with `allowVolumeExpansion`. Grow them by raising the storage size in `k8s/<env>/postgres.yaml`, not by resizing disks by hand.
- The StorageClass uses `reclaimPolicy: Retain`, so deleting the database leaves its disks behind. Clean them up on purpose with `kubectl get pv` and `aws ec2 describe-volumes`.

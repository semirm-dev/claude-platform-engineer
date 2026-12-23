# Postgres with CloudNativePG

**Install the add-ons** (cert-manager is needed by the Barman Cloud plugin; envs with HTTPS already have it), then create the database. The `sed` fills in the identity that writes the backups. If you use Argo CD or Flux, replace it in the file itself.

```bash
helm repo add cnpg https://cloudnative-pg.github.io/charts
helm repo update
```

```bash
helm upgrade --install cnpg cnpg/cloudnative-pg -n cnpg-system --create-namespace --kube-context dev --wait
helm upgrade --install barman-cloud cnpg/plugin-barman-cloud -n cnpg-system --kube-context dev --wait
sed "s|BACKUP_CLIENT_ID|$(terraform -chdir=envs/dev output -raw backup_client_id)|" k8s/dev/postgres.yaml | kubectl --context dev apply -f -
```

```bash
helm upgrade --install cnpg cnpg/cloudnative-pg -n cnpg-system --create-namespace --kube-context prod --wait
helm upgrade --install barman-cloud cnpg/plugin-barman-cloud -n cnpg-system --kube-context prod --wait
sed "s|BACKUP_CLIENT_ID|$(terraform -chdir=envs/prod output -raw backup_client_id)|" k8s/prod/postgres.yaml | kubectl --context prod apply -f -
```

Pin the operator's chart version (`--version`) once this works, so a re-run doesn't silently upgrade it.

Apps connect to `pg-rw.db.svc.cluster.local:5432` (read-write) or `pg-ro` (read-only replicas). CNPG writes credentials to the secret `pg-app` in namespace `db`. Apps in other namespaces can't read it directly: copy it with External Secrets / Key Vault, or create app-specific users. The NetworkPolicy only lets namespace `app` reach port 5432. Add your namespaces there.

## Verify

Per env, shown for `dev`:

```bash
# Postgres: STATUS "Cluster in healthy state", 1 ready instance(s)
kubectl get cluster -n db pg
kubectl get pods -n db -L topology.kubernetes.io/zone -o wide
# WAL archiving works and a first backup lands in the storage account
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
az storage blob list --account-name acmedevbak --container-name pg-backups --auth-mode login --query '[].name' --output tsv
```

## Before you go live

- **Do a restore drill** before you trust the backups: create a second `Cluster` with `bootstrap.recovery` pointing at the `pg-backups` ObjectStore, in a scratch namespace, and check the data. It needs the same storage access, so add a federated credential for its service account.
- Add monitoring: CNPG exposes metrics on port 9187. Enable `spec.monitoring.enablePodMonitor` if you run the Prometheus operator, and alert on replication lag and failed backups.
- Postgres major upgrades are your job now: test them in a non-prod env first.
- Disks are Premium SSD with `allowVolumeExpansion`. Grow them by raising the storage size in `k8s/<env>/postgres.yaml`, not by resizing disks by hand.
- The StorageClass uses `reclaimPolicy: Retain`, so deleting the database leaves its disks behind. Clean them up on purpose with `kubectl get pv` and `az disk list`.

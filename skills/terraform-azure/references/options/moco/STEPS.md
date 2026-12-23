# MySQL with MOCO

**Install the add-ons** (MOCO needs cert-manager for its webhook certificates; envs with HTTPS already have it), then create the database. The `sed` fills in the identity that writes the backups. If you use Argo CD or Flux, replace it in the file itself.

```bash
helm repo add moco https://cybozu-go.github.io/moco/
helm repo update
```

```bash
helm upgrade --install moco moco/moco -n moco-system --create-namespace --kube-context dev --wait
sed -e "s|BACKUP_CLIENT_ID|$(terraform -chdir=envs/dev output -raw backup_client_id)|" \
  -e "s|BACKUP_TENANT_ID|$(terraform -chdir=envs/dev output -raw tenant_id)|" k8s/dev/mysql.yaml | kubectl --context dev apply -f -
```

```bash
helm upgrade --install moco moco/moco -n moco-system --create-namespace --kube-context prod --wait
sed -e "s|BACKUP_CLIENT_ID|$(terraform -chdir=envs/prod output -raw backup_client_id)|" \
  -e "s|BACKUP_TENANT_ID|$(terraform -chdir=envs/prod output -raw tenant_id)|" k8s/prod/mysql.yaml | kubectl --context prod apply -f -
```

Pin the operator's chart version (`--version`) once this works, so a re-run doesn't silently upgrade it.

Apps connect to `moco-mysql-primary.db.svc.cluster.local:3306` (read-write) or `moco-mysql-replica` (read-only replicas). MOCO writes passwords to the secret `moco-mysql` in namespace `db`: `WRITABLE_PASSWORD` for user `moco-writable`, `READONLY_PASSWORD` for `moco-readonly`. Create a database and app-specific users with `moco-writable`, e.g. with the [`kubectl moco`](https://github.com/cybozu-go/moco/releases/latest) plugin: `kubectl moco -n db mysql -u moco-writable mysql -- -e "CREATE DATABASE app"`. Apps in other namespaces can't read the secret directly: copy it with External Secrets / Key Vault. The NetworkPolicy only lets namespace `app` reach port 3306. Add your namespaces there.

## Verify

Per env, shown for `dev`:

```bash
# MySQL: AVAILABLE and HEALTHY True, 1 ready instance(s)
kubectl get mysqlcluster -n db mysql
kubectl get pods -n db -L topology.kubernetes.io/zone -o wide
# a first backup lands in the storage account
kubectl create job -n db --from=cronjob/moco-backup-mysql mysql-first
kubectl wait -n db --for=condition=complete job/mysql-first --timeout=15m
az storage blob list --account-name acmedevbak --container-name mysql-backups --auth-mode login --query '[].name' --output tsv
```

## Before you go live

- **Do a restore drill** before you trust the backups: create a second `MySQLCluster` with `spec.restore` (source `mysql` in `db`, a `restorePoint`, and the same job config as the BackupPolicy) in a scratch namespace, and check the data. It needs the same storage access, so add a federated credential for its service account.
- Add monitoring: enable `spec.collectors` in the MySQLCluster for mysqld_exporter metrics if you run Prometheus, and alert on replication delay and failed `moco-backup-mysql` jobs.
- MySQL major upgrades are your job now: test them in a non-prod env first.
- Disks are Premium SSD with `allowVolumeExpansion`. Grow them by raising the storage size in `k8s/<env>/mysql.yaml`, not by resizing disks by hand.
- The StorageClass uses `reclaimPolicy: Retain`, so deleting the database leaves its disks behind. Clean them up on purpose with `kubectl get pv` and `az disk list`.

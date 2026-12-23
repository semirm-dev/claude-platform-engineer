# MySQL with MOCO

Run this once per env. **Watch out:** Helm installs into whichever cluster kubectl points at, so switch first with `kubectl config use-context <env>`.

**Install the add-ons** (MOCO needs cert-manager for its webhook certificates):

```bash
helm repo add jetstack https://charts.jetstack.io
helm repo add moco https://cybozu-go.github.io/moco/
helm repo update

helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  --set crds.enabled=true --wait
helm upgrade --install moco moco/moco -n moco-system --create-namespace --wait
```

Pin chart versions (`--version`) once this works, so a re-run doesn't silently upgrade the operator.

**Create the database:**

```bash
kubectl --context dev apply -f k8s/dev/mysql.yaml
```

```bash
kubectl --context prod apply -f k8s/prod/mysql.yaml
```

Apps connect to `moco-mysql-primary.db.svc.cluster.local:3306` (read-write) or `moco-mysql-replica` (read-only replicas). MOCO writes passwords to the secret `moco-mysql` in namespace `db`: `WRITABLE_PASSWORD` for user `moco-writable`, `READONLY_PASSWORD` for `moco-readonly`. Create a database and app-specific users with `moco-writable`, e.g. with the [`kubectl moco`](https://github.com/cybozu-go/moco/releases/latest) plugin: `kubectl moco -n db mysql -u moco-writable mysql -- -e "CREATE DATABASE app"`. Apps in other namespaces can't read the secret directly: copy it with External Secrets / Secrets Manager. The NetworkPolicy only lets namespace `app` reach port 3306. Add your namespaces there.

## Verify

Per env, shown for `dev`:

```bash
# MySQL: AVAILABLE and HEALTHY True, 1 ready instance(s)
kubectl get mysqlcluster -n db mysql
kubectl get pods -n db -L topology.kubernetes.io/zone -o wide
# a first backup lands in S3
kubectl create job -n db --from=cronjob/moco-backup-mysql mysql-first
kubectl wait -n db --for=condition=complete job/mysql-first --timeout=15m
aws s3 ls --recursive s3://acme-dev-mysql-backups/ --profile acme-dev
```

## Before you go live

- **Do a restore drill** before you trust the backups: create a second `MySQLCluster` with `spec.restore` (source `mysql` in `db`, a `restorePoint`, and the same bucket config as the BackupPolicy) in a scratch namespace, and check the data. It needs the same S3 access, so add a Pod Identity association for its service account.
- Add monitoring: enable `spec.collectors` in the MySQLCluster for mysqld_exporter metrics if you run Prometheus, and alert on replication delay and failed `moco-backup-mysql` jobs.
- MySQL major upgrades are your job now: test them in a non-prod env first.
- Disks are `gp3` with `allowVolumeExpansion`. Grow them by raising the storage size in `k8s/<env>/mysql.yaml`, not by resizing disks by hand.
- The StorageClass uses `reclaimPolicy: Retain`, so deleting the database leaves its disks behind. Clean them up on purpose with `kubectl get pv` and `aws ec2 describe-volumes`.

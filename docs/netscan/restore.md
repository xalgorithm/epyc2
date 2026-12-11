# netscan Postgres restore runbook

**RTO target: under 30 minutes** from the decision to restore until the
scanner and web are writing again. RPO: the last archived WAL segment
(continuous archiving, async push to NFS).

| Thing | Where |
|---|---|
| StatefulSet / pod | `netscan/netscan-postgres` / `netscan-postgres-0` (node `prime`, label `netscan.home/db=true`) |
| Data PVC | `data-netscan-postgres-0`, StorageClass `local-path` (Retain), PGDATA `/var/lib/postgresql/data/pgdata` |
| pgBackRest repo | NFS `192.168.0.7:/data/kubernetes/backups/netscan-postgres/pgbackrest`, stanza `netscan`, encrypted (aes-256-cbc) |
| Logical dumps | same NFS export, `logical/netscan-<UTC timestamp>.dump` (`pg_dump -Fc`, 14 daily + 8 weekly) |
| Backup status | same NFS export, `status/` (verify.json, watchdog dedupe files) |
| Config | ConfigMap `pgbackrest-conf`; cipher pass only in Secret `netscan-backup` key `cipher-pass` |

The cipher passphrase is `netscan_pgbackrest_cipher_pass` in the untracked
tfvars. Without it, no pgBackRest backup can be read. Keep an offline copy.

All commands use `kubectl --context energon`. Abbreviated below as `k`:

```bash
alias k='kubectl --context energon'
```

---

## 0. Look first

```bash
k -n netscan get pods,pvc -o wide
k -n netscan exec netscan-postgres-0 -c backup-agent -- pgbackrest --stanza=netscan info
k -n netscan exec netscan-postgres-0 -c backup-agent -- cat /backup-repo/status/verify.json
k -n netscan exec netscan-postgres-0 -c backup-agent -- ls -la /backup-repo/logical
```

If the pod is down, use the restore pod from section 1 to run `info`.

Stop writers before any restore so nothing writes to a database you are
about to replace (names from the netscan app deployment):

```bash
k -n netscan get deploy,ds
k -n netscan scale deploy --all --replicas=0      # web etc.
# the scanner (hostNetwork) - scale its deployment/daemonset the same way
```

---

## 1. Restore pod (used by sections 2, 3 and 5)

A one-off pod on the DB node, with the data PVC, the NFS repo and the
pgBackRest config mounted, running as UID 999 like the real pod.
`NODE` is the node holding (or that will hold) the data.

```bash
NODE=prime
cat > /tmp/netscan-restore-pod.yaml <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: netscan-restore
  namespace: netscan
  labels: {app: netscan-restore, project: netscan, environment: home, managed-by: manual}
spec:
  nodeSelector: {kubernetes.io/hostname: ${NODE}}
  restartPolicy: Never
  securityContext:
    runAsUser: 999
    runAsGroup: 999
    runAsNonRoot: true
    fsGroup: 999
    seccompProfile: {type: RuntimeDefault}
  initContainers:
    - name: fix-perms
      image: busybox:1.37.0
      command: ["chown", "999:999", "/var/lib/postgresql/data"]
      securityContext:
        runAsUser: 0
        runAsNonRoot: false
        allowPrivilegeEscalation: false
        capabilities: {drop: ["ALL"], add: ["CHOWN"]}
      volumeMounts: [{name: data, mountPath: /var/lib/postgresql/data}]
  containers:
    - name: restore
      image: 192.168.0.32:30500/netscan-postgres:16.6-3
      command: ["sleep", "infinity"]
      env:
        - name: PGBACKREST_REPO1_CIPHER_PASS
          valueFrom: {secretKeyRef: {name: netscan-backup, key: cipher-pass}}
      securityContext:
        allowPrivilegeEscalation: false
        capabilities: {drop: ["ALL"]}
      resources:
        requests: {cpu: 250m, memory: 256Mi}
        limits: {cpu: "2", memory: 1Gi}
      volumeMounts:
        - {name: data, mountPath: /var/lib/postgresql/data}
        - {name: repo, mountPath: /backup-repo}
        - {name: conf, mountPath: /etc/pgbackrest, readOnly: true}
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: data-netscan-postgres-0}
    - name: repo
      nfs: {server: 192.168.0.7, path: /data/kubernetes/backups/netscan-postgres}
    - name: conf
      configMap: {name: pgbackrest-conf}
EOF
k apply --dry-run=client -f /tmp/netscan-restore-pod.yaml
k apply -f /tmp/netscan-restore-pod.yaml
k -n netscan wait --for=condition=Ready pod/netscan-restore --timeout=180s
k -n netscan exec netscan-restore -- pgbackrest --stanza=netscan info
```

Remove it when done (after scaling the StatefulSet back up):

```bash
k -n netscan delete pod netscan-restore
```

---

## 2. Full restore (latest backup + all archived WAL)

Use when the data on the PVC is corrupt or lost but the node is fine.

```bash
# 1. Stop writers (section 0), then stop Postgres. The PVC stays.
k -n netscan scale statefulset/netscan-postgres --replicas=0
k -n netscan wait --for=delete pod/netscan-postgres-0 --timeout=180s

# 2. Restore pod (section 1, NODE=prime), then restore in place.
#    --delta reuses matching files, so it is fast on a damaged-but-present PGDATA.
k -n netscan exec netscan-restore -- pgbackrest --stanza=netscan --delta restore

# 3. Release the PVC and start Postgres. It replays WAL from the repo
#    (restore_command was written by pgBackRest) and then promotes.
k -n netscan delete pod netscan-restore
k -n netscan scale statefulset/netscan-postgres --replicas=1
k -n netscan rollout status statefulset/netscan-postgres --timeout=15m
k -n netscan logs netscan-postgres-0 -c postgres --tail=50

# 4. Check, then bring writers back.
k -n netscan exec netscan-postgres-0 -c postgres -- \
  psql -U postgres -d netscan -Atc "select max(finished_at) from scan_runs; select count(*) from devices;"
k -n netscan exec netscan-postgres-0 -c backup-agent -- pgbackrest --stanza=netscan check
```

If the PGDATA directory is missing entirely (or you wiped it), pgBackRest
still needs pg1-path to EXIST. Create it empty, then restore without
`--delta`:

```bash
k -n netscan exec netscan-restore -- mkdir -p -m 0700 /var/lib/postgresql/data/pgdata
k -n netscan exec netscan-restore -- pgbackrest --stanza=netscan restore
```

---

## 3. Point-in-time restore

Same as section 2, but stop replay at a time. Times are in the
`America/New_York` offset: `-05` in winter (EST), `-04` in summer (EDT).
`--target-action=promote` is needed, otherwise Postgres pauses at the target
and stays read-only.

```bash
k -n netscan scale statefulset/netscan-postgres --replicas=0
k -n netscan wait --for=delete pod/netscan-postgres-0 --timeout=180s
# restore pod, section 1
k -n netscan exec netscan-restore -- pgbackrest --stanza=netscan --delta \
  --type=time --target="YYYY-MM-DD HH:MM:SS-05" --target-action=promote restore
k -n netscan delete pod netscan-restore
k -n netscan scale statefulset/netscan-postgres --replicas=1
k -n netscan rollout status statefulset/netscan-postgres --timeout=15m
```

After a PITR, Postgres is on a new timeline. Take a fresh full backup so the
next restore does not have to cross timelines:

```bash
k -n netscan exec netscan-postgres-0 -c backup-agent -- /opt/netscan/pgbr-backup.sh full
```

To restore a specific backup set instead of a time:
`--set=<label from pgbackrest info> --type=immediate --target-action=promote`.

---

## 4. Restore from a logical dump (pg_dump -Fc)

Use when the pgBackRest repo is unusable (for example the cipher pass is
lost) or to roll back one database's contents without touching the cluster.
Postgres must be running. The `postgres` container has the repo mounted and
the owner password in its env.

```bash
# 1. Stop writers (section 0).
# 2. Pick a dump.
k -n netscan exec netscan-postgres-0 -c postgres -- ls -la /backup-repo/logical
DUMP=/backup-repo/logical/netscan-YYYYMMDDTHHMMSSZ.dump

# 3. Check it is a valid archive.
k -n netscan exec netscan-postgres-0 -c postgres -- pg_restore -l "$DUMP" | head

# 4. Restore over the existing database as the owner.
k -n netscan exec netscan-postgres-0 -c postgres -- sh -c \
  "PGPASSWORD=\"\$NETSCAN_OWNER_PASSWORD\" pg_restore -h 127.0.0.1 -U netscan_owner \
   -d netscan --clean --if-exists --no-owner --exit-on-error '$DUMP'"

# 5. Check, then bring writers back.
k -n netscan exec netscan-postgres-0 -c postgres -- \
  psql -U postgres -d netscan -Atc "select max(finished_at) from scan_runs; select count(*) from devices;"
```

If the whole cluster is gone: let the StatefulSet init a fresh, empty
database (roles come from `10-roles.sh`), then run step 4.

---

## 5. Rebuild on a new node (prime is dead)

The data PVC is a `local-path` volume pinned to `prime`; it cannot move.
Build an empty PVC on the new node and restore into it.

```bash
NEW=wheeljack   # or a replacement node

# 1. Move the label (Terraform owns it: edit kubernetes_labels.netscan_db in
#    terraform/cluster-local-path.tf to the new node name), then:
cd terraform
terraform validate
terraform plan -out=tfplan-netscan-db-node -target=kubernetes_labels.netscan_db
# review, then:
terraform apply tfplan-netscan-db-node
k get nodes -L netscan.home/db

# 2. Stop Postgres.
k -n netscan scale statefulset/netscan-postgres --replicas=0

# 3. Remove the old PVC (ASK VINCENT FIRST; the PV is Retain, so the data on
#    prime is not deleted and the PV must be cleaned up by hand later).
k -n netscan delete pvc data-netscan-postgres-0

# 4. Create the new, empty PVC with the StatefulSet's name; it binds on the
#    node where the restore pod runs (WaitForFirstConsumer).
cat > /tmp/netscan-pvc.yaml <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data-netscan-postgres-0
  namespace: netscan
  labels: {app: netscan-postgres, project: netscan, environment: home, managed-by: terraform}
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: local-path
  resources: {requests: {storage: 20Gi}}
EOF
k apply --dry-run=client -f /tmp/netscan-pvc.yaml
k apply -f /tmp/netscan-pvc.yaml

# 5. Restore pod on the new node (section 1 with NODE=$NEW). The new PVC is
#    empty: pgBackRest needs pg1-path to exist (empty, 0700), so create it,
#    then restore without --delta.
k -n netscan exec netscan-restore -- mkdir -p -m 0700 /var/lib/postgresql/data/pgdata
k -n netscan exec netscan-restore -- pgbackrest --stanza=netscan restore
#    (or a point-in-time restore as in section 3, without --delta)

# 6. Start Postgres. The entrypoint sees an existing PGDATA and skips initdb.
k -n netscan delete pod netscan-restore
k -n netscan scale statefulset/netscan-postgres --replicas=1
k -n netscan rollout status statefulset/netscan-postgres --timeout=15m
k -n netscan get pod netscan-postgres-0 -o wide

# 7. Check, take a fresh full backup, bring writers back.
k -n netscan exec netscan-postgres-0 -c backup-agent -- pgbackrest --stanza=netscan check
k -n netscan exec netscan-postgres-0 -c backup-agent -- /opt/netscan/pgbr-backup.sh full
```

If the whole cluster is being rebuilt, apply the netscan Terraform first
(namespace, secrets, ConfigMap) with the StatefulSet scaled to 0, or let it
create an empty database and then follow section 2 with `--delta`.

---

## 6. If NFS (192.168.0.7) is the problem

Postgres keeps serving. WAL queues in the `pgbackrest-spool` emptyDir up to
`archive-push-queue-max=4GiB`, after which pgBackRest drops the queued WAL
(the archive gets a gap; Postgres's disk never fills). After NFS is back:

```bash
k -n netscan exec netscan-postgres-0 -c backup-agent -- pgbackrest --stanza=netscan check
k -n netscan exec netscan-postgres-0 -c backup-agent -- /opt/netscan/pgbr-backup.sh full
```

A full backup closes any WAL gap for future restores.

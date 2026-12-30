# food-tracker

**Purpose**: Deploy, update, back up and restore the food-tracker app on the homelab cluster

**Scope**: `apps/food-tracker/`: access, deployment, updates, backup and restore. The app's code and image are
    built elsewhere.

**Overview**: A web app with its own sign-in and one Postgres database, at https://food.priv.mlops-club.org,
    reachable over Tailscale only. The database is on the disk of `cluster-node-3`; a daily encrypted backup
    goes to the NAS.

**Dependencies**: Harbor project `food-tracker`, `traefik-private`, StorageClasses `local-path-retain` and
    `nas-nfs-retain` (`apps/k2/storage-classes.yaml`), the owner's age key

**Exports**: Namespace `food-tracker`, https://food.priv.mlops-club.org

**Related**: `access.yaml`, `manifest.yaml`, `deploy.sh`, `backup.yaml`, `backup/`

---

## Architecture

```mermaid
flowchart LR
  browser[Browser on Tailscale] --> traefik[traefik-private] --> app[food-tracker :8000]
  app --> pg[(Postgres, disk of cluster-node-3)]
  job[Daily backup job] --> pg
  job -- encrypted with age --> nas[(NAS)]
```

- **Network:** only `traefik-private` reaches the app, and only the app and the backup reach Postgres. No pod
  reaches the internet.
- **amd64 only:** both images are built for `linux/amd64`, and the pods are pinned to amd64 nodes.
- **If `cluster-node-3` is off, the app is down.** Postgres files can't be on the NAS, because NFS file locking
  isn't safe for them.

## Access

`access.yaml` lets the `k3s-admin` agent deploy in this namespace only. A cluster admin applies it:

```bash
kubectl apply -f apps/food-tracker/access.yaml
```

Undo (the app and its data stay):

```bash
kubectl -n food-tracker delete rolebinding,role k3s-admin-deploy
```

## Before the First Deploy

1. Apply `access.yaml`.
2. Create the private Harbor project `food-tracker` with two robots limited to it: one that pushes, one that
   only pulls.
3. Put the pull robot in Secret `harbor-creds` (type `kubernetes.io/dockerconfigjson`) in namespace
   `food-tracker`.

## Deploy, Update, Go Back

```bash
./apps/food-tracker/deploy.sh <image tag>
```

The first run makes Secret `postgres` with random passwords; later runs keep them. The app changes the database
layout by itself when it starts, and can't change it back. So, for a version that changes the layout:

1. [Make a backup by hand](#backup) and wait for it to succeed. If backups don't work, don't deploy the version
   over real data.
2. Deploy the version.
3. To go back, deploy the previous tag **and** [restore](#restore) that backup.

For any other version, going back is deploying the previous tag.

Check:

```bash
kubectl -n food-tracker get pods
curl -sS -o /dev/null -w '%{http_code}\n' https://food.priv.mlops-club.org/healthz   # 200
```

## Food Catalog

Loads about 440,000 public USDA foods from the app image, in about 2 minutes. Needed once, after the first deploy;
running it again leaves the same foods. Use the deployed tag:

```bash
FOOD_TRACKER_APP_VERSION=<image tag> envsubst '${FOOD_TRACKER_APP_VERSION}' \
  < apps/food-tracker/catalog-job.yaml | kubectl create -f -
kubectl -n food-tracker wait --for=condition=complete job/catalog-load --timeout=30m
kubectl -n food-tracker logs job/catalog-load        # "... foods in the database"
```

## First Account

Sign-up is closed. To create an account, open it, create the account, and close it again:

```bash
kubectl -n food-tracker set env deployment/food-tracker SIGN_UP=open
kubectl -n food-tracker set env deployment/food-tracker SIGN_UP=closed
```

`deploy.sh` also closes it.

## Backup

Every day at 10:00 UTC, a job dumps the database, reads the dump back, encrypts it and writes it to
`/volume1/k8s-homelab/food-tracker-backup/archives` on the NAS. The newest 14 backups are kept, so at worst a day
of entries is lost.

> **A failed backup alerts nobody.** Check the date of the latest good backup yourself:

```bash
kubectl -n food-tracker get cronjob backup -o jsonpath='{.status.lastSuccessfulTime}{"\n"}'
```

A date more than a day old, or no date, means backups are failing. The reason is in the job's log:

```bash
kubectl -n food-tracker get jobs
kubectl -n food-tracker logs job/<name>
```

**Turn it on:** put the owner's public key (`age1...`) in `AGE_RECIPIENT` in `backup.yaml`; until then every
backup fails. Build `backup/Dockerfile`, push it with the tag named in `backup.yaml`, and apply:

```bash
kubectl apply -f apps/food-tracker/backup.yaml
```

**Make a backup by hand:**

```bash
kubectl -n food-tracker create job --from=cronjob/backup backup-manual-1
kubectl -n food-tracker wait --for=condition=complete job/backup-manual-1 --timeout=15m
kubectl -n food-tracker delete job backup-manual-1
```

## Restore

Needs cluster admin and the owner's private age key. The key never goes to the cluster or the NAS. Work on the
owner's own machine, with a backup copied from the NAS:

1. Decrypt it. This file is readable by anyone who gets it, so delete it at the end:

   ```bash
   age -d -i <private key file> <backup>.dump.age > food.dump
   ```

2. Stop the app and load the backup into a new database:

   ```bash
   kubectl -n food-tracker scale deployment/food-tracker --replicas=0
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres -c 'CREATE DATABASE food_restored OWNER food'
   kubectl -n food-tracker exec -i postgres-0 -- pg_restore -U postgres --exit-on-error --no-owner --role=food -d food_restored < food.dump
   ```

3. When that has succeeded, swap the databases. The old one stays as `food_old`:

   ```bash
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres \
     -c 'ALTER DATABASE food RENAME TO food_old' -c 'ALTER DATABASE food_restored RENAME TO food'
   ```

4. Start the app with the matching version: `./apps/food-tracker/deploy.sh <image tag>`.

### Test a Backup

On the machine that has the private key, with `age` and Docker or Podman. Copy a backup and its `.sha256` file from
the NAS into one folder, then:

```bash
./apps/food-tracker/backup/restore-test.sh <backup>.dump.age <private key file>
```

The script restores into a throwaway Postgres container without network, prints the rows per table, and removes the
container. It never touches the cluster and writes no decrypted file.

The first run downloads the Postgres image, so the machine needs internet once. The image exists for Intel and for
Apple silicon, and the script works with the bash 3.2 that comes with macOS.

## Photos

Food photos are files in `/volume1/k8s-homelab/food-tracker-photos/files` on the NAS, not in Postgres. The app adds
and deletes files and never changes one.

- **The NAS has the only copy, unencrypted.** The daily backup doesn't include photos, and anyone who can open the
  NAS share can see them. The owner accepts both.
- **The app's user (10001) owns `files`.** An init container makes it with mode 2755: other users only read.
- **If the NAS goes down while the app runs,** the rest of the app works; opening or saving a photo waits for
  the NAS, so the app sets its own time limit and answers with an error.
- **If the NAS is down when the app starts,** the app waits until the NAS is back.

## Remove

Deleting the namespace deletes the app. The database's volume on `cluster-node-3` and the backups on the NAS
stay, and so do the photos (reclaim policy `Retain`) until an admin deletes them.

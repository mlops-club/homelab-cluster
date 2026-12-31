# food-tracker

**Purpose**: Deploy, update, back up and restore the food-tracker app on the homelab cluster

**Scope**: `apps/food-tracker/`: access, deployment, updates, backup and restore. The app's code and image are
    built elsewhere.

**Overview**: A web app with its own sign-in and one Postgres database, at https://line-upon-line.mlops-club.org,
    public through the Cloudflare tunnel. The database is on the disk of `cluster-node-3`; a daily backup goes to
    the NAS.

**Dependencies**: Harbor project `food-tracker`, `traefik-public`, StorageClasses `local-path-retain` and
    `nas-nfs-retain` (`apps/k2/storage-classes.yaml`)

**Exports**: Namespace `food-tracker`, https://line-upon-line.mlops-club.org

**Related**: `access.yaml`, `manifest.yaml`, `deploy.sh`, `backup.yaml`, `restore-test-job.yaml`

---

## Architecture

```mermaid
flowchart LR
  browser[Browser] --> cloudflare[Cloudflare tunnel] --> traefik[traefik-public] --> app[food-tracker :8000]
  app --> pg[(Postgres, disk of cluster-node-3)]
  job[Daily backup job] --> pg
  job --> nas[(NAS)]
```

- **Network:** only `traefik-public` reaches the app, and only the app, the backup and the count of unused
  photos reach Postgres. No pod reaches the internet.
- **Short address:** https://lxl.mlops-club.org answers every request with a redirect to the main address and keeps
  the path and query. The app knows only the main address (`PUBLIC_URL`).
- **amd64 only:** the app image is built for `linux/amd64`, and its pods are pinned to amd64 nodes.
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
3. To go back, undo the layout change with the version's undo script, then deploy the previous tag. Use the script
   only if it keeps everything people entered. [Restoring](#restore) the backup loses every entry made since, so it
   needs the owner's decision.

For any other version, going back is deploying the previous tag.

**Going back to a version made for the private address:** take the public address off first, by applying the
Ingress and the NetworkPolicy of that version's `manifest.yaml`. Check that both
https://line-upon-line.mlops-club.org and https://lxl.mlops-club.org answer 404, and only then deploy the old tag.
Versions for the private address aren't meant for public visitors.

Check:

```bash
kubectl -n food-tracker get pods
curl -sS -o /dev/null -w '%{http_code}\n' https://line-upon-line.mlops-club.org/healthz   # 200
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' 'https://lxl.mlops-club.org/a?b=c'   # 302, main address, /a?b=c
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

## Accounts

Sign-up is open: anyone who can open the address can create an account. Passwords are stored as salted Argon2id
hashes. To close sign-up, set `SIGN_UP` to `closed` in `manifest.yaml` and deploy; existing accounts keep working.

A cluster admin can also create an account, whether sign-up is open or closed. The password is typed, not shown, and not
kept in the shell's history:

```bash
read -rsp 'Password: ' password
printf '%s' "${password}" | kubectl -n food-tracker exec -i deployment/food-tracker -- \
  python -m food_tracker.people add <email> --name '<name>'
unset password
```

An admin sees everyone's name and email on the page "People" in the app, and decides there who is approved. Approval
only matters while `CLOSED_GROUP` is `on`. The admin role is given and taken back by command only. Both commands show
the account and ask for its number, because anyone can sign up with an email that isn't theirs:

```bash
kubectl -n food-tracker exec -it deployment/food-tracker -- python -m food_tracker.people admin <email>
kubectl -n food-tracker exec -it deployment/food-tracker -- python -m food_tracker.people not-admin <email>
```

`ADMIN_PORTAL` set to `off` removes the page and its addresses, for admins too.

**Going back while the group is closed opens the app.** Versions before `20261231-0f7c7f9` ignore `CLOSED_GROUP`, so
everyone with an account can use the app there. The owner decides about that first.

## Backup

Every day at 10:00 UTC, a job dumps the database to `/volume1/k8s-homelab/food-tracker-backup/archives` on the NAS
and reads the dump back. The newest 14 backups are kept, so at worst a day of entries is lost.

**The backups aren't encrypted,** by the owner's decision: whoever can read that folder can read everything people
entered. Passwords are in them only as salted hashes.

> **A failed backup alerts nobody.** Check the date of the latest good backup yourself:

```bash
kubectl -n food-tracker get cronjob backup -o jsonpath='{.status.lastSuccessfulTime}{"\n"}'
```

A date more than a day old, or no date, means backups are failing. The reason is in the job's log:

```bash
kubectl -n food-tracker get jobs
kubectl -n food-tracker logs job/<name>
```

**Turn it on:** `kubectl apply -f apps/food-tracker/backup.yaml`

**Make a backup by hand:**

```bash
kubectl -n food-tracker create job --from=cronjob/backup backup-manual-1
kubectl -n food-tracker wait --for=condition=complete job/backup-manual-1 --timeout=15m
kubectl -n food-tracker logs job/backup-manual-1
kubectl -n food-tracker delete job backup-manual-1
```

### Test a Backup

Restores the newest backup into a throwaway Postgres inside the job's pod, and compares the row counts with the live
database. It never changes the live database, and its copy goes away with the pod:

```bash
kubectl create -f apps/food-tracker/restore-test-job.yaml
kubectl -n food-tracker wait --for=condition=complete job/restore-test --timeout=15m
kubectl -n food-tracker logs job/restore-test        # "OK: ... can be restored"
kubectl -n food-tracker delete job restore-test
```

## Restore

Needs cluster admin and a backup copied from the NAS, here `food.dump`:

1. Stop the app and load the backup into a new database:

   ```bash
   kubectl -n food-tracker scale deployment/food-tracker --replicas=0
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres -c 'CREATE DATABASE food_restored OWNER food'
   kubectl -n food-tracker exec -i postgres-0 -- pg_restore -U postgres --exit-on-error --no-owner --role=food -d food_restored < food.dump
   ```

2. When that has succeeded, swap the databases. The old one stays as `food_old`:

   ```bash
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres \
     -c 'ALTER DATABASE food RENAME TO food_old' -c 'ALTER DATABASE food_restored RENAME TO food'
   ```

3. Start the app with the matching version: `./apps/food-tracker/deploy.sh <image tag>`.

## When the Database Is Full

Above `DATABASE_LIMIT_GB` (`manifest.yaml`), the app saves nothing new for anyone. Reading and deleting still work.
The limit protects the disk of `cluster-node-3`, which also holds etcd. Nobody is alerted. To check:

```bash
kubectl -n food-tracker logs deployment/food-tracker | grep DATABASE_LIMIT_GB   # a warning from 80 %, an error at the limit
kubectl -n food-tracker logs job/<latest backup job> | grep 'database size'
```

The other steps need cluster admin. First find out what fills it:

```bash
# The accounts that store the most, by number only
kubectl -n food-tracker exec deployment/food-tracker -- python -m food_tracker.people storage
# The largest tables
kubectl -n food-tracker exec -i postgres-0 -- psql -U postgres food <<'SQL'
SELECT relname, pg_size_pretty(pg_total_relation_size(oid)) FROM pg_class
  WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace
  ORDER BY pg_total_relation_size(oid) DESC LIMIT 5;
SQL
# Free disk
kubectl -n food-tracker exec postgres-0 -- df -h /var/lib/postgresql/data
```

**Real people's accounts: raise the limit.** Set `DATABASE_LIMIT_GB` higher and [deploy](#deploy-update-go-back) the same tag.
Leave at least 50 GB of the disk free.

**An account made to fill it: remove the account.** This deletes the person's diary and photos, so it needs the
owner's decision. Foods they shared stay, without their name. Deleting alone doesn't lower the size; `VACUUM FULL` does:

1. [Make a backup by hand](#backup) and wait for it to succeed.
2. Close sign-up (`SIGN_UP`, [Accounts](#accounts)), so that the same person doesn't come back at once.
3. Look up the email of the account number, and remove the account. The command shows the account and asks for its
   number:

   ```bash
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres food -c 'SELECT user_id, email FROM users WHERE user_id = <number>'
   kubectl -n food-tracker exec -it deployment/food-tracker -- python -m food_tracker.people remove <email>
   ```

4. Give the space back. Each table is locked while it is rewritten, so the app waits, and the disk needs room for a
   second copy of the largest table:

   ```bash
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres food -c 'VACUUM FULL'
   kubectl -n food-tracker exec postgres-0 -- psql -U postgres food -c "SELECT pg_size_pretty(pg_database_size('food'))"
   ```

## Photos

Food photos are files in `/volume1/k8s-homelab/food-tracker-photos/files` on the NAS, not in Postgres. The app adds
and deletes files and never changes one.

- **The NAS has the only copy, unencrypted.** The daily backup doesn't include photos, and anyone who can open the
  NAS share can see them. The owner accepts both.
- **The app's user (10001) owns `files`.** An init container makes it with mode 2755: other users only read.
- **If the NAS goes down while the app runs,** the rest of the app works; opening or saving a photo waits for
  the NAS, so the app sets its own time limit and answers with an error.
- **If the NAS is down when the app starts,** the app waits until the NAS is back.

**Unused photo files.** If the server stops just while someone removes their account, photo files can stay on the NAS
without a line in the log. The CronJob `unused-photos` counts them every Monday at 12:00 UTC and changes nothing. Read
the last line of its newest log, `F files in the database, M of them missing. N unused files.`:

```bash
kubectl -n food-tracker get jobs --sort-by=.metadata.creationTimestamp
kubectl -n food-tracker logs job/<newest unused-photos job> --tail=1
```

Also count a day after a crash, or a day after the app logs `photo files of a removed account are left`. Files less
than a day old are skipped, so counting sooner misses them:

```bash
kubectl -n food-tracker create job --from=cronjob/unused-photos unused-photos-by-hand
kubectl -n food-tracker logs job/unused-photos-by-hand --tail=1 --follow
kubectl -n food-tracker delete job unused-photos-by-hand
```

- **F is 0 while people have photos:** the job read the wrong database. N means nothing then.
- **M isn't 0:** photos are missing, and the job still ends without an error. Check first that the NAS is mounted and
  the folder isn't empty, then ask whoever maintains the app. Delete nothing.
- **The job failed:** it couldn't read the database or the photo folder, and there is no count.

If only N isn't 0, someone who has looked at the number deletes the files, and types N when asked:

```bash
kubectl -n food-tracker exec -it deployment/food-tracker -- python -m food_tracker.photo_files delete
```

`delete` refuses while a photo's file is missing, or when the database has no photos at all. Then something else is
wrong: don't delete files by hand, ask whoever maintains the app first.

## Remove

Deleting the namespace deletes the app. The database's volume on `cluster-node-3` and the backups on the NAS
stay, and so do the photos (reclaim policy `Retain`) until an admin deletes them.

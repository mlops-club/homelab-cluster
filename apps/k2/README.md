# k2

**Purpose**: Build the K2 images and deploy, back up and restore K2 on the homelab cluster

**Scope**: `apps/k2/`: the k2-agents and k2-backup images, the Kubernetes objects in namespace `k2`,
    and two cluster-wide StorageClasses

**Overview**: K2 runs as one `k2-daemon` replica (StatefulSet `k2`) with the Claude Code CLI and uv
    on its PATH, served at https://k2.priv.mlops-club.org through `traefik-private`. The image
    `cr.priv.mlops-club.org/k2/k2-agents` is `buildpack-deps:noble-scm` (Ubuntu 24.04) plus
    checksum-pinned prebuilt binaries, `linux/amd64` only (see Architecture). K2 is published as K5 by
    [AlakazamLabs](https://github.com/AlakazamLabs/K5); the binary, the namespace, the Service and the
    URL keep the name K2. A daily CronJob writes an encrypted backup to the NAS.

**Dependencies**: Harbor (`cr.priv.mlops-club.org`, project `k2`), `traefik-private`, the
    `local-path` provisioner on cluster-node-2, csi-driver-nfs and the NAS, Secret `harbor-creds` in
    namespace `k2`

**Exports**: `k2` namespace, `cr.priv.mlops-club.org/k2/k2-agents:<k2>-cc<claude>-uv<uv>`,
    `cr.priv.mlops-club.org/k2/k2-backup:<revision>-age<age>`, StorageClasses `local-path-retain` and
    `nas-nfs-retain`

**Related**: `Dockerfile`, `build.sh`, `assemble.py`, `push.sh`, `deploy.sh`, `k5-call.sh`, `manifest.yaml`, `storage-classes.yaml`,
    `backup.yaml`, `backup-reader.yaml`, `backup/`, `.ai/ai-rules.md` (Container Image Rules)

---

## Image contents

| Path | Source | Verified by |
|------|--------|-------------|
| `/usr/bin/k2-daemon` | GitHub release asset `k2-daemon-linux-x86_64` of [AlakazamLabs/K5](https://github.com/AlakazamLabs/K5) | sha256 in `build.sh` |
| `/usr/local/bin/claude` | npm package `@anthropic-ai/claude-code-linux-x64` (native binary) | npm sha512 integrity in `build.sh` |
| `/usr/local/bin/uv`, `uvx` | `ghcr.io/astral-sh/uv:<version>` (static musl build) | image index digest in `build.sh` |
| `/usr/bin/tini` | GitHub release asset `tini-static-amd64` of [krallin/tini](https://github.com/krallin/tini) | sha256 in `build.sh` |
| everything else | `buildpack-deps:noble-scm`, Docker's official image | image index digest in `Dockerfile` |

The base is larger than plain Ubuntu (about 89 MB compressed, 159 packages). Besides the ca-certificates, curl,
git and libssl3 that K2 needs, it brings python3, perl, ssh, gpg, wget, Mercurial and Subversion, so the
sessions in K2 can use those too. It saves installing packages, which would need a container to build in.

Runtime: user `10000:0`, home and volume `/var/lib/k2`, port 7420, `tini` as PID 1 running
`/usr/bin/k2-daemon`. `DISABLE_AUTOUPDATER=1` keeps Claude Code at the version in the tag. The
labels `dev.k2.version`, `dev.k2.claude-code.version` and `dev.k2.uv.version` record the versions.

The k2-backup image (`backup/Dockerfile`) is the Python slim image pinned by digest, plus the
[age](https://github.com/FiloSottile/age) binary (sha256 in `build.sh`) and `backup/k2_backup.py`.

## Build and push

Neither step needs Docker, Podman or root; they need `skopeo` and `python3`. Versions and checksums are at
the top of `build.sh`. The k2-agents tag is `${K2_VERSION#v}-cc${CLAUDE_CODE_VERSION}-uv${UV_VERSION}`, for
example `0.47.6-cc2.1.308-uv0.13.6`.

```bash
./apps/k2/build.sh ~/k2-images     # a new folder, about 1.5 GB; prints both digests, pushes nothing
./apps/k2/push.sh ~/k2-images      # asks for the Harbor login
```

`assemble.py` downloads and checks every file, then applies each Dockerfile to its base image as one new
layer. The same pins give the same digests. A Dockerfile with a `RUN` step stops the build.

**Harbor login for the push.** Use a robot account limited to project `k2`, with push and pull and an end
date. `push.sh` asks for it, or takes `HARBOR_USER` and `HARBOR_PASSWORD` from the environment, for
example from K5's vault:

```bash
k5 vault run --secret HARBOR_USER --secret HARBOR_PASSWORD -- ./apps/k2/push.sh ~/k2-images
```

The login is never an argument or printed; it sits in a private temporary file until the script ends. After
each push the script reads the manifest back from Harbor and compares its sha256 with the local digest. It
never replaces a tag that has other content.

### Architecture

The images are `linux/amd64` only, an exception to the Container Image Rules in `.ai/ai-rules.md`
(eric's decision, 2026-12-28). Every
pod that runs them is pinned to cluster-node-2 (amd64), where the data is, and has
`nodeSelector: {kubernetes.io/arch: amd64}`. To run them on cluster-node-5, build arm64 too first.

### Bump a version

Update it and its checksum in `build.sh`:

```bash
gh release view <k2-tag> -R AlakazamLabs/K5 --json assets \
  --jq '.assets[] | select(.name == "k2-daemon-linux-x86_64") | .digest'
npm view @anthropic-ai/claude-code-linux-x64@<version> dist.integrity
skopeo inspect --raw docker://ghcr.io/astral-sh/uv:<version> | sha256sum   # index digest
```

The base images are pinned by digest in the Dockerfiles. Ubuntu's security fixes arrive only when the
`buildpack-deps:noble-scm` digest there is raised.

A missing or wrong checksum fails the build. Set the new tag in `manifest.yaml`. After a change in
`backup/`, raise `BACKUP_REVISION` and set the new tag in `backup.yaml` and `backup-reader.yaml`.

The daemon migrates its database on start, so an older version may not start on a volume that a
newer one has used. Take a backup before an upgrade.

## Before the first deploy

A cluster admin does these once.

1. **StorageClasses.** They are cluster-wide objects; every namespace can use them.

   ```bash
   kubectl apply -f apps/k2/storage-classes.yaml
   ```

2. **Namespace and pull secret.** `harbor-creds` holds a Harbor login that can pull from project `k2`.
   The command asks for the login and sends it to kubectl on stdin, so it isn't in the shell history
   or the process list.

   ```bash
   kubectl create namespace k2 --dry-run=client -o yaml | kubectl apply -f -
   python3 -c '
   import base64, getpass, json
   user = getpass.getpass("Harbor user (not shown): "); password = getpass.getpass("Harbor password: ")
   auth = base64.b64encode(f"{user}:{password}".encode()).decode()
   config = {"auths": {"cr.priv.mlops-club.org": {"username": user, "password": password, "auth": auth}}}
   print(json.dumps({"apiVersion": "v1", "kind": "Secret", "type": "kubernetes.io/dockerconfigjson",
       "metadata": {"name": "harbor-creds", "namespace": "k2"},
       "stringData": {".dockerconfigjson": json.dumps(config)}}))' | kubectl create -f -
   ```

## Deploy

```bash
./apps/k2/deploy.sh
```

It stops with a message if `local-path-retain` or `harbor-creds` is missing, applies `manifest.yaml`
and waits for the rollout. It is safe to run again, deletes nothing and prints no secret. `backup.yaml`
is applied separately (see Backup).

`k5-call.sh` calls the daemon's owner API inside the container without putting a token on a command line.
The image doesn't have the `k5` CLI, so owner settings go through it:

```bash
./apps/k2/k5-call.sh GET '/cli/settings?project=/var/lib/k2/work/golden-rules'
```

The StatefulSet is pinned to cluster-node-2 because its `local-path` volume lives on that node's
disk. The images are amd64 only, which that node is.

### Sessions without a permission dialog

K2 is hands-off: sessions start with nobody there to click. Claude Code shows a one-time dialog before it
runs with `--dangerously-skip-permissions`; the ConfigMap `k2-claude-managed-settings`, mounted as
`/etc/claude-code/managed-settings.json`, answers it for every session, also on an empty volume. It
doesn't turn that mode on: K2 chooses it per session. What such a session can reach is limited by the
[network block](#network-block), not by questions.

K2 keeps its own consent per workspace. It isn't in git (see the next section).

After a change to that ConfigMap, restart the pod: `kubectl -n k2 delete pod k2-0`. This ends the sessions
that are running.

## What is not in git

A new, empty volume needs all of these set up again by hand:

| What | Where it lives |
|------|----------------|
| Harbor pull login | Secret `harbor-creds`, namespace `k2` |
| K2 owner login, and the daemon's owner token | the volume, `.k2/` |
| Claude Code sign-in | the volume, `.claude/` |
| Workspace `golden-rules`, its session cap, guest policy and K2's own bypass consent | the volume, `.k2/` and `work/golden-rules/` |
| Golden Dataset Studio's API key | the volume (K2's side) and a Secret in namespace `golden-rules-studio` |
| Azure tokens for the Studio's runs | the volume, `work/golden-datasets.env` |
| The private age key that opens the backups | the owner's machine and a second copy; never the cluster, git or the NAS |

## Data on one node

The live data is on **cluster-node-2's disk only**. If that disk or node is lost or reinstalled, the
data since the last backup is lost; before the first successful backup, that is all of it.

With `local-path-retain`, deleting the claim `data-k2-0`, the StatefulSet or the namespace does not
delete the data: the volume becomes `Released` and its folder stays under
`/var/lib/rancher/k3s/storage` on cluster-node-2. A new claim gets a new, empty volume. These do
delete the data: removing that folder on the node, or setting the volume's reclaim policy to `Delete`
while no claim holds it.

### Reattach a released volume

This reserves the old volume for the claim `data-k2-0`, so the StatefulSet picks it up.

```bash
kubectl get pv | grep k2/data-k2-0                      # find the Released volume; check its age
kubectl -n k2 scale statefulset k2 --replicas=0         # if it exists
kubectl -n k2 get pvc data-k2-0                         # must be "not found" before going on
PV=<volume name>
kubectl patch pv "$PV" --type=json -p '[{"op":"remove","path":"/spec/claimRef/uid"},{"op":"remove","path":"/spec/claimRef/resourceVersion"}]'
./apps/k2/deploy.sh
kubectl -n k2 get pvc data-k2-0                         # VOLUME must be the same name
```

If a new `data-k2-0` claim already exists, it holds a different volume. Deleting that claim keeps its
volume too (check that its reclaim policy is `Retain` first).

## Network block

`network-block.yaml` limits what the K2 pod can reach to DNS and HTTPS on the internet. Claude sessions in
K2 run without a sandbox; the block keeps them away from other pods, Services, the Kubernetes API, the
home network and Tailscale addresses. It also stops git over SSH and plain HTTP. It doesn't stop data
from being sent to an internet address over HTTPS.

`deploy.sh` doesn't apply it, because the test needs a run without the block first. Do this before adding
a sign-in, token or key:

```bash
./apps/k2/network-test.sh before
kubectl apply -f apps/k2/network-block.yaml
./apps/k2/network-test.sh after
```

To take it away: `kubectl -n k2 delete networkpolicy k2-egress`.

## Backup

`backup.yaml` runs the CronJob `k2-backup` every day at 09:30 UTC on cluster-node-2 and keeps the
newest **14** archives on the NAS, in `k2-k2-backup/archives/` on the share `/volume1/k8s-homelab`.

- **Consistent:** each SQLite database is copied through SQLite's backup API while the daemon runs, and
  `PRAGMA integrity_check` runs on every copy. Other files are read as they are at that moment.
- **Fails visibly:** any error makes the job `Failed`. An archive gets its final name only when it is
  complete, and old archives are removed only after that. The daemon must be running: SQLite can't
  always open its databases read-only otherwise.
- **Isolated:** the job reads the K2 volume read-only, has no network access and no Kubernetes token.
  The K2 pod doesn't mount the backup claim.

| Backed up | Left out |
|-----------|----------|
| Everything else on the volume: `.k2/` (databases, vault and its key, owner token, chats, logs), `.claude/` (sign-in, transcripts), `work/` (workspaces, run folders, `golden-datasets.env`) | Content that can be downloaded again: `.cache/`, `.npm/`, `.local/share/uv/` (uv's tools and Pythons), every `.venv/` and `node_modules/`; also sockets and pipes |

**Who can read it.** The archives hold sign-ins, tokens and keys. Anyone who can mount the NFS share,
or administers the NAS, can copy or delete the files, but only the private age key opens them. File
modes (`0600`) are no protection against someone who mounts the share as root. Limiting the NFS export
to the cluster's nodes, and NAS snapshots of the folder, protect against deletion.

### Set up

The owner makes the key pair on their own machine:

```bash
(umask 077; age-keygen -o ~/k2-backup-age-key.txt)      # prints the public key, age1...
```

Keep a second copy of that file, for example in a password manager. **If the private key is lost, no
backup can be read.** It never goes in the cluster, git or the NAS. Put the public key in `backup.yaml`
(`AGE_RECIPIENT`; it is not a secret), commit it, then:

```bash
kubectl apply -f apps/k2/backup.yaml
kubectl -n k2 create job --from=cronjob/k2-backup k2-backup-manual-1
kubectl -n k2 wait --for=condition=complete job/k2-backup-manual-1 --timeout=30m
kubectl -n k2 logs job/k2-backup-manual-1               # ends with "OK: ... archives kept"
```

### Did the last backup work?

```bash
kubectl -n k2 get cronjob k2-backup -o jsonpath='{.status.lastScheduleTime}{"  last success: "}{.status.lastSuccessfulTime}{"\n"}'
kubectl -n k2 get jobs -l app.kubernetes.io/name=k2-backup
```

The last success should be less than a day old. Jobs started by hand don't update that field; look at
the job itself. Nothing sends an alert when a backup fails.

### Restore test

Runs on the owner's machine and never touches the live volume. Do it once before relying on K2, and
again after changing the backup.

```bash
umask 077
kubectl apply -f apps/k2/backup-reader.yaml
kubectl -n k2 wait --for=condition=Ready pod/k2-backup-reader --timeout=5m
kubectl -n k2 exec k2-backup-reader -- ls -l /backup/archives
A=<newest archive name>
kubectl -n k2 exec k2-backup-reader -- cat "/backup/archives/$A" > "$A"
kubectl -n k2 exec k2-backup-reader -- cat "/backup/archives/$A.sha256" | shasum -a 256 -c -
age -d -i ~/k2-backup-age-key.txt "$A" | python3 apps/k2/backup/k2_backup.py check
kubectl -n k2 delete pod k2-backup-reader
rm "$A"
```

`check` extracts to a private temporary folder, runs `integrity_check` on every database, lists the main
files by name and size, and deletes the folder. The last line but one must start with `OK:`. The test
shows the archive is readable and the databases are sound, not that K2 starts from it.

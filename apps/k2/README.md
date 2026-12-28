# k2

**Purpose**: Build the K2 image and deploy K2 on the homelab cluster

**Scope**: `apps/k2/`: the k2-agents image, the Kubernetes objects in namespace `k2`, and a cluster-wide
    StorageClass

**Overview**: K2 runs as one `k2-daemon` replica (StatefulSet `k2`) with the Claude Code CLI and uv
    on its PATH, served at https://k2.priv.mlops-club.org through `traefik-private`. The image
    `cr.priv.mlops-club.org/k2/k2-agents` is ubuntu:24.04 plus three prebuilt binaries, each chosen
    by `TARGETARCH` and checksum-pinned, so one buildx build produces a `linux/amd64` + `linux/arm64`
    index as the cluster's Container Image Rules require. K2 is published as K5 by
    [AlakazamLabs](https://github.com/AlakazamLabs/K5); the binary, the namespace, the Service and the
    URL keep the name K2.

**Dependencies**: Harbor (`cr.priv.mlops-club.org`, project `k2`), `traefik-private`, the
    `local-path` provisioner on cluster-node-2, Secret `harbor-creds` in namespace `k2`

**Exports**: `k2` namespace, `cr.priv.mlops-club.org/k2/k2-agents:<k2>-cc<claude>-uv<uv>`, StorageClass
    `local-path-retain`

**Related**: `Dockerfile`, `build.sh`, `deploy.sh`, `k5-call.sh`, `manifest.yaml`, `storage-classes.yaml`,
    `.ai/ai-rules.md` (Container Image Rules)

---

## Image contents

| Path | Source | Verified by |
|------|--------|-------------|
| `/usr/bin/k2-daemon` | GitHub release asset `k2-daemon-linux-{x86_64,aarch64}` of [AlakazamLabs/K5](https://github.com/AlakazamLabs/K5) | sha256 in `build.sh` |
| `/usr/local/bin/claude` | npm package `@anthropic-ai/claude-code-linux-{x64,arm64}` (native binary) | npm sha512 integrity in `build.sh` |
| `/usr/local/bin/uv`, `uvx` | `ghcr.io/astral-sh/uv:<version>` (static musl build) | image index digest in `build.sh` |

Runtime: user `10000:0`, home and volume `/var/lib/k2`, port 7420, `tini` as PID 1 running
`/usr/bin/k2-daemon`. `DISABLE_AUTOUPDATER=1` keeps Claude Code at the version in the tag. The
labels `dev.k2.version`, `dev.k2.claude-code.version` and `dev.k2.uv.version` record the versions.

## Build and push

Versions and checksums live at the top of `build.sh`. The tag is
`${K2_VERSION#v}-cc${CLAUDE_CODE_VERSION}-uv${UV_VERSION}`, for example `0.47.6-cc2.1.308-uv0.13.6`.

```bash
docker login cr.priv.mlops-club.org
BUILDX_BUILDER=multi ./apps/k2/build.sh   # any builder that targets linux/amd64 and linux/arm64
```

To bump a version, update it and its checksums in `build.sh`:

```bash
gh release view <k2-tag> -R AlakazamLabs/K5 --json assets \
  --jq '.assets[] | select(.name | test("^k2-daemon-linux-(x86_64|aarch64)$")) | "\(.name) \(.digest)"'
npm view @anthropic-ai/claude-code-linux-x64@<version> dist.integrity
npm view @anthropic-ai/claude-code-linux-arm64@<version> dist.integrity
docker buildx imagetools inspect ghcr.io/astral-sh/uv:<version>   # index Digest
```

A missing or wrong checksum fails the build. Set the new tag in `manifest.yaml`.

The daemon migrates its database on start, so an older version may not start on a volume that a
newer one has used.

## Before the first deploy

A cluster admin does these once.

1. **StorageClass.** It is a cluster-wide object; every namespace can use it.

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
and waits for the rollout. It is safe to run again, deletes nothing and prints no secret.

`k5-call.sh` calls the daemon's owner API inside the container without putting a token on a command line.
The image has no python3, which the `k5` CLI needs, so owner settings go through it:

```bash
./apps/k2/k5-call.sh GET '/cli/settings?project=/var/lib/k2/work/golden-rules'
```

The StatefulSet is pinned to cluster-node-2 because its `local-path` volume lives on that node's
disk; the pin is about data locality, not CPU architecture.

## What is not in git

A new, empty volume needs all of these set up again by hand:

| What | Where it lives |
|------|----------------|
| Harbor pull login | Secret `harbor-creds`, namespace `k2` |
| K2 owner login, and the daemon's owner token | the volume, `.k2/` |
| Claude Code sign-in | the volume, `.claude/` |
| Workspace `golden-rules`, its session cap and guest policy | the volume, `.k2/` and `work/golden-rules/` |
| Golden Dataset Studio's API key | the volume (K2's side) and a Secret in namespace `golden-rules-studio` |
| Azure tokens for the Studio's runs | the volume, `work/golden-datasets.env` |

## Data on one node

The live data is on **cluster-node-2's disk only**. If that disk or node is lost or reinstalled, all of
it is lost: there is no backup.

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

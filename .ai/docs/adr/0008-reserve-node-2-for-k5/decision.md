# ADR 0008: Reserve cluster-node-2 for K5

**Purpose**: Record how `cluster-node-2` is kept free for K5, and where its workloads run instead

**Scope**: The taint and the memory cap on `cluster-node-2`, the workloads that may stay there, and the memory
reservation of the Golden Rules Studio

**Overview**: K5, its agents and their builds run on `cluster-node-2` outside Kubernetes, so the scheduler
    doesn't see their CPU and memory use. A taint keeps new pods off the node unless they tolerate it, and a
    kubelet setting caps what all pods there may use together. Observability, networking and the `k2`
    deployment stay. The Golden Rules Studio gets its 6 GiB reserved on another node.

**Dependencies**: `nodes/cluster-node-2/`, `apps/golden-rules-studio/`, `radar/values.yaml`, `otel-operator/collector.yaml`, `apps/k2/`

**Exports**: The taint `dedicated=k5:NoSchedule` and the toleration for it

**Related**: `.ai/docs/NODE_REGISTRY.md`, `.ai/docs/CLUSTER_HA_AUDIT.md`

---

**Status**: Proposed

## Context

- `cluster-node-2` has 4 cores and 11.4 GiB. The scheduler treats all of it as free for pods: no memory is
  reserved for anything outside Kubernetes.
- The Golden Rules Studio uses about 3.2 GiB and up to a full core, but requested 512 MiB, so the scheduler
  placed it on that node. It has also been killed at its 6 GiB limit.
- With `cluster-node-4` offline, `cluster-node-1` and `cluster-node-3` are the only other amd64 nodes.

## Decision

1. **Taint `dedicated=k5:NoSchedule`** on `cluster-node-2`, the form the Kubernetes documentation uses for
   dedicated nodes. It keeps new pods away and leaves running pods alone, so each one moves at a chosen moment.
2. **What stays:**

   | Workload | How |
   |---|---|
   | `k2` (the K5 deployment) and its backup jobs | Toleration; their volume is on this node |
   | Radar | Toleration; its volume is on this node |
   | kube-vip, NFS driver | Their DaemonSets tolerate every taint |
   | MetalLB speaker, GPU feature discovery | No toleration. The running pods stay; once removed, they aren't replaced there. Nodes 1 and 3 announce the service addresses, and this node has no GPU |

3. **What moves:** the Golden Rules Studio, Immich machine learning and Pebble. Immich's model cache becomes an
   `emptyDir`, because a `local-path` volume ties the pod to one node. The Immich server and machine learning are
   pinned to one release, so that neither pulls a newer one alone.
4. **At most 5.4 GiB for all pods together**, through the kubelet setting `system-reserved=memory=6Gi`. The scheduler
   plans with that number and the kernel enforces it.
5. **The studio requests its full 6 GiB limit** and prefers `cluster-node-3`, with `cluster-node-1` as the second choice.

## Alternatives considered

| Option | Why not |
|---|---|
| `NoExecute` | Stops every pod without a toleration at once |
| `PreferNoSchedule` | Only a preference: pods still land there when the other nodes look full |
| `node-role.kubernetes.io/control-plane:NoSchedule` | Fits nodes 1 and 3 just as well, and CoreDNS, metrics-server and the GPU operator tolerate it |
| Only a rule on the studio | The next workload lands there again |
| The OpenTelemetry gateway collector on this node | Observability is welcome here, but the collector uses about 1.8 GiB, over half of what the studio frees. It stays on the other nodes, with a 3 GiB limit |
| Only the memory cap | Leaves CPU use and placement open |
| The settings in Ansible | k3s applies `--node-taint` only when a node first registers, and the playbook restarts k3s on every node |

## Consequences

- With `cluster-node-4` offline, nodes 1 and 3 carry everything else. If one of them fails, not all of its pods may fit
  on the other.
- `cluster-node-5` (arm64) attracts more pods, so an amd64-only image needs its `nodeSelector`.
- A pod that must run on `cluster-node-2` needs the toleration in its manifest, and in the list in `reserve.sh`.
- The studio can't get much more than 6 GiB on nodes 1 or 3 beside their other services.
- After a rebuild of `cluster-node-2`, run steps 4 and 6 again.

## Operations

In this order, so that nothing that stays is left without its toleration:

| Step | Command | Interruption |
|---|---|---|
| 1. Studio | `./apps/golden-rules-studio/placement.sh apply` | Studio, about a minute plus the image download |
| 2. Tolerations | `source .env && helmfile -f helmfile.yaml.gotmpl -l name=radar apply` | Radar, under a minute |
| | `kubectl apply -f otel-operator/collector.yaml` (memory limit only) | Metrics may have a short gap |
| | `./apps/k2/deploy.sh` | `k2`, about a minute, which stops the studio's runs: not during an "Improve rules" run |
| 3. Check | `./nodes/cluster-node-2/reserve.sh status` prints no `MISSING` line | None |
| 4. Taint | `./nodes/cluster-node-2/reserve.sh apply` | None |
| 5. Move | `kubectl -n immich set image deployment/immich-server server=ghcr.io/immich-app/immich-server:v2.7.5@sha256:c15bff75068effb03f4355997d03dc7e0fc58720c2b54ad6f7f10d1bc57efaa5` | Immich, about a minute |
| | `kubectl apply -f apps/immich/manifest.yaml -l app=immich-machine-learning` | Photo search and face detection, a few minutes |
| | `kubectl -n pebble patch deployment pebble -p '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/arch":"amd64"}}}}}'` | Pebble, under a minute |
| 6. Memory cap | On `cluster-node-2`: `sudo ./nodes/cluster-node-2/memory.sh apply`; takes an etcd snapshot first | The node's Kubernetes API, about a minute; pods keep running |

**Undo:** `reserve.sh revert`, `sudo memory.sh revert` and `placement.sh revert`. The tolerations do nothing without the
taint. The claim `ml-cache` in namespace `immich` is unused after step 5; it holds only downloaded models.

## Verification

- `reserve.sh status`: the taint is set, and no pod is listed after step 5.
- `kubectl get node cluster-node-2 -o jsonpath='{.status.allocatable.memory}'` is about 5.4 GiB after step 6.
- `kubectl top nodes`: nodes 1 and 3 keep free memory while the studio works.

# ADR 0008: Reserve cluster-node-2 for K5

**Purpose**: Record how `cluster-node-2` is kept free for K5, and where its workloads run instead

**Scope**: The taint on `cluster-node-2`, the workloads that may stay there, and the memory
reservation of the Golden Rules Studio

**Overview**: K5, its agents and their builds run on `cluster-node-2` outside Kubernetes, so the scheduler
    doesn't see their CPU and memory use. A taint keeps new pods off the node unless they tolerate it, and the
    memory limits of the pods that stay set a maximum for Kubernetes. Observability, networking and the `k2`
    deployment stay. The Golden Rules Studio gets its 6 GiB reserved on another node.

**Dependencies**: `nodes/cluster-node-2/`, `k3s-ansible/inventory/cluster/`, `apps/golden-rules-studio/`, `radar/values.yaml`, `otel-operator/collector.yaml`, `apps/k2/`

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
   | MetalLB speaker | Toleration, so that this node can also announce service addresses |
   | GPU feature discovery | No toleration, because the node has no GPU. Its running pod stays; once removed, it isn't replaced there |

3. **What moves:** the Golden Rules Studio, Immich machine learning and Pebble. Immich's model cache becomes an
   `emptyDir`, because a `local-path` volume ties the pod to one node. The Immich server and machine learning are
   pinned to one release, so that neither pulls a newer one alone.
4. **Memory maximum through limits.** Every workload that is allowed on the node has a memory limit: `k2` 4 GiB,
   Radar 1 GiB, the NFS driver and GPU feature discovery 1 GiB together. That leaves about 5 GiB for K5 and the
   system even when all of them are full. kube-vip and the MetalLB speaker have no limit and use little.
5. **The studio requests its full 6 GiB limit** and may run only on `cluster-node-1` or `cluster-node-3`. It prefers
   `cluster-node-3`.
6. **The repository sets the taint in both cases:** `k3s_node_taint` in the Ansible inventory when a cluster is built from
   scratch, `reserve.sh` on a running cluster. Neither the control plane nor k3s is touched on a running cluster.
   The inventory also gives the MetalLB speaker its toleration (`metal_lb_speaker_extra_tolerations`); a running
   cluster gets it from `metallb-speaker-patch.yaml`. The inventory gives the servers no control-plane taint (`k3s_master_taint: false`), because they run most workloads.

## Alternatives considered

| Option | Why not |
|---|---|
| `NoExecute` | Stops every pod without a toleration at once |
| `PreferNoSchedule` | Only a preference: pods still land there when the other nodes look full |
| `node-role.kubernetes.io/control-plane:NoSchedule` | Fits nodes 1 and 3 just as well, and CoreDNS, metrics-server and the GPU operator tolerate it |
| Only a rule on the studio | The next workload lands there again |
| A studio rule that only excludes `cluster-node-2` | The studio could land on `cluster-node-4`, which isn't always online |
| The OpenTelemetry gateway collector on this node | Observability is welcome here, but the collector uses about 1.8 GiB, over half of what the studio frees. It stays on the other nodes, with a 3 GiB limit |
| A memory cap for all pods in the kubelet (`system-reserved`) | Needs a k3s restart on a control-plane node, and the limits already set a maximum |
| Only the Ansible inventory | k3s applies `--node-taint` only when a node first registers, so a running node needs `kubectl taint` |

## Consequences

- With `cluster-node-4` offline, nodes 1 and 3 carry everything else. If one of them fails, not all of its pods may fit
  on the other.
- `cluster-node-5` (arm64) attracts more pods, so an amd64-only image needs its `nodeSelector`.
- A pod that must run on `cluster-node-2` needs the toleration in its manifest, and in the list in `reserve.sh`, and a memory limit.
  `reserve.sh` refuses the taint while a DaemonSet with a pod on the node lacks it.
- The studio can't get much more than 6 GiB on nodes 1 or 3 beside their other services. If neither has
  6 GiB unreserved, its pod stays `Pending`.
- Pebble and the studio are deployed from outside this repository. After a rebuild of the cluster their settings from
  steps 1 and 5 apply only if those deployments carry them.

## Operations

In this order, so that nothing that stays is left without its toleration:

| Step | Command | Interruption |
|---|---|---|
| 1. Studio | `./apps/golden-rules-studio/placement.sh apply` | Studio, about a minute plus the image download |
| 2. Tolerations | `source .env && helmfile -f helmfile.yaml.gotmpl -l name=radar apply` | Radar, under a minute |
| | `kubectl apply -f otel-operator/collector.yaml` (memory limit only) | Metrics may have a short gap |
| | `./apps/k2/deploy.sh` | `k2`, about a minute, which stops the studio's runs: not during an "Improve rules" run |
| | `kubectl -n metallb-system patch daemonset speaker --patch-file nodes/cluster-node-2/metallb-speaker-patch.yaml` | The speaker restarts on one node after the other; an address it announces moves to another node within seconds |
| 3. Check | `./nodes/cluster-node-2/reserve.sh status` prints no `MISSING` line | None |
| 4. Taint | `./nodes/cluster-node-2/reserve.sh apply` | None |
| 5. Move | `kubectl -n immich set image deployment/immich-server server=ghcr.io/immich-app/immich-server:v2.7.5@sha256:c15bff75068effb03f4355997d03dc7e0fc58720c2b54ad6f7f10d1bc57efaa5` | Immich, about a minute |
| | `kubectl apply -f apps/immich/manifest.yaml -l app=immich-machine-learning` | Photo search and face detection, a few minutes |
| | `kubectl -n pebble patch deployment pebble -p '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/arch":"amd64"}}}}}'` | Pebble, under a minute |

**Undo:** `reserve.sh revert` and `placement.sh revert`. The tolerations do nothing without the
taint. The claim `ml-cache` in namespace `immich` is unused after step 5; it holds only downloaded models.

## Verification

- `reserve.sh status`: the taint is set, and no pod is listed after step 5.
- `kubectl top nodes`: nodes 1 and 3 keep free memory while the studio works.

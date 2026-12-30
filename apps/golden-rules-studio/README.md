# Golden Rules Studio: placement

**Purpose**: Keep the Golden Rules Studio off `cluster-node-2`

**Scope**: Where the studio's pod runs. The studio itself is deployed from its own repository

**Overview**: `cluster-node-2` runs agents and builds outside Kubernetes, which the scheduler does not
    see. The studio can use a full CPU core and several GB of memory, so both slow each other down there.
    A node anti-affinity on the studio's Deployment leaves the other amd64 nodes as choices and prefers
    `cluster-node-3`.

**Dependencies**: `kubectl` with patch rights on the Deployment

**Related**: `.ai/docs/NODE_REGISTRY.md`

---

## Use

| Command | Effect |
|---|---|
| `./apps/golden-rules-studio/placement.sh status` | Show the rule and the studio's node |
| `./apps/golden-rules-studio/placement.sh apply` | Set the rule; no restart if it is already set |
| `./apps/golden-rules-studio/placement.sh revert` | Remove the rule |

Setting or removing the rule restarts the studio once and stops whatever is running in it, so run it
when no "Improve rules" run is going.

## Memory

The studio requests 512 MB, but may use up to its 6 GB limit; at the limit Kubernetes kills and restarts
it. The scheduler counts only the request. `cluster-node-1` and `cluster-node-3` both run etcd, so check
their free memory (`kubectl top nodes`) before raising the limit.

## Deployments with kubectl

`kubectl apply` keeps the rule as long as the applied manifest has no `affinity` of its own.
`kubectl replace`, or deleting and recreating the Deployment, drops it: run `apply` again afterwards.
The lasting place for the rule is the studio's own manifest: copy `affinity` from
`placement-patch.yaml` into its pod template.

## Why not a taint

A taint on `cluster-node-2` keeps away every new pod without a matching toleration, not only the
studio. With `cluster-node-4` offline, that leaves two amd64 nodes for all other workloads.

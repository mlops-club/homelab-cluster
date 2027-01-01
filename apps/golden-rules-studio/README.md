# Golden Rules Studio: placement and memory

**Purpose**: Run the Golden Rules Studio on `cluster-node-3` or `cluster-node-1`, with memory reserved for it

**Scope**: Where the studio's pod runs and how much memory it requests. The studio itself is deployed from its
own repository

**Overview**: `cluster-node-2` is reserved for K5
    ([ADR 0008](../../.ai/docs/adr/0008-reserve-node-2-for-k5/decision.md)). A node affinity on the studio's
    Deployment allows only `cluster-node-1` and `cluster-node-3`, and prefers `cluster-node-3`. The memory
    request equals the 6 GiB limit, so the scheduler doesn't promise the same memory to other pods.

**Dependencies**: `kubectl` with patch rights on the Deployment

**Related**: `.ai/docs/NODE_REGISTRY.md`

---

## Use

| Command | Effect |
|---|---|
| `./apps/golden-rules-studio/placement.sh status` | Show the rule, the memory settings and the studio's node |
| `./apps/golden-rules-studio/placement.sh apply` | Set rule and request; no restart if both are already set |
| `./apps/golden-rules-studio/placement.sh revert` | Remove the rule; request back to 512 MiB |

A change restarts the studio once and stops whatever is running in it, so run it when no "Improve rules" run
is going.

## Memory

At its 6 GiB limit Kubernetes kills and restarts the studio. A higher limit doesn't fit beside the other
services on `cluster-node-1` or `cluster-node-3` (12 GB each, both run etcd); it needs fewer
services on one of them, or another node in the rule.

If neither node has 6 GiB unreserved, the studio's pod stays `Pending`. It doesn't start on another node.

## Deployments with kubectl

- `kubectl apply` keeps the affinity as long as the applied manifest has none of its own, but sets the memory
  request back to the manifest's value.
- `kubectl replace`, or deleting and recreating the Deployment, drops both.
- In either case run `apply` again. The lasting place for both is the studio's own manifest: copy the content of
  `placement-patch.yaml` into its pod template.
- With the taint of ADR 0008 set, a studio without the rule still doesn't land on `cluster-node-2`.

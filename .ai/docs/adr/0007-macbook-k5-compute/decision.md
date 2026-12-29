# ADR 0007: K5 Compute on the MacBook, Beside the k3s VM

**Purpose**: Record how the MacBook Pro lends CPU and memory to K5 jobs while it also hosts `cluster-node-5`

**Scope**: K5's compute node (`k2-node`) on macOS, its limits, and the memory split between the k3s VM, K5 jobs and macOS

**Overview**: K5 jobs run on macOS itself, not in the k3s VM. K5's own installer creates the service user and the
    boot service; `macbook-node/k5-compute.sh` only calls it with a pinned binary and this repo's limits, and
    undoes it. The VM stays at 4 GiB, K5 jobs get up to 16 GB, and 12 GB is left for macOS. A macOS firewall rule
    keeps jobs off the home network and the tailnet; the public internet stays open.

**Dependencies**: `macbook-node/k5-compute.sh`, `macbook-node/host-setup.sh` (no sleep on AC), one K5 server with a public address and compute turned on

**Exports**: The K5 compute node `macbook-pro`; the memory split of the MacBook

**Related**: `.ai/docs/adr/0006-macbook-cluster-node/decision.md`, `.ai/docs/NODE_REGISTRY.md`, [K5](https://github.com/AlakazamLabs/K5)

---

**Status**: Proposed

## Context

- The MacBook (M2 Max, 12 cores, 32 GB) hosts the `cluster-node-5` VM. The VM has 4 GiB: system pods use
  about 156 MiB of it, and the whole guest about 1.75 GiB.
- That leaves about 28 GB on the Mac. K5 can use other machines for heavy jobs such as builds and tests, and some
  of them need macOS.
- Memory given to the VM isn't returned to macOS (ADR 0006), so jobs inside the VM would need a larger VM all the time.

## Decision

1. **Jobs run on macOS**, through K5's compute node, outside the k3s cluster.
2. **K5's installer does the installing.** `k2-node setup` creates the hidden, no-login user `_k2node`
   (home `/var/k2node`), the group `k2nodectl` for people who may pause the node or change its limits, and the
   LaunchDaemons `dev.k2.node` and `dev.k2.node-admin`. This repo adds no user, and one service: the firewall guard below.
3. **Limits**, set by `k5-compute.sh apply`. The K5 server can lower them, not raise them without the owner's approval:

   | Setting | Value | Why |
   |---|---|---|
   | `mem_cap_gb` | 16 | 32 minus 4 for the VM leaves 28; 12 stays free for macOS, its file cache and overshoot |
   | `cpu_cap_percent` | 75 | K5's default; leaves 3 cores for the VM and macOS |
   | `disk_budget_gb` | 100 | Below K5's default of 150: the VM's disk can grow to 256 GiB on the same SSD |
   | `max_parallel` | 2 | K5's default |
   | `availability` | `plugged_in` | No new jobs on battery |

4. **Jobs stay off the home network and the tailnet through a macOS firewall (pf) rule** on K5's user. Jobs run as
   `_k2node`, the user of K5's own service, and that service needs only the K5 server's public address and the internet.
   - Blocked, TCP and UDP: `10/8`, `172.16/12`, `192.168/16`, `169.254/16`, `100.64/10` (tailnet), multicast, broadcast,
     and all IPv6 except `::1`, because devices at home can have public IPv6 addresses.
   - The rule covers every user whose name starts with `_k2`, in case a K5 update gives jobs a user of their own.
   - It sits in its own anchor under macOS's `com.apple/*` line, so `/etc/pf.conf` stays as Apple ships it.
5. **No rule, no node.** K5's service is disabled in launchd, so it doesn't start by itself at boot. A root guard
   (`org.mlops-club.k5-firewall`, at boot and every minute) loads the rule, checks it, and only then starts the service. If another
   tool removes the rule, the guard puts it back; if that fails, it stops the service and its jobs.
6. **Remote admin level `policy`**: K5 keeps the node's program updated. Root commands stay off. K5's installer asks for
   the level once and keeps it on later runs.
7. **The owner's home folder becomes private** (mode 700). K5's sandbox already closes `/Users` to jobs; this is a second barrier.
   `revert` restores the earlier mode.

## Alternatives considered

| Option | Why not |
|---|---|
| K5 jobs in the k3s VM or as pods on `cluster-node-5` | Needs a larger VM whose memory macOS never gets back; can't run macOS jobs |
| A second Lima VM for jobs | Same memory problem; still no macOS jobs. Better isolation, so worth another look if jobs become untrusted |
| Two K5 servers: one that only administers the node, one that runs jobs with K5's `no-lan` | K5 applies `no-lan` only to a second server. A server that runs nothing would administer the Mac, and git over ssh and SwiftPM downloads fail |
| One K5 server without the rule | Its jobs get the full network, or with `network=none` in the node's policy none at all |
| Our own user and LaunchDaemon | K5's installer already makes both, and its updates and uninstaller expect its own |
| `mem_cap_gb` 24 (K5's default, 3/4 of RAM) | With the VM it leaves 4 GB for macOS |

## Verification

Read in the source of K5 0.47.6 and in Apple's published kernel source. **Not run on the Mac.** After rows 1 to 3 under
[Operations](#operations):

- `sudo macbook-node/k5-compute.sh status` says "rule in force" and shows the limits above.
- **Before any other grant**, in a job: `curl https://github.com`, `git ls-remote` over ssh and a DNS lookup work. `curl -k`
  to `https://192.168.50.226:6443`, a tailnet address and the Mac's own `192.168` address fails, and so does `nc -u` to the router.
- `sudo pfctl -a com.apple/000.homelab-k5 -F rules`: within a minute `status` says "rule in force" again.
- After a restart of the Mac: `/var/log/homelab-k5-firewall.log` says the rule was in force before the node started.
- After each macOS update: `status`.
- `kubectl get node cluster-node-5` stays Ready while a job runs.
- Memory pressure in Activity Monitor stays green during two jobs at once.

## Limitations

- **The memory cap isn't a hard wall.** K5 uses it to decide what to start. macOS has no cgroups, so a job that uses more than
  it asked for isn't stopped by the kernel. The 12 GB for macOS covers some of that.
- **The rule stops accidents and ordinary tools, not a hostile job.** Grant only trusted workspaces. Still open:
  - **Tailscale's own helper.** Its local service accepts any user on the Mac, and `tailscale nc <host> <port>` connects from
    Tailscale's process, not from the job. K5's `no-lan` leaves the same door open.
  - Services on the Mac's `127.0.0.1`, including the VM's SSH port (needs a key), and macOS services that act for a job.
  - The home router's public address, with whatever the router answers or forwards there.
  - DNS lookups, including names of devices at home, and ping. pf can match a user only for TCP and UDP.
- **Up to a minute without the rule** if another tool removes it while a job runs.
- **K5's updates.** While its service is disabled in launchd, K5 can't reload a changed service file; it keeps the old one and the
  guard starts the node again. `apply` installs the new file.
- **No home network also means** no Harbor, no NAS and no cluster API in jobs.
- **Secrets.** K5 has no secret isolation between jobs on macOS.
- **Packages.** Jobs can't install system packages; the owner uses Homebrew.

## Consequences

- `cluster-node-5` has about 3.3 GiB for pods, so it can hardly take over work from other nodes.
- Raising the VM's memory means lowering `mem_cap_gb` by the same amount.

## Operations

| Task | Command |
|---|---|
| Install, or set the limits again | `sudo macbook-node/k5-compute.sh apply` |
| 1. Install | The row above |
| 2. Connect the K5 server | On it: `k5 compute node add macbook-pro` (code valid 10 minutes). On the Mac: `sudo CONTROLLER=https://<K5 server> macbook-node/k5-compute.sh enroll`. Then on the server: `k5 compute node confirm macbook-pro <6 digits>` |
| 3. Grant one trusted workspace and run the checks under Verification | On the server: `k5 compute grant macbook-pro --workspace <workspace>` |
| Pause, resume | `"/Library/Application Support/K2/node/k2-node" pause`, `… resume` |
| Remove | `sudo macbook-node/k5-compute.sh revert`, then on the K5 server `k5 compute node remove macbook-pro` |

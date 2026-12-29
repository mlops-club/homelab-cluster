#!/usr/bin/env bash
# Purpose: Lend part of the MacBook to K5 as a compute node, on macOS beside the k3s VM, and undo it
# Scope: Calls K5's own installer and uninstaller (`k2-node setup` / `k2-node uninstall`) with this repo's settings,
#     and keeps K5 jobs off the home network and the tailnet with a macOS firewall (pf) rule. The hidden user
#     `_k2node`, the group `k2nodectl` and the LaunchDaemons `dev.k2.node` and `dev.k2.node-admin` are K5's; the
#     pf anchor and the LaunchDaemon `org.mlops-club.k5-firewall` are this script's.
# Overview: Idempotent. `apply` downloads the pinned k2-node, checks its sha256, runs K5's installer, sets the limits
#     below and installs the firewall guard. A later `apply` keeps the installed binary (K5 updates it). `enroll`
#     connects the node to one K5 server with a one-time code read from the terminal, never put on a command line.
#     The guard runs at boot and every minute. K5's service is disabled in launchd, so it can't start by itself; the
#     guard starts it once the rule is in force, and stops it and its jobs when the rule can't be put back.
#     `revert` runs K5's uninstaller, removes rule and guard, and restores the mode of the owner's home folder.
#     Sleep, lid and boot settings are host-setup.sh's.
# Dependencies: Apple Silicon macOS, curl, shasum, pfctl; an admin password; host-setup.sh applied
# Interfaces: sudo ./k5-compute.sh apply|revert|status   (status exits 1 when the firewall rule isn't in force)
#     sudo CONTROLLER=https://<K5 server> [NODE_NAME=macbook-pro] ./k5-compute.sh enroll
#     (env for apply: MEM_CAP_GB, CPU_CAP_PERCENT, DISK_BUDGET_GB, MAX_PARALLEL); `guard` is for the LaunchDaemon
# Implementation: MEM_CAP_GB is host RAM minus the VM (4 GiB) minus 12 GiB for macOS: 16 on a 32 GB Mac.
#     The anchor hangs under macOS's own `anchor "com.apple/*"` line, so /etc/pf.conf isn't edited or reloaded.
#     The home folder's mode before the first apply is kept in ~SUDO_USER/.config/homelab-macbook-node/home-mode.txt.
#     See .ai/docs/adr/0007-macbook-k5-compute/decision.md.

set -euo pipefail

K2_NODE_VERSION="v0.47.6"
K2_NODE_SHA256="545e64129ecfbd928fda0e90bfe9b6a4e9391088834f57a32986b4d3200896d1"
K2_NODE_URL="https://github.com/AlakazamLabs/K5/releases/download/${K2_NODE_VERSION}/k2-node-macos-aarch64"

ACTION="${1:-status}"
MEM_CAP_GB="${MEM_CAP_GB:-16}"
CPU_CAP_PERCENT="${CPU_CAP_PERCENT:-75}"
DISK_BUDGET_GB="${DISK_BUDGET_GB:-100}"
MAX_PARALLEL="${MAX_PARALLEL:-2}"
NODE_NAME="${NODE_NAME:-macbook-pro}"
CONTROLLER="${CONTROLLER:-}"

BIN="/Library/Application Support/K2/node/k2-node"
NODE_LABEL="dev.k2.node"
NODE_PLIST="/Library/LaunchDaemons/${NODE_LABEL}.plist"

GUARD_LABEL="org.mlops-club.k5-firewall"
GUARD_PLIST="/Library/LaunchDaemons/${GUARD_LABEL}.plist"
GUARD_DIR="/Library/Application Support/homelab-k5-firewall"
GUARD_LOG="/var/log/homelab-k5-firewall.log"
PF_TOKEN="${GUARD_DIR}/pf-token"

# "000" sorts first, so the rule is read before Apple's anchors.
ANCHOR="com.apple/000.homelab-k5"
# Home networks, link-local, the tailnet, multicast, broadcast. IPv6 is blocked whole, except ::1.
BLOCKED_V4="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 100.64.0.0/10 224.0.0.0/4 255.255.255.255"

require_mac_root() {
  if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "this runs on an Apple Silicon Mac" >&2
    exit 1
  fi
  if [[ "${EUID}" -ne 0 ]]; then
    echo "run with sudo: sudo $0 ${ACTION}" >&2
    exit 1
  fi
}

require_owner() {
  require_mac_root
  if [[ -z "${SUDO_USER:-}" || "${SUDO_USER}" == "root" ]]; then
    echo "run with sudo from your own account: sudo $0 ${ACTION}" >&2
    exit 1
  fi
  USER_HOME="$(dscl . -read "/Users/${SUDO_USER}" NFSHomeDirectory | awk '{print $2}')"
  STATE_DIR="${USER_HOME}/.config/homelab-macbook-node"
  HOME_MODE_BACKUP="${STATE_DIR}/home-mode.txt"
}

# --- firewall -------------------------------------------------------------------------------------------------

# Every K5 user on this Mac: _k2node now, and any other _k2… user a K5 update or its iPhone Simulator adds.
k5_users() { dscl . -list /Users | grep '^_k2' || true; }

firewall_rules() {
  local user
  for user in $(k5_users); do
    echo "block return out quick inet proto { tcp udp } from any to { ${BLOCKED_V4// /, } } user ${user}"
    echo "block return out quick inet6 proto { tcp udp } from any to ! ::1 user ${user}"
  done
}

# Prints what is missing; prints nothing when the rule is in force.
firewall_problem() {
  local users user info main rules blocked want found
  users="$(k5_users)"
  [[ -n "${users}" ]] || { echo "no K5 user on this Mac"; return; }
  info="$(pfctl -s info 2>/dev/null || true)"
  [[ "${info}" == *"Status: Enabled"* ]] || { echo "pf is off"; return; }
  main="$(pfctl -s rules 2>/dev/null || true)"
  [[ "${main}" == *'anchor "com.apple/*"'* ]] || { echo "pf's main rules lack macOS's com.apple anchor"; return; }
  rules="$(pfctl -a "${ANCHOR}" -s rules 2>/dev/null || true)"
  read -ra blocked <<<"${BLOCKED_V4}"
  want=$(((${#blocked[@]} + 1) * 2)) # each destination for tcp and for udp
  for user in ${users}; do
    found="$(grep -cE "^block return out quick .* user = $(id -u "${user}")( |\$)" <<<"${rules}" || true)"
    [[ "${found}" -eq "${want}" ]] || { echo "${found} of ${want} rules loaded for ${user}"; return; }
  done
}

firewall_load() {
  local out
  firewall_rules | pfctl -a "${ANCHOR}" -f - 2>/dev/null || true
  out="$(pfctl -s info 2>/dev/null || true)"
  if [[ "${out}" != *"Status: Enabled"* ]]; then
    # -E counts users of pf, so releasing the token in revert doesn't switch pf off for others.
    out="$(pfctl -E 2>&1 || true)"
    awk '/^Token/ {print $NF}' <<<"${out}" >"${PF_TOKEN}"
  fi
}

node_loaded() { launchctl print "system/${NODE_LABEL}" >/dev/null 2>&1; }

node_stop() {
  launchctl disable "system/${NODE_LABEL}"
  launchctl bootout "system/${NODE_LABEL}" 2>/dev/null || true
  # Jobs outlive the service by design (K5 updates), so end them too.
  local user
  for user in $(k5_users); do pkill -KILL -u "${user}" 2>/dev/null || true; done
}

guard() {
  require_mac_root
  [[ -x "${BIN}" && -f "${NODE_PLIST}" ]] || return 0
  local problem
  problem="$(firewall_problem)"
  if [[ -n "${problem}" ]]; then
    echo "$(date '+%F %T') ${problem}; loading the rule"
    firewall_load
    problem="$(firewall_problem)"
  fi
  if [[ -n "${problem}" ]]; then
    echo "$(date '+%F %T') RULE NOT IN FORCE (${problem}): K5 node stopped"
    node_stop
    return 1
  fi
  if ! node_loaded; then
    launchctl enable "system/${NODE_LABEL}"
    launchctl bootstrap system "${NODE_PLIST}" || true
    echo "$(date '+%F %T') rule in force: K5 node started"
  fi
  # Disabled only means "don't start by itself at boot"; the running service isn't touched.
  launchctl disable "system/${NODE_LABEL}"
}

guard_install() {
  # Root runs this copy, so it can't be the one in the owner's checkout.
  install -d -o root -g wheel -m 0755 "${GUARD_DIR}"
  install -o root -g wheel -m 0755 "$0" "${GUARD_DIR}/k5-compute.sh"
  cat >"${GUARD_PLIST}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${GUARD_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string><string>${GUARD_DIR}/k5-compute.sh</string><string>guard</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>60</integer>
  <key>StandardOutPath</key><string>${GUARD_LOG}</string>
  <key>StandardErrorPath</key><string>${GUARD_LOG}</string>
</dict>
</plist>
PLIST
  chmod 644 "${GUARD_PLIST}"
  plutil -lint "${GUARD_PLIST}" >/dev/null
}

guard_unload() { launchctl bootout "system/${GUARD_LABEL}" 2>/dev/null || true; }

# --- K5's installer --------------------------------------------------------------------------------------------

# Runs after every setup, also a failed one: check the rule now, then hand over to the guard.
setup_done() {
  local code=$?
  trap - EXIT
  [[ -z "${DOWNLOAD_DIR:-}" ]] || rm -rf "${DOWNLOAD_DIR}"
  guard || code=1
  launchctl bootstrap system "${GUARD_PLIST}" || code=1
  if [[ "${code}" -ne 0 ]]; then
    echo "NOT FINISHED: see above, then 'sudo $0 status'" >&2
  fi
  exit "${code}"
}

# K5's installer reloads its service and fails if launchd refuses, so the guard steps aside meanwhile.
setup_begin() {
  guard_install
  guard_unload
  trap setup_done EXIT
  [[ -z "$(k5_users)" ]] || firewall_load
  launchctl enable "system/${NODE_LABEL}"
}

apply() {
  require_owner
  sudo -u "${SUDO_USER}" -H mkdir -p "${STATE_DIR}"
  if [[ ! -f "${HOME_MODE_BACKUP}" ]]; then
    stat -f %Lp "${USER_HOME}" >"${HOME_MODE_BACKUP}"
    chown "${SUDO_USER}" "${HOME_MODE_BACKUP}"
  fi

  setup_begin
  if [[ -x "${BIN}" ]]; then
    # Without --remote-admin the installer keeps the level the node has.
    "${BIN}" setup --human "${SUDO_USER}" --private-home
  else
    DOWNLOAD_DIR="$(mktemp -d)"
    curl -fsSL --proto '=https' -o "${DOWNLOAD_DIR}/k2-node" "${K2_NODE_URL}"
    echo "${K2_NODE_SHA256}  ${DOWNLOAD_DIR}/k2-node" | shasum -a 256 -c -
    chmod 755 "${DOWNLOAD_DIR}/k2-node"
    # policy: K5 may update this node and narrow its limits; it can't run root commands.
    # The node has no server yet, so it can't get a job before the rule is loaded.
    "${DOWNLOAD_DIR}/k2-node" setup --human "${SUDO_USER}" --private-home --remote-admin policy
  fi

  # plugged_in: no new jobs on battery, for example after `host-setup.sh pause` before travel.
  "${BIN}" policy set "mem_cap_gb=${MEM_CAP_GB}" "cpu_cap_percent=${CPU_CAP_PERCENT}" \
    "disk_budget_gb=${DISK_BUDGET_GB}" "max_parallel=${MAX_PARALLEL}" availability=plugged_in
}

enroll() {
  require_owner
  if [[ ! -x "${BIN}" ]]; then
    echo "not installed; run 'sudo $0 apply' first" >&2
    exit 1
  fi
  if [[ -z "${CONTROLLER}" ]]; then
    echo "set CONTROLLER to the K5 server's https address" >&2
    exit 2
  fi
  local problem code
  problem="$(firewall_problem)"
  if [[ -n "${problem}" ]]; then
    echo "firewall rule not in force (${problem}); run 'sudo $0 apply' first" >&2
    exit 1
  fi
  IFS= read -rsp "One-time code from 'k5 compute node add ${NODE_NAME}' on ${CONTROLLER} (not shown): " code
  echo
  setup_begin
  # printf is a shell builtin, so the code is in no process's arguments.
  printf '%s\n' "${code}" | "${BIN}" setup --human "${SUDO_USER}" --private-home \
    --controller "${CONTROLLER}" --enroll - --name "${NODE_NAME}"
  echo "now confirm the 6-digit code above on ${CONTROLLER}"
}

revert() {
  require_owner
  guard_unload
  node_stop
  if [[ -x "${BIN}" ]]; then
    "${BIN}" uninstall
  else
    echo "k2-node is not installed" >&2
  fi
  launchctl enable "system/${NODE_LABEL}" # clears our "disabled" mark
  pfctl -a "${ANCHOR}" -F rules 2>/dev/null || true
  if [[ -s "${PF_TOKEN}" ]]; then
    pfctl -X "$(cat "${PF_TOKEN}")" 2>/dev/null || true
  fi
  rm -f "${GUARD_PLIST}" "${PF_TOKEN}" "${GUARD_DIR}/k5-compute.sh" "${GUARD_LOG}"
  rmdir "${GUARD_DIR}" 2>/dev/null || true
  if [[ -f "${HOME_MODE_BACKUP}" ]]; then
    local mode
    mode="$(cat "${HOME_MODE_BACKUP}")"
    if [[ "${mode}" =~ ^[0-7]{3,4}$ ]]; then
      chmod "${mode}" "${USER_HOME}"
      rm -f "${HOME_MODE_BACKUP}"
      echo "restored ${USER_HOME} to mode ${mode}"
    fi
  fi
  echo "also run on the K5 server: k5 compute node remove ${NODE_NAME}"
}

status() {
  require_mac_root
  local problem bad=0
  echo "--- firewall ---"
  problem="$(firewall_problem)"
  if [[ -z "${problem}" ]]; then
    echo "rule in force: no direct TCP or UDP from K5 jobs to the home network or the tailnet"
  else
    bad=1
    echo "!!! FIREWALL RULE NOT IN FORCE: ${problem}"
    if node_loaded; then
      echo "!!! THE K5 NODE IS RUNNING WITHOUT IT. Stop it: sudo launchctl bootout system/${NODE_LABEL}"
    fi
  fi
  if ! launchctl print "system/${GUARD_LABEL}" >/dev/null 2>&1; then
    bad=1
    echo "!!! THE FIREWALL GUARD ISN'T LOADED: nothing puts the rule back"
  fi
  tail -n 3 "${GUARD_LOG}" 2>/dev/null || true
  echo "--- launchd ---"
  launchctl print "system/${NODE_LABEL}" 2>/dev/null | grep -E "state =|pid =|last exit" || echo "${NODE_LABEL} not loaded"
  if [[ -x "${BIN}" ]]; then
    echo "--- node ---"
    "${BIN}" version
    "${BIN}" status || true
    echo "--- limits ---"
    "${BIN}" policy show
  fi
  return "${bad}"
}

case "${ACTION}" in
  apply) apply ;;
  enroll) enroll ;;
  guard) guard ;;
  revert) revert ;;
  status) status ;;
  *) echo "usage: sudo $0 apply|enroll|revert|status" >&2; exit 2 ;;
esac

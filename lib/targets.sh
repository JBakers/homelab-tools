#!/bin/bash
# lib/targets.sh - Reach a target host over pct, locally or over SSH
# Usage: source "$LIB_DIR/targets.sh"
#
# On a Proxmox VE host (pct available) a name is resolved like this:
#   - the Proxmox host's own name  -> "local"  (runs directly, needs root)
#   - a container ID or hostname   -> "pct"    (pct exec / pct push)
#   - anything else                -> "ssh"    (~/.ssh/config)
# Elsewhere every name is "ssh".
#
# HLT_TRANSPORT=ssh forces SSH, HLT_TRANSPORT=pct refuses to fall back to SSH.

HLT_TARGET_KIND=""
HLT_TARGET_ID=""
HLT_TARGET_NAME=""

# Print "<id> <short hostname> <status>" for every container on this node.
hlt_pct_list() {
    command -v pct &>/dev/null || return 0
    local id status name host
    while read -r id status _ name; do
        [[ "$id" =~ ^[0-9]+$ ]] || continue
        host=""
        if [[ -r "/etc/pve/lxc/$id.conf" ]]; then
            host=$(awk -F': *' '$1=="hostname" {print $2; exit}' "/etc/pve/lxc/$id.conf")
        fi
        host="${host:-$name}"
        host="${host%%.*}"
        echo "$id ${host:-ct$id} $status"
    done < <(pct list 2>/dev/null | tail -n +2 | awk '{print $1, $2, $3, $NF}')
}

# Names of the targets on this Proxmox node: the host itself + running containers
hlt_pct_target_names() {
    command -v pct &>/dev/null || return 0
    hostname -s
    hlt_pct_list | awk '$3=="running" {print $2}'
}

# Resolve a name. Sets HLT_TARGET_KIND / HLT_TARGET_ID / HLT_TARGET_NAME.
# Returns 1 when HLT_TRANSPORT=pct and the name is not a container or this host.
hlt_resolve_target() {
    local name="$1"
    HLT_TARGET_NAME="$name"  # for callers
    export HLT_TARGET_NAME
    HLT_TARGET_KIND="ssh"
    HLT_TARGET_ID="$name"

    [[ "${HLT_TRANSPORT:-auto}" == "ssh" ]] && return 0

    if command -v pct &>/dev/null; then
        if [[ "$name" == "$(hostname -s)" || "$name" == "$(hostname -f 2>/dev/null)" || "$name" == "localhost" ]]; then
            HLT_TARGET_KIND="local"
            HLT_TARGET_ID=""
            return 0
        fi
        local id host status short="${name%%.*}"
        while read -r id host status; do
            if [[ "$name" == "$id" || "$short" == "$host" ]]; then
                HLT_TARGET_KIND="pct"
                HLT_TARGET_ID="$id"
                return 0
            fi
        done < <(hlt_pct_list)
    fi

    [[ "${HLT_TRANSPORT:-auto}" == "pct" ]] && return 1
    return 0
}

# Short label for messages, e.g. "CT 109" / "this host" / "ssh"
hlt_target_label() {
    case "$HLT_TARGET_KIND" in
        pct)   echo "CT $HLT_TARGET_ID" ;;
        local) echo "this host" ;;
        *)     echo "ssh" ;;
    esac
}

# Is the target reachable?
hlt_target_test() {
    case "$HLT_TARGET_KIND" in
        local) [[ "$(id -u)" == "0" ]] ;;
        pct)   pct status "$HLT_TARGET_ID" 2>/dev/null | grep -q running ;;
        *)     ssh -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT:-5}" -o "BatchMode=yes" "$HLT_TARGET_ID" "echo ok" &>/dev/null ;;
    esac
}

# Run a POSIX sh script as root on the target: hlt_target_run "<script>" [args...]
hlt_target_run() {
    local script="$1"; shift
    case "$HLT_TARGET_KIND" in
        local) sh -c "$script" hlt "$@" ;;
        pct)   pct exec "$HLT_TARGET_ID" -- sh -c "$script" hlt "$@" ;;
        *)
            local args="" a
            for a in "$@"; do
                args+=" '${a//\'/\'\\\'\'}'"
            done
            # root runs it directly, other users need passwordless sudo
            ssh -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT:-5}" -o "BatchMode=yes" "$HLT_TARGET_ID" \
                "if [ \"\$(id -u)\" = 0 ]; then sh -s --$args; else sudo -n sh -s --$args; fi" <<< "$script"
            ;;
    esac
}

# Copy a local file to a path on the target: hlt_target_push <local> <remote>
hlt_target_push() {
    case "$HLT_TARGET_KIND" in
        local) cp "$1" "$2" ;;
        pct)   pct push "$HLT_TARGET_ID" "$1" "$2" ;;
        *)     scp -q -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT:-5}" -o "BatchMode=yes" "$1" "$HLT_TARGET_ID:$2" ;;
    esac
}

# Print a file from the target (empty if missing)
hlt_target_cat() {
    # shellcheck disable=SC2016  # expanded on the target
    hlt_target_run 'cat "$1" 2>/dev/null || true' "$1"
}

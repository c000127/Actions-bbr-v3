#!/usr/bin/env bash
# Network parameter helper.
set -uo pipefail

MARKER='# Managed by Actions-bbr-v3 net-baseline'
SYSCTL_CONF="${XANMOD_NET_SYSCTL_CONF:-/etc/sysctl.d/99-z-xanmod-net-baseline.conf}"
SYSCTL_DIR="${XANMOD_NET_SYSCTL_DIR:-/etc/sysctl.d}"
CONFIG_DIR="${XANMOD_NET_CONFIG_DIR:-/etc/xanmod-bbr}"
CONFIG_FILE="${CONFIG_DIR}/config"
STATE_DIR="${XANMOD_NET_STATE_DIR:-/var/lib/xanmod-bbr}"
BACKUP_DIR="${STATE_DIR}/net-baseline-backup"
ROUTES_CONF="${CONFIG_DIR}/routes.conf"
PRESERVE_QDISC_FLAG="${CONFIG_DIR}/preserve-qdisc"
PRESERVE_CC_FLAG="${CONFIG_DIR}/preserve-cc"
SYSTEMD_DIR="${XANMOD_NET_SYSTEMD_DIR:-/etc/systemd/system}"
SERVICE_UNIT="${SYSTEMD_DIR}/xanmod-net-tune.service"
TIMER_UNIT="${SYSTEMD_DIR}/xanmod-net-tune.timer"
IFUP_DIR="${XANMOD_NET_IFUP_DIR:-/etc/network/if-up.d}"
IFUP_HOOK="${IFUP_DIR}/99-xanmod-net-tune"
SELF_BIN="${XANMOD_NET_BIN:-/usr/local/sbin/xanmod-net-tune}"

DRY_RUN=0
NO_PERSIST=0
PRESERVE_CC=0
FORCE_CC=""
PRESERVE_QDISC=0
WAIT_BOOT=0
INITCWND=32
INITRWND=32
INITCWND6=""
INITRWND6=""

log()  { printf '[xanmod-net-tune] %s\n' "$*"; }
warn() { printf '[xanmod-net-tune] WARN: %s\n' "$*" >&2; }
err()  { printf '[xanmod-net-tune] ERROR: %s\n' "$*" >&2; }

usage() {
    cat <<'EOF'
Usage: vps-net-tune.sh <apply|reconcile|status|audit|rollback> [options]

Options:
  --dry-run
  --no-persist
  --preserve-cc
  --force-cc <algo>
  --preserve-qdisc
  --initcwnd <N>
  --initrwnd <N>
  --initcwnd6 <N>
  --initrwnd6 <N>
  --wait-boot
  -h, --help
EOF
}

require_root() {
    if [[ $DRY_RUN -eq 1 || "${XANMOD_NET_ALLOW_NONROOT:-0}" == "1" ]]; then
        return 0
    fi
    if [[ $EUID -ne 0 ]]; then
        err "must run as root"
        exit 1
    fi
}

# ── Hardware & RAM Tier Detection ──────────────────────────

detect_mem_mb() {
    if [[ -n "${XANMOD_NET_MEM_MB:-}" ]]; then
        printf '%s\n' "$XANMOD_NET_MEM_MB"
        return 0
    fi
    awk '/^MemTotal:/ { printf "%d\n", int($2 / 1024); exit }' /proc/meminfo 2>/dev/null || echo 1024
}

detect_cpus() {
    if [[ -n "${XANMOD_NET_CPUS:-}" ]]; then
        printf '%s\n' "$XANMOD_NET_CPUS"
        return 0
    fi
    nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1
}

compute_tier() {
    local mem_mb=$1
    if (( mem_mb <= 600 )); then
        TIER="S"
        BUF_DEF=524288
        BUF_MAX=16777216
        TCP_RMEM="4096 524288 16777216"
        TCP_WMEM="4096 524288 16777216"
        FQ_LIMIT=16384
        FQ_FLOW_LIMIT=2048
        NOTSENT_LOWAT=262144
        NETDEV_BACKLOG=8192
        SOMAXCONN=4096
        SYN_BACKLOG=4096
        RING_CAP=1024
    elif (( mem_mb <= 1536 )); then
        TIER="M"
        BUF_DEF=1048576
        BUF_MAX=33554432
        TCP_RMEM="4096 1048576 33554432"
        TCP_WMEM="4096 1048576 33554432"
        FQ_LIMIT=24576
        FQ_FLOW_LIMIT=4096
        NOTSENT_LOWAT=524288
        NETDEV_BACKLOG=16384
        SOMAXCONN=8192
        SYN_BACKLOG=8192
        RING_CAP=2048
    elif (( mem_mb <= 3072 )); then
        TIER="L"
        BUF_DEF=1048576
        BUF_MAX=50331648
        TCP_RMEM="4096 1048576 50331648"
        TCP_WMEM="4096 1048576 50331648"
        FQ_LIMIT=32768
        FQ_FLOW_LIMIT=4096
        NOTSENT_LOWAT=524288
        NETDEV_BACKLOG=16384
        SOMAXCONN=8192
        SYN_BACKLOG=8192
        RING_CAP=4096
    else
        TIER="XL"
        BUF_DEF=2097152
        BUF_MAX=67108864
        TCP_RMEM="4096 1048576 67108864"
        TCP_WMEM="4096 1048576 67108864"
        FQ_LIMIT=40960
        FQ_FLOW_LIMIT=8192
        NOTSENT_LOWAT=524288
        NETDEV_BACKLOG=16384
        SOMAXCONN=8192
        SYN_BACKLOG=8192
        RING_CAP=4096
    fi
}

# ── Conflict-Safe CC Detection ─────────────────────────────

skyline_active() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-active --quiet skyline-speederd.service 2>/dev/null && return 0
        systemctl is-active --quiet skyline-speeder-enable.service 2>/dev/null && return 0
    fi
    return 1
}

other_sysctl_pins_non_bbr_cc() {
    local f line val=""
    local -a files=()
    if [[ "$SYSCTL_DIR" == "/etc/sysctl.d" && -f /etc/sysctl.conf ]]; then
        files+=("/etc/sysctl.conf")
    fi
    if [[ -d "$SYSCTL_DIR" ]]; then
        while IFS= read -r f; do
            [[ -n "$f" && -f "$f" ]] || continue
            [[ "$f" == "$SYSCTL_CONF" ]] && continue
            files+=("$f")
        done < <(
            (
                export LC_ALL=C
                shopt -s nullglob
                for f in "$SYSCTL_DIR"/*.conf; do
                    printf '%s\n' "$f"
                done
            ) | LC_ALL=C sort
        )
    fi
    [[ ${#files[@]} -gt 0 ]] || return 1
    for f in "${files[@]}"; do
        while IFS= read -r line; do
            val=$line
        done < <(awk -F= '/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=/{
            v = $2
            for (i = 3; i <= NF; i++) v = v "=" $i
            sub(/[#;].*$/, "", v)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            if (v != "") print v
        }' "$f" 2>/dev/null || true)
    done
    if [[ -n "$val" && "$val" != "bbr" ]]; then
        printf '%s\n' "$val"
        return 0
    fi
    return 1
}

resolve_target_cc() {
    local current available pinned
    current=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    available=" $(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true) "

    if [[ -n "$FORCE_CC" ]]; then
        if [[ "$available" == *" $FORCE_CC "* ]]; then
            printf '%s\n' "$FORCE_CC"
            return 0
        fi
        err "requested congestion control '$FORCE_CC' is not available (available:${available})"
        return 1
    fi

    if [[ $PRESERVE_CC -eq 1 || -f "$PRESERVE_CC_FLAG" ]]; then
        printf 'PRESERVE:%s\n' "${current:-unknown}"
        return 0
    fi

    if skyline_active; then
        printf 'PRESERVE:skyline(%s)\n' "${current:-unknown}"
        return 0
    fi

    case "$current" in
        ''|bbr|cubic|reno) ;;
        *)
            printf 'PRESERVE:%s\n' "$current"
            return 0
            ;;
    esac

    if pinned=$(other_sysctl_pins_non_bbr_cc); then
        if [[ "$current" == "$pinned" ]]; then
            printf 'PRESERVE:pinned(%s)\n' "$pinned"
            return 0
        fi
    fi

    if [[ "$available" == *" bbr "* ]]; then
        printf 'bbr\n'
    else
        printf 'PRESERVE:%s\n' "${current:-unknown}"
    fi
}

# ── Interface & Route Helpers ──────────────────────────────

resolve_nhid_spec() {
    local fam=$1 nhid=$2 nh_out=""
    [[ -n "$nhid" ]] || return 0
    nh_out=$(ip "$fam" nexthop get id "$nhid" 2>/dev/null || true)
    [[ -n "$nh_out" ]] || return 0
    awk '{
        gw=""; dev=""; onlink=""
        for (i = 1; i <= NF; i++) {
            if ($i == "via" && (i + 1) <= NF && gw == "") gw = $(i + 1)
            else if ($i == "dev" && (i + 1) <= NF && dev == "") dev = $(i + 1)
            else if ($i == "onlink") onlink = "onlink"
        }
        if (gw != "" || dev != "") printf "%s|%s|%s\n", gw, dev, onlink
    }' <<< "$nh_out"
}

detect_primary_ifaces() {
    local fam routes line nhid nh_out
    {
        for fam in -4 -6; do
            routes=$(ip "$fam" route show default 2>/dev/null || true)
            while IFS= read -r line; do
                [[ -n "$line" ]] || continue
                grep -qE '(^| )linkdown( |$)' <<< "$line" && continue
                awk '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!="") print $(i+1)}' <<< "$line"
                nhid=$(awk '{for(i=1;i<=NF;i++) if($i=="nhid") {print $(i+1); exit}}' <<< "$line")
                if [[ -n "$nhid" ]]; then
                    nh_out=$(ip "$fam" nexthop get id "$nhid" 2>/dev/null || true)
                    [[ -n "$nh_out" ]] && awk '{for(i=1;i<=NF;i++) if($i=="dev" && $(i+1)!="") print $(i+1)}' <<< "$nh_out"
                fi
            done <<< "$routes"
        done
    } | awk 'NF && !seen[$0]++'
}

is_managed_or_absent() {
    local target=$1
    if [[ -L "$target" ]]; then
        err "refusing to operate on symlink: $target"
        return 1
    fi
    if [[ -e "$target" ]] && ! grep -Fxq "$MARKER" "$target" 2>/dev/null; then
        err "file exists and is not managed by Actions-bbr-v3: $target"
        return 1
    fi
    return 0
}

write_managed_file() {
    local target=$1 mode=$2 content=$3 tmp
    is_managed_or_absent "$target" || return 1
    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] would write $target (mode $mode)"
        return 0
    fi
    mkdir -p "$(dirname "$target")"
    tmp="${target}.tmp.$$"
    [[ ! -e "$tmp" && ! -L "$tmp" ]] || { err "temp path exists: $tmp"; return 1; }
    printf '%s\n' "$content" > "$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$target"
}

# ── Layer 1: NIC / Softnet / RPS / Ring ────────────────────

tune_nic_iface() {
    local iface=$1 cpus=$2
    local sys_if="/sys/class/net/$iface"
    [[ -d "$sys_if" ]] || return 0

    local rxqs txqs cur_txq
    rxqs=$(find "$sys_if/queues" -maxdepth 1 -type d -name 'rx-*' 2>/dev/null | wc -l | tr -d ' ')
    txqs=$(find "$sys_if/queues" -maxdepth 1 -type d -name 'tx-*' 2>/dev/null | wc -l | tr -d ' ')
    rxqs=${rxqs:-1}; txqs=${txqs:-1}

    # 1a. txqueuelen floor (never lower an already higher txqueuelen)
    cur_txq=$(cat "$sys_if/tx_queue_len" 2>/dev/null || echo 0)
    if [[ "$cur_txq" =~ ^[0-9]+$ ]] && (( cur_txq > 0 && cur_txq < 1000 )); then
        if [[ $DRY_RUN -eq 1 ]]; then
            log "[dry-run] ip link set dev $iface txqueuelen 1000"
        else
            ip link set dev "$iface" txqueuelen 1000 2>/dev/null || true
        fi
    fi

    # 1b. RPS/RFS when CPU count exceeds NIC RX queues (e.g. 4 vCPU with 1-queue virtio_net)
    if (( cpus > rxqs && rxqs > 0 )); then
        local mask_cpus=$cpus mask flow_cnt q
        (( mask_cpus > 32 )) && mask_cpus=32
        mask=$(printf '%x' $(( (1 << mask_cpus) - 1 )))
        flow_cnt=$(( 32768 / rxqs ))
        for q in "$sys_if"/queues/rx-*; do
            [[ -d "$q" ]] || continue
            local cur_mask
            cur_mask=$(tr -d '0,\n' < "$q/rps_cpus" 2>/dev/null || true)
            if [[ -z "$cur_mask" ]]; then
                if [[ $DRY_RUN -eq 1 ]]; then
                    log "[dry-run] enable RPS/RFS on $iface (${q##*/}: rps_cpus=$mask rps_flow_cnt=$flow_cnt)"
                else
                    printf '%s' "$mask" > "$q/rps_cpus" 2>/dev/null || true
                    [[ -w "$q/rps_flow_cnt" ]] && printf '%s' "$flow_cnt" > "$q/rps_flow_cnt" 2>/dev/null || true
                fi
            fi
        done
        if [[ $DRY_RUN -eq 0 ]]; then
            sysctl -qw net.core.rps_sock_flow_entries=32768 2>/dev/null || true
        else
            log "[dry-run] sysctl -w net.core.rps_sock_flow_entries=32768"
        fi
    fi

    # 1c. Conservative NIC ring buffer check (only raise if supported & below RING_CAP)
    if command -v ethtool >/dev/null 2>&1; then
        local ring_out max_rx cur_rx max_tx cur_tx target_rx target_tx
        ring_out=$(ethtool -g "$iface" 2>/dev/null || true)
        if [[ -n "$ring_out" ]]; then
            max_rx=$(awk '/Pre-set maximums:/{s=1;next} /Current hardware settings:/{s=0} s && /^RX:/{print $2; exit}' <<< "$ring_out")
            cur_rx=$(awk '/Current hardware settings:/{s=1;next} s && /^RX:/{print $2; exit}' <<< "$ring_out")
            max_tx=$(awk '/Pre-set maximums:/{s=1;next} /Current hardware settings:/{s=0} s && /^TX:/{print $2; exit}' <<< "$ring_out")
            cur_tx=$(awk '/Current hardware settings:/{s=1;next} s && /^TX:/{print $2; exit}' <<< "$ring_out")
            if [[ "$max_rx" =~ ^[0-9]+$ && "$cur_rx" =~ ^[0-9]+$ && "$max_tx" =~ ^[0-9]+$ && "$cur_tx" =~ ^[0-9]+$ ]]; then
                target_rx=$max_rx; (( target_rx > RING_CAP )) && target_rx=$RING_CAP
                target_tx=$max_tx; (( target_tx > RING_CAP )) && target_tx=$RING_CAP
                if (( cur_rx < target_rx || cur_tx < target_tx )); then
                    local set_rx=$cur_rx set_tx=$cur_tx
                    (( cur_rx < target_rx )) && set_rx=$target_rx
                    (( cur_tx < target_tx )) && set_tx=$target_tx
                    if [[ $DRY_RUN -eq 1 ]]; then
                        log "[dry-run] ethtool -G $iface rx $set_rx tx $set_tx"
                    else
                        ethtool -G "$iface" rx "$set_rx" tx "$set_tx" 2>/dev/null || true
                    fi
                fi
            fi
        fi
    fi
}

# ── Layer 2: Multi-Queue Aware Pure FQ Qdisc ───────────────

tune_qdisc_iface() {
    local iface=$1
    if [[ $PRESERVE_QDISC -eq 1 || -f "$PRESERVE_QDISC_FLAG" ]]; then
        log "preserving existing qdisc on $iface"
        return 0
    fi
    command -v tc >/dev/null 2>&1 || return 0

    local qout
    qout=$(tc qdisc show dev "$iface" 2>/dev/null || true)
    [[ -n "$qout" ]] || return 0

    # Multi-queue NIC (`mq` root): keep `mq` intact and tune each child queue!
    if grep -qE '^qdisc mq ' <<< "$qout"; then
        local mq_handle parents parent line needs_update=0
        mq_handle=$(awk '/^qdisc mq /{print $3; exit}' <<< "$qout")
        # Default boot `mq 0:` has no explicit handle, so tc cannot attach/replace
        # child queues under `:N`. Re-attach `mq` with explicit `handle 1:` first.
        if [[ "$mq_handle" == "0:" ]]; then
            if [[ $DRY_RUN -eq 1 ]]; then
                log "[dry-run] tc qdisc replace dev $iface root handle 1: mq"
            else
                tc qdisc replace dev "$iface" root handle 1: mq 2>/dev/null || {
                    warn "failed to assign handle 1: to mq on $iface"
                    return 0
                }
                qout=$(tc qdisc show dev "$iface" 2>/dev/null || true)
            fi
            mq_handle="1:"
        fi
        parents=$(awk -v h="$mq_handle" '$1=="qdisc" && $4=="parent" && index($5, h)==1 {print $5}' <<< "$qout")
        if [[ -z "$parents" ]]; then
            local txqs i minor
            txqs=$(find "/sys/class/net/$iface/queues" -maxdepth 1 -type d -name 'tx-*' 2>/dev/null | wc -l | tr -d ' ')
            for ((i = 1; i <= ${txqs:-1}; i++)); do
                printf -v minor '%x' "$i"
                parents+=$'\n'"${mq_handle}${minor}"
            done
        fi
        while IFS= read -r parent; do
            [[ -n "$parent" ]] || continue
            line=$(awk -v p="$parent" '$5 == p {print; exit}' <<< "$qout")
            if grep -qE "^qdisc fq .*limit ${FQ_LIMIT}p .*flow_limit ${FQ_FLOW_LIMIT}p" <<< "$line"; then
                continue
            fi
            needs_update=1
            if [[ $DRY_RUN -eq 1 ]]; then
                log "[dry-run] tc qdisc replace dev $iface parent $parent fq limit $FQ_LIMIT flow_limit $FQ_FLOW_LIMIT quantum 3028 initial_quantum 15140"
            else
                tc qdisc replace dev "$iface" parent "$parent" fq \
                    limit "$FQ_LIMIT" flow_limit "$FQ_FLOW_LIMIT" \
                    quantum 3028 initial_quantum 15140 2>/dev/null || \
                    warn "failed to tune mq child $parent on $iface"
            fi
        done <<< "$parents"
        [[ $needs_update -eq 1 ]] && log "tuned mq child fq queues on $iface (limit=${FQ_LIMIT}p flow_limit=${FQ_FLOW_LIMIT}p)"
        return 0
    fi

    # Single-queue NIC: check if already pure fq with target limit/flow_limit
    if grep -qE "^qdisc fq .* root .*limit ${FQ_LIMIT}p .*flow_limit ${FQ_FLOW_LIMIT}p" <<< "$qout"; then
        return 0
    fi
    # Replace root qdisc with pure fq (never touching clsact/ingress)
    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] tc qdisc replace dev $iface root fq limit $FQ_LIMIT flow_limit $FQ_FLOW_LIMIT quantum 3028 initial_quantum 15140"
    else
        # If current root is htb/classful, deleting root first avoids RTNETLINK classful replace issues
        if grep -qE '^qdisc (htb|hfsc|tbf|prio|cbq) ' <<< "$qout"; then
            tc qdisc del dev "$iface" root 2>/dev/null || true
        fi
        tc qdisc replace dev "$iface" root fq \
            limit "$FQ_LIMIT" flow_limit "$FQ_FLOW_LIMIT" \
            quantum 3028 initial_quantum 15140 2>/dev/null || \
            warn "failed to set fq qdisc on $iface"
        log "applied pure fq on $iface (limit=${FQ_LIMIT}p flow_limit=${FQ_FLOW_LIMIT}p)"
    fi
}

# ── Layer 3: RAM-Tiered Conflict-Safe Sysctl ───────────────

build_sysctl_content() {
    local mem_mb=$1 target_cc=$2
    local cc_block eff_buf_max=$BUF_MAX eff_tcp_wmem=$TCP_WMEM
    if [[ "$target_cc" == PRESERVE:* ]]; then
        cc_block="# Congestion control preserved (${target_cc#PRESERVE:}); not overridden by net-baseline."
    else
        cc_block="net.ipv4.tcp_congestion_control = ${target_cc}"
    fi
    # Align tcp_wmem max when active
    if skyline_active && (( mem_mb > 600 && eff_buf_max < 67108864 )); then
        eff_buf_max=67108864
        eff_tcp_wmem="4096 1048576 67108864"
    fi

    cat <<EOF
${MARKER}
# Auto-generated (Tier ${TIER})

# Queueing & Congestion Control
net.core.default_qdisc = fq
${cc_block}

# Layer 1/3: Softnet & Socket Queues (RAM Tier ${TIER})
net.core.netdev_max_backlog = ${NETDEV_BACKLOG}
net.core.netdev_budget = 600
net.core.netdev_budget_usecs = 8000
net.core.somaxconn = ${SOMAXCONN}
net.core.optmem_max = 131072
net.core.rmem_default = ${BUF_DEF}
net.core.wmem_default = ${BUF_DEF}
net.core.rmem_max = ${eff_buf_max}
net.core.wmem_max = ${eff_buf_max}

# Layer 3: TCP & UDP Transport Floor
net.ipv4.tcp_rmem = ${TCP_RMEM}
net.ipv4.tcp_wmem = ${eff_tcp_wmem}
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.ipv4.tcp_max_syn_backlog = ${SYN_BACKLOG}
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_thin_linear_timeouts = 1
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_fastopen = 1027
net.ipv4.tcp_notsent_lowat = ${NOTSENT_LOWAT}
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_recovery = 1
net.ipv4.tcp_early_retrans = 3
net.ipv4.tcp_max_reordering = 300
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_rfc1337 = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 5
net.ipv4.ip_local_port_range = 10000 65535
EOF
}

apply_sysctl() {
    local mem_mb=$1 target_cc=$2 content
    content=$(build_sysctl_content "$mem_mb" "$target_cc")
    write_managed_file "$SYSCTL_CONF" 0644 "$content" || return 1
    if [[ $DRY_RUN -eq 1 ]]; then
        log "[dry-run] sysctl -p $SYSCTL_CONF"
        return 0
    fi
    sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1 || warn "some sysctl keys were skipped on this kernel"
    if [[ "$SYSCTL_DIR" == "/etc/sysctl.d" || "${XANMOD_NET_RUN_SYSCTL_SYSTEM:-0}" == "1" ]]; then
        sysctl --system >/dev/null 2>&1 || true
    fi
    log "applied sysctl baseline ($SYSCTL_CONF, Tier $TIER, CC=$target_cc)"
}

# ── Layer 4: Drift-Proof IPv4 & IPv6 Route Tuning ──────────

# Normalize a route spec for `ip route replace`:
# - When Linux 6.x RA/systemd-networkd uses a nexthop object (`nhid <id>`), keep
#   `nhid <id>` and drop `via`/`dev`/`onlink` so the kernel replaces the route
#   IN PLACE instead of inserting a duplicate non-expiring route.
# - Strip ephemeral tokens (`expires`, `hoplimit`, `linkdown`) and any previous
#   `initcwnd [lock] N` / `initrwnd [lock] N`.
clean_route_spec() {
    awk '{
        has_nhid = 0
        for (i = 1; i <= NF; i++) {
            if ($i == "nhid") { has_nhid = 1; break }
        }
        out = ""
        for (i = 1; i <= NF; i++) {
            if ($i == "expires" || $i == "hoplimit") {
                i++
                continue
            }
            if ($i == "linkdown") {
                continue
            }
            if ($i == "initcwnd" || $i == "initrwnd") {
                if ((i + 1) <= NF && $(i + 1) == "lock") {
                    i += 2
                } else {
                    i++
                }
                continue
            }
            if (has_nhid) {
                if ($i == "via" || $i == "dev") {
                    i++
                    continue
                }
                if ($i == "onlink") {
                    continue
                }
            }
            out = (out == "" ? $i : out " " $i)
        }
        print out
    }'
}

tune_default_routes_family() {
    local fam=$1 routes=$2 line cleaned cwnd rwnd
    if [[ "$fam" == "-6" ]]; then
        cwnd="$INITCWND6"
        rwnd="$INITRWND6"
    else
        cwnd="$INITCWND"
        rwnd="$INITRWND"
    fi
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        # Skip ECMP multipath continuation lines, multipath headers, and linkdown routes
        [[ "$line" =~ ^[[:space:]]*nexthop[[:space:]] ]] && continue
        grep -qE '(^| )linkdown( |$)' <<< "$line" && continue
        if ! grep -qE '(^| )(via|dev|nhid) ' <<< "$line"; then
            continue
        fi
        if grep -qE "(^| )initcwnd (lock )?${cwnd}( |$)" <<< "$line" && \
           grep -qE "(^| )initrwnd (lock )?${rwnd}( |$)" <<< "$line"; then
            continue
        fi
        cleaned=$(clean_route_spec <<< "$line")
        [[ -n "$cleaned" ]] || continue
        if [[ $DRY_RUN -eq 1 ]]; then
            log "[dry-run] ip $fam route replace $cleaned initcwnd $cwnd initrwnd $rwnd"
        else
            # shellcheck disable=SC2086
            ip "$fam" route replace $cleaned initcwnd "$cwnd" initrwnd "$rwnd" 2>/dev/null || \
                warn "could not update IP${fam#-} default route: $cleaned"
        fi
    done <<< "$routes"
}

ipv6_expected() {
    local dis=1 ra_all=0 ra_def=0 has_global="" f iface ra_if
    [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]] && dis=$(</proc/sys/net/ipv6/conf/all/disable_ipv6)
    [[ "$dis" == "0" ]] || return 1
    has_global=$(ip -6 addr show scope global 2>/dev/null || true)
    [[ -n "$has_global" ]] && return 0
    [[ -r /proc/sys/net/ipv6/conf/all/accept_ra ]] && ra_all=$(</proc/sys/net/ipv6/conf/all/accept_ra)
    [[ -r /proc/sys/net/ipv6/conf/default/accept_ra ]] && ra_def=$(</proc/sys/net/ipv6/conf/default/accept_ra)
    if [[ "$ra_all" =~ ^[0-9]+$ ]] && (( 10#$ra_all == 1 || 10#$ra_all == 2 )); then
        return 0
    fi
    if [[ "$ra_def" =~ ^[0-9]+$ ]] && (( 10#$ra_def == 1 || 10#$ra_def == 2 )); then
        return 0
    fi
    for f in /proc/sys/net/ipv6/conf/*/accept_ra; do
        [[ -r "$f" ]] || continue
        iface=${f%/accept_ra}
        iface=${iface##*/}
        case "$iface" in
            lo|all|default) continue ;;
        esac
        ra_if=$(<"$f")
        if [[ "$ra_if" =~ ^[0-9]+$ ]] && (( 10#$ra_if == 1 || 10#$ra_if == 2 )); then
            return 0
        fi
    done
    return 1
}

tune_default_routes() {
    local waited=0 v6_wait=0 def4="" def6=""
    if [[ $WAIT_BOOT -eq 1 ]]; then
        while (( waited < 15 )); do
            def4=$(ip -4 route show default 2>/dev/null || true)
            def6=$(ip -6 route show default 2>/dev/null || true)
            [[ -n "$def4" || -n "$def6" ]] && break
            sleep 1
            waited=$((waited + 1))
        done
        if [[ -n "$def4" && -z "$def6" ]] && ipv6_expected; then
            while (( v6_wait < 4 )); do
                sleep 1
                def6=$(ip -6 route show default 2>/dev/null || true)
                [[ -n "$def6" ]] && break
                v6_wait=$((v6_wait + 1))
            done
        fi
    else
        def4=$(ip -4 route show default 2>/dev/null || true)
        def6=$(ip -6 route show default 2>/dev/null || true)
    fi

    [[ -n "$def4" ]] && tune_default_routes_family -4 "$def4"
    [[ -n "$def6" ]] && tune_default_routes_family -6 "$def6"
}

extract_default_nexthop() {
    local fam=$1 def nhid gw="" dev="" onlink="" nh_resolved=""
    def=$(ip "$fam" route show default 2>/dev/null | awk '!(/(^| )linkdown( |$)/) && /(^| )(via|dev|nhid) /{print; exit}' || true)
    [[ -n "$def" ]] || return 0
    gw=$(awk '{for(i=1;i<=NF;i++) if($i=="via") {print $(i+1); exit}}' <<< "$def")
    dev=$(awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' <<< "$def")
    grep -qw onlink <<< "$def" && onlink="onlink"
    if [[ -z "$dev" && -z "$gw" ]]; then
        nhid=$(awk '{for(i=1;i<=NF;i++) if($i=="nhid") {print $(i+1); exit}}' <<< "$def")
        if [[ -n "$nhid" ]]; then
            nh_resolved=$(resolve_nhid_spec "$fam" "$nhid")
            if [[ -n "$nh_resolved" ]]; then
                IFS='|' read -r gw dev onlink <<< "$nh_resolved"
            fi
        fi
    fi
    printf '%s|%s|%s\n' "$gw" "$dev" "$onlink"
}

# Optional declarative per-route rules in /etc/xanmod-bbr/routes.conf:
#   <target-cidr> [via <gw> dev <if> [onlink]] [initcwnd N] [initrwnd N] [rto_min Nms] [congctl algo]
# If `via`/`dev` are omitted, automatically inherits the active default route gateway and device.
tune_custom_routes() {
    [[ -f "$ROUTES_CONF" ]] || return 0
    local def4_info="" def6_info="" def4_gw="" def4_dev="" def4_onlink="" def6_gw="" def6_dev="" def6_onlink=""
    local line target rest fam gw dev onlink spec
    def4_info=$(extract_default_nexthop -4)
    [[ -n "$def4_info" ]] && IFS='|' read -r def4_gw def4_dev def4_onlink <<< "$def4_info"
    def6_info=$(extract_default_nexthop -6)
    [[ -n "$def6_info" ]] && IFS='|' read -r def6_gw def6_dev def6_onlink <<< "$def6_info"

    while IFS= read -r line; do
        line=${line%%#*}
        line=$(awk '{$1=$1; print}' <<< "$line")
        [[ -n "$line" ]] || continue
        read -r target rest <<< "$line"
        [[ -n "$target" && -n "$rest" ]] || continue
        # iproute2 prints `congctl|initcwnd|initrwnd|rto_min lock <val>`, whereas `ip route replace` expects `<attr> <val>`
        rest=$(sed -E 's/(congctl|initcwnd|initrwnd|rto_min) lock /\1 /g' <<< "$rest")
        if [[ "$target" == *:* ]]; then
            fam="-6"; gw="$def6_gw"; dev="$def6_dev"; onlink="$def6_onlink"
        else
            fam="-4"; gw="$def4_gw"; dev="$def4_dev"; onlink="$def4_onlink"
        fi
        if grep -qE '(^| )(via|dev) ' <<< "$rest"; then
            spec="$target $rest"
        elif [[ -n "$gw" && -n "$dev" ]]; then
            spec="$target via $gw dev $dev ${onlink} $rest"
        elif [[ -n "$dev" ]]; then
            spec="$target dev $dev $rest"
        else
            warn "no default $fam gw/dev for custom route $target"
            continue
        fi
        if [[ $DRY_RUN -eq 1 ]]; then
            log "[dry-run] ip $fam route replace $spec"
        else
            # shellcheck disable=SC2086
            ip "$fam" route replace $spec 2>/dev/null || warn "failed custom route: ip $fam route replace $spec"
        fi
    done < "$ROUTES_CONF"
}

# ── Persistence (systemd service + 5m timer + if-up.d) ───────

install_persistence() {
    [[ $NO_PERSIST -eq 0 ]] || return 0
    local self_src
    self_src=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
    if [[ "$self_src" != "$SELF_BIN" ]]; then
        if [[ $DRY_RUN -eq 1 ]]; then
            log "[dry-run] install -D -m 0755 $self_src $SELF_BIN"
        else
            install -D -m 0755 "$self_src" "$SELF_BIN"
        fi
    fi

    local qdisc_arg=""
    if [[ $PRESERVE_QDISC -eq 1 && ! -f "$PRESERVE_QDISC_FLAG" ]]; then
        qdisc_arg=" --preserve-qdisc"
    fi

    local service_body timer_body ifup_body
    service_body=$(cat <<EOF
${MARKER}
[Unit]
Description=Actions-bbr-v3 hardware-adaptive network baseline reconcile
After=network-online.target systemd-networkd.service networking.service
Wants=network-online.target
Before=skyline-speeder-enable.service

[Service]
Type=oneshot
ExecStart=${SELF_BIN} reconcile --wait-boot --initcwnd ${INITCWND} --initrwnd ${INITRWND} --initcwnd6 ${INITCWND6} --initrwnd6 ${INITRWND6}${qdisc_arg}

[Install]
WantedBy=multi-user.target
EOF
)
    timer_body=$(cat <<EOF
${MARKER}
[Unit]
Description=Actions-bbr-v3 periodic drift-proof route/qdisc reconcile

[Timer]
OnBootSec=20s
OnUnitActiveSec=5min
AccuracySec=30s
Unit=xanmod-net-tune.service

[Install]
WantedBy=timers.target
EOF
)
    ifup_body=$(cat <<EOF
#!/bin/sh
${MARKER}
[ "\${IFACE:-lo}" = "lo" ] && exit 0
[ -x "${SELF_BIN}" ] || exit 0
"${SELF_BIN}" reconcile --initcwnd ${INITCWND} --initrwnd ${INITRWND} --initcwnd6 ${INITCWND6} --initrwnd6 ${INITRWND6}${qdisc_arg} >/dev/null 2>&1 || true
EOF
)

    write_managed_file "$SERVICE_UNIT" 0644 "$service_body" || return 1
    write_managed_file "$TIMER_UNIT" 0644 "$timer_body" || return 1
    if [[ -d "$IFUP_DIR" ]]; then
        write_managed_file "$IFUP_HOOK" 0755 "$ifup_body" || return 1
    fi

    if [[ $DRY_RUN -eq 0 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable xanmod-net-tune.service xanmod-net-tune.timer >/dev/null 2>&1 || true
        systemctl start xanmod-net-tune.timer >/dev/null 2>&1 || true
    fi
}

backup_state_once() {
    [[ $DRY_RUN -eq 0 ]] || return 0
    [[ -d "$BACKUP_DIR" ]] && return 0
    mkdir -p "$BACKUP_DIR"
    sysctl -a 2>/dev/null | grep -E '^(net\.core\.|net\.ipv4\.(tcp|udp|ip_local)|net\.ipv6\.(conf\.(all|default)\.|route\.))' > "$BACKUP_DIR/sysctl.before" || true
    ip -4 route show > "$BACKUP_DIR/routes4.before" 2>/dev/null || true
    ip -6 route show > "$BACKUP_DIR/routes6.before" 2>/dev/null || true
    tc qdisc show > "$BACKUP_DIR/qdisc.before" 2>/dev/null || true
}

# ── Commands ───────────────────────────────────────────────

cmd_reconcile() {
    local mem_mb cpus iface
    mem_mb=$(detect_mem_mb)
    cpus=$(detect_cpus)
    compute_tier "$mem_mb"
    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        tune_nic_iface "$iface" "$cpus"
        tune_qdisc_iface "$iface"
    done < <(detect_primary_ifaces)
    tune_default_routes
    tune_custom_routes
}

cmd_apply() {
    require_root
    local mem_mb cpus target_cc
    mem_mb=$(detect_mem_mb)
    cpus=$(detect_cpus)
    compute_tier "$mem_mb"
    target_cc=$(resolve_target_cc) || exit 1
    backup_state_once
    apply_sysctl "$mem_mb" "$target_cc" || exit 1
    cmd_reconcile
    install_persistence || exit 1
    log "done (Tier=${TIER} RAM=${mem_mb}MiB CPU=${cpus} CC=${target_cc} FQ=${FQ_LIMIT}/${FQ_FLOW_LIMIT} initcwnd=${INITCWND})"
}

cmd_status() {
    local audit_mode=${1:-0}
    local mem_mb cpus drift=0 iface qout def4 def6
    mem_mb=$(detect_mem_mb)
    cpus=$(detect_cpus)
    compute_tier "$mem_mb"

    local cc avail dq ssi thin nomets mtu ecn tfo lowat udpr rdef rmax optmax backlog ka_time ka_intvl ka_probes
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo unknown)
    dq=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)
    ssi=$(sysctl -n net.ipv4.tcp_slow_start_after_idle 2>/dev/null || echo ?)
    thin=$(sysctl -n net.ipv4.tcp_thin_linear_timeouts 2>/dev/null || echo ?)
    nomets=$(sysctl -n net.ipv4.tcp_no_metrics_save 2>/dev/null || echo ?)
    mtu=$(sysctl -n net.ipv4.tcp_mtu_probing 2>/dev/null || echo ?)
    ecn=$(sysctl -n net.ipv4.tcp_ecn 2>/dev/null || echo ?)
    tfo=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo ?)
    lowat=$(sysctl -n net.ipv4.tcp_notsent_lowat 2>/dev/null || echo ?)
    udpr=$(sysctl -n net.ipv4.udp_rmem_min 2>/dev/null || echo ?)
    rdef=$(sysctl -n net.core.rmem_default 2>/dev/null || echo ?)
    rmax=$(sysctl -n net.core.rmem_max 2>/dev/null || echo ?)
    optmax=$(sysctl -n net.core.optmem_max 2>/dev/null || echo ?)
    backlog=$(sysctl -n net.core.netdev_max_backlog 2>/dev/null || echo ?)
    ka_time=$(sysctl -n net.ipv4.tcp_keepalive_time 2>/dev/null || echo ?)
    ka_intvl=$(sysctl -n net.ipv4.tcp_keepalive_intvl 2>/dev/null || echo ?)
    ka_probes=$(sysctl -n net.ipv4.tcp_keepalive_probes 2>/dev/null || echo ?)

    printf 'Kernel: %s | RAM: %sMiB (Tier %s) | CPUs: %s\n' "$(uname -r 2>/dev/null || echo unknown)" "$mem_mb" "$TIER" "$cpus"
    printf 'CC: %s (available: %s) | default_qdisc: %s | skyline: %s\n' \
        "$cc" "$avail" "$dq" "$(skyline_active && echo active || echo inactive)"
    printf 'Buffers: rmem_def=%s rmem_max=%s optmem_max=%s udp_rmem_min=%s backlog=%s notsent_lowat=%s\n' \
        "$rdef" "$rmax" "$optmax" "$udpr" "$backlog" "$lowat"
    printf 'TCP flags: slow_start_after_idle=%s thin_linear=%s no_metrics_save=%s mtu_probing=%s ecn=%s tfo=%s keepalive=%s/%s/%s\n' \
        "$ssi" "$thin" "$nomets" "$mtu" "$ecn" "$tfo" "$ka_time" "$ka_intvl" "$ka_probes"

    [[ "$dq" == "fq" ]] || { warn "drift: default_qdisc=$dq (expected fq)"; drift=1; }
    [[ "$ssi" == "0" ]] || { warn "drift: tcp_slow_start_after_idle=$ssi (expected 0)"; drift=1; }
    [[ "$thin" == "1" ]] || { warn "drift: tcp_thin_linear_timeouts=$thin (expected 1)"; drift=1; }
    [[ "$nomets" == "1" ]] || { warn "drift: tcp_no_metrics_save=$nomets (expected 1)"; drift=1; }
    [[ "$mtu" == "1" ]] || { warn "drift: tcp_mtu_probing=$mtu (expected 1)"; drift=1; }
    [[ "$udpr" =~ ^[0-9]+$ && "$udpr" -ge 16384 ]] || { warn "drift: udp_rmem_min=$udpr (expected >=16384)"; drift=1; }
    [[ "$optmax" =~ ^[0-9]+$ && "$optmax" -ge 131072 ]] || { warn "drift: optmem_max=$optmax (expected >=131072)"; drift=1; }
    [[ "$ka_time" =~ ^[0-9]+$ && "$ka_time" -ge 60 && "$ka_time" -le 600 ]] || { warn "drift: tcp_keepalive_time=$ka_time (expected 60..600)"; drift=1; }
    if (( mem_mb <= 600 )) && [[ "$rdef" =~ ^[0-9]+$ ]] && (( rdef > 2097152 )); then
        warn "drift: rmem_default=$rdef exceeds tier limit for ${mem_mb}MiB RAM"
        drift=1
    fi

    while IFS= read -r iface; do
        [[ -n "$iface" ]] || continue
        local rxqs rps0 qout_full qsummary q qmask rps_missing=0
        rxqs=$(find "/sys/class/net/$iface/queues" -maxdepth 1 -type d -name 'rx-*' 2>/dev/null | wc -l | tr -d ' ')
        rps0=$(cat "/sys/class/net/$iface/queues/rx-0/rps_cpus" 2>/dev/null || echo n/a)
        qout_full=$(tc qdisc show dev "$iface" 2>/dev/null || true)
        qsummary=$(printf '%s\n' "$qout_full" | head -n 3 | tr '\n' ';')
        printf 'NIC %s: rxq=%s rps0=%s qdisc=%s\n' "$iface" "${rxqs:-?}" "$rps0" "$qsummary"
        if (( cpus > ${rxqs:-1} && ${rxqs:-0} > 0 )); then
            for q in "/sys/class/net/$iface"/queues/rx-*; do
                [[ -r "$q/rps_cpus" ]] || continue
                qmask=$(tr -d '0,\n' < "$q/rps_cpus" 2>/dev/null || true)
                if [[ -z "$qmask" ]]; then
                    rps_missing=1
                    break
                fi
            done
            if [[ $rps_missing -eq 1 ]]; then
                warn "drift: $iface has ${cpus} CPUs but ${rxqs} RX queue(s) with RPS disabled"
                drift=1
            fi
        fi
        if [[ $PRESERVE_QDISC -eq 1 || -f "$PRESERVE_QDISC_FLAG" ]]; then
            printf '  (qdisc preserved on %s via preserve-qdisc)\n' "$iface"
        elif grep -qE '^qdisc mq ' <<< "$qout_full"; then
            local mq_handle child_lines child_bad=0 child_cnt=0 cline
            mq_handle=$(awk '/^qdisc mq /{print $3; exit}' <<< "$qout_full")
            if [[ "$mq_handle" == "0:" ]]; then
                warn "drift: $iface still has unaddressable mq 0: root"
                drift=1
            else
                child_lines=$(awk -v h="$mq_handle" '$1=="qdisc" && $4=="parent" && index($5, h)==1 {print}' <<< "$qout_full")
                while IFS= read -r cline; do
                    [[ -n "$cline" ]] || continue
                    child_cnt=$((child_cnt + 1))
                    if ! grep -qE "^qdisc fq .*flow_limit [0-9]{4,}p" <<< "$cline"; then
                        child_bad=1
                    fi
                done <<< "$child_lines"
                if (( child_cnt == 0 || child_bad == 1 )); then
                    warn "drift: $iface mq child queue(s) fq flow_limit mismatch"
                    drift=1
                fi
            fi
        elif ! grep -qE "^qdisc fq .* root .*flow_limit [0-9]{4,}p" <<< "$qout_full"; then
            warn "drift: $iface qdisc fq flow_limit mismatch (${qsummary})"
            drift=1
        fi
    done < <(detect_primary_ifaces)

    local rline
    def4=$(ip -4 route show default 2>/dev/null || true)
    def6=$(ip -6 route show default 2>/dev/null || true)
    printf 'Route4: %s\n' "${def4:-none}"
    printf 'Route6: %s\n' "${def6:-none}"
    while IFS= read -r rline; do
        [[ -n "$rline" ]] || continue
        [[ "$rline" =~ ^[[:space:]]*nexthop[[:space:]] ]] && continue
        grep -qE '(^| )linkdown( |$)' <<< "$rline" && continue
        grep -qE '(^| )(via|dev|nhid) ' <<< "$rline" || continue
        if ! grep -qE "(^| )initcwnd (lock )?${INITCWND}( |$)" <<< "$rline" || \
           ! grep -qE "(^| )initrwnd (lock )?${INITRWND}( |$)" <<< "$rline"; then
            warn "drift: IPv4 default route missing initcwnd ${INITCWND}/initrwnd ${INITRWND}: $rline"
            drift=1
        fi
    done <<< "$def4"
    while IFS= read -r rline; do
        [[ -n "$rline" ]] || continue
        [[ "$rline" =~ ^[[:space:]]*nexthop[[:space:]] ]] && continue
        grep -qE '(^| )linkdown( |$)' <<< "$rline" && continue
        grep -qE '(^| )(via|dev|nhid) ' <<< "$rline" || continue
        if ! grep -qE "(^| )initcwnd (lock )?${INITCWND6}( |$)" <<< "$rline" || \
           ! grep -qE "(^| )initrwnd (lock )?${INITRWND6}( |$)" <<< "$rline"; then
            warn "drift: IPv6 default route missing initcwnd ${INITCWND6}/initrwnd ${INITRWND6}: $rline"
            drift=1
        fi
    done <<< "$def6"

    if [[ -f "$ROUTES_CONF" ]]; then
        local cline target rest cfam cur_route norm_rest attr val
        while IFS= read -r cline; do
            cline=${cline%%#*}
            cline=$(awk '{$1=$1; print}' <<< "$cline")
            [[ -n "$cline" ]] || continue
            read -r target rest <<< "$cline"
            [[ -n "$target" && -n "$rest" ]] || continue
            [[ "$target" == *:* ]] && cfam="-6" || cfam="-4"
            cur_route=$(ip "$cfam" route show "$target" 2>/dev/null || true)
            if [[ -z "$cur_route" ]]; then
                warn "drift: custom route missing in FIB: $target"
                drift=1
                continue
            fi
            norm_rest=$(sed -E 's/(congctl|initcwnd|initrwnd|rto_min) lock /\1 /g' <<< "$rest")
            for attr in congctl initcwnd initrwnd rto_min; do
                val=$(awk -v k="$attr" '{for(i=1;i<=NF;i++) if($i==k && (i+1)<=NF) {print $(i+1); exit}}' <<< "$norm_rest")
                if [[ -n "$val" ]] && ! awk -v k="$attr" -v v="$val" '
                    {
                        for (i = 1; i <= NF; i++) {
                            if ($i == k) {
                                if ((i + 1) <= NF && $(i + 1) == "lock" && (i + 2) <= NF && $(i + 2) == v) found = 1
                                else if ((i + 1) <= NF && $(i + 1) == v) found = 1
                            }
                        }
                    }
                    END { exit(found ? 0 : 1) }
                ' <<< "$cur_route"; then
                    warn "drift: custom route ${target} attribute mismatch (${attr} ${val})"
                    drift=1
                fi
            done
        done < "$ROUTES_CONF"
    fi

    if [[ $audit_mode -eq 1 && $drift -ne 0 ]]; then
        return 2
    fi
    return 0
}

rollback_default_routes() {
    local fam routes line cleaned
    for fam in -4 -6; do
        routes=$(ip "$fam" route show default 2>/dev/null || true)
        while IFS= read -r line; do
            [[ -n "$line" ]] || continue
            [[ "$line" =~ ^[[:space:]]*nexthop[[:space:]] ]] && continue
            grep -qE '(^| )linkdown( |$)' <<< "$line" && continue
            grep -qE '(^| )(via|dev|nhid) ' <<< "$line" || continue
            grep -qE '(^| )(initcwnd|initrwnd) ' <<< "$line" || continue
            cleaned=$(clean_route_spec <<< "$line")
            [[ -n "$cleaned" ]] || continue
            if [[ $DRY_RUN -eq 1 ]]; then
                log "[dry-run] ip $fam route replace $cleaned"
            else
                # shellcheck disable=SC2086
                ip "$fam" route replace $cleaned 2>/dev/null || \
                    warn "could not restore IP${fam#-} default route: $cleaned"
            fi
        done <<< "$routes"
    done
}

cmd_rollback() {
    require_root
    local target removed_unit=0
    for target in "$SYSCTL_CONF" "$SERVICE_UNIT" "$TIMER_UNIT" "$IFUP_HOOK"; do
        is_managed_or_absent "$target" || exit 1
    done
    rollback_default_routes
    if [[ -e "$TIMER_UNIT" || -e "$SERVICE_UNIT" ]] && command -v systemctl >/dev/null 2>&1; then
        if [[ $DRY_RUN -eq 1 ]]; then
            log "[dry-run] systemctl disable --now xanmod-net-tune.timer xanmod-net-tune.service"
        else
            systemctl disable --now xanmod-net-tune.timer xanmod-net-tune.service >/dev/null 2>&1 || true
            removed_unit=1
        fi
    fi
    for target in "$SYSCTL_CONF" "$SERVICE_UNIT" "$TIMER_UNIT" "$IFUP_HOOK"; do
        if [[ -e "$target" ]]; then
            if [[ $DRY_RUN -eq 1 ]]; then
                log "[dry-run] rm -f $target"
            else
                rm -f -- "$target"
            fi
        fi
    done
    if [[ $DRY_RUN -eq 0 ]]; then
        [[ $removed_unit -eq 1 ]] && systemctl daemon-reload 2>/dev/null || true
        sysctl --system >/dev/null 2>&1 || true
    fi
    log "rolled back Actions-bbr-v3 net-baseline (default route windows cleared; reboot clears remaining runtime qdisc/kernel defaults; backups under $BACKUP_DIR)"
}

load_config_file() {
    [[ -f "$CONFIG_FILE" ]] || return 0
    local raw line key val
    while IFS= read -r raw || [[ -n "$raw" ]]; do
        line=${raw%%#*}
        line=$(awk '{$1=$1; print}' <<< "$line")
        [[ -n "$line" ]] || continue
        [[ "$line" == *=* ]] || continue
        key=${line%%=*}
        val=${line#*=}
        key=$(awk '{$1=$1; print}' <<< "$key")
        val=$(awk '{$1=$1; print}' <<< "$val")
        if [[ "$val" =~ ^\".*\"$ || "$val" =~ ^\'.*\'$ ]]; then
            val=${val:1:${#val}-2}
        fi
        case "$key" in
            INITCWND) INITCWND="$val" ;;
            INITRWND) INITRWND="$val" ;;
            INITCWND6) INITCWND6="$val" ;;
            INITRWND6) INITRWND6="$val" ;;
            FORCE_CC) FORCE_CC="$val" ;;
            PRESERVE_CC)
                case "$val" in
                    1|true|yes) PRESERVE_CC=1 ;;
                    0|false|no) PRESERVE_CC=0 ;;
                esac
                ;;
            PRESERVE_QDISC)
                case "$val" in
                    1|true|yes) PRESERVE_QDISC=1 ;;
                    0|false|no) PRESERVE_QDISC=0 ;;
                esac
                ;;
        esac
    done < "$CONFIG_FILE"
}

# ── Argument Parsing ───────────────────────────────────────

ACTION="${1:-}"
[[ -n "$ACTION" ]] || { usage; exit 2; }
case "$ACTION" in
    -h|--help) usage; exit 0 ;;
    apply|reconcile|status|audit|rollback) shift ;;
    *) err "unknown command: $ACTION"; usage >&2; exit 2 ;;
esac

load_config_file

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --no-persist) NO_PERSIST=1 ;;
        --preserve-cc) PRESERVE_CC=1 ;;
        --force-cc) [[ $# -ge 2 ]] || { err "--force-cc needs a value"; exit 2; }; FORCE_CC="$2"; shift ;;
        --preserve-qdisc) PRESERVE_QDISC=1 ;;
        --wait-boot) WAIT_BOOT=1 ;;
        --initcwnd) [[ $# -ge 2 ]] || { err "--initcwnd needs a value"; exit 2; }; INITCWND="$2"; shift ;;
        --initrwnd) [[ $# -ge 2 ]] || { err "--initrwnd needs a value"; exit 2; }; INITRWND="$2"; shift ;;
        --initcwnd6) [[ $# -ge 2 ]] || { err "--initcwnd6 needs a value"; exit 2; }; INITCWND6="$2"; shift ;;
        --initrwnd6) [[ $# -ge 2 ]] || { err "--initrwnd6 needs a value"; exit 2; }; INITRWND6="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) err "unknown option: $1"; exit 2 ;;
    esac
    shift
done

INITCWND6=${INITCWND6:-$INITCWND}
INITRWND6=${INITRWND6:-$INITRWND}

for _opt_pair in "initcwnd:${INITCWND}" "initrwnd:${INITRWND}" "initcwnd6:${INITCWND6}" "initrwnd6:${INITRWND6}"; do
    _opt_name=${_opt_pair%%:*}
    _opt_val=${_opt_pair#*:}
    if ! [[ "$_opt_val" =~ ^[0-9]+$ && "$_opt_val" -ge 10 && "$_opt_val" -le 64 ]]; then
        err "invalid --${_opt_name}: $_opt_val (expected 10-64)"
        exit 2
    fi
done

case "$ACTION" in
    apply)     cmd_apply ;;
    reconcile) cmd_reconcile ;;
    status)    cmd_status 0 ;;
    audit)     cmd_status 1 ;;
    rollback)  cmd_rollback ;;
esac

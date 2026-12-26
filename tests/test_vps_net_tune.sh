#!/usr/bin/env bash
set -euo pipefail

# Isolated unit tests for scripts/vps-net-tune.sh using mocked system commands.
ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT_DIR/scripts/vps-net-tune.sh"
TEST_DIR=$(mktemp -d)
trap 'rm -rf -- "$TEST_DIR"' EXIT

mkdir -p "$TEST_DIR/bin" "$TEST_DIR/sysctl.d" "$TEST_DIR/config" "$TEST_DIR/state" "$TEST_DIR/systemd" "$TEST_DIR/ifup"

cat > "$TEST_DIR/bin/mock" <<'MOCK'
#!/usr/bin/env bash
set -uo pipefail
cmd=${0##*/}
case "$cmd" in
    uname) echo "7.3.8-xanmod1" ;;
    ip)
        if [[ "${1:-}" == "-4" && "${2:-}" == "route" && "${3:-}" == "show" && "${4:-}" == "default" ]]; then
            printf '%s\n' "${MOCK_DEF4:-default via 192.0.2.1 dev eth0 proto static}"
            exit 0
        fi
        if [[ "${1:-}" == "-6" && "${2:-}" == "route" && "${3:-}" == "show" && "${4:-}" == "default" ]]; then
            [[ -n "${MOCK_DEF6:-}" ]] && printf '%s\n' "$MOCK_DEF6"
            exit 0
        fi
        if [[ "${2:-}" == "nexthop" && "${3:-}" == "get" && "${4:-}" == "id" ]]; then
            if [[ -n "${MOCK_NH_MAP:-}" ]]; then
                awk -v id="${5:-}" '$1=="id" && $2==id {print}' <<< "$MOCK_NH_MAP"
            elif [[ -n "${MOCK_NH_SPEC:-}" ]]; then
                printf '%s\n' "$MOCK_NH_SPEC"
            fi
            exit 0
        fi
        if [[ "${2:-}" == "route" && "${3:-}" == "show" && -n "${4:-}" ]]; then
            if [[ -n "${MOCK_FIB_CUSTOM_OUT:-}" ]]; then
                printf '%s\n' "$MOCK_FIB_CUSTOM_OUT"
            elif [[ "${MOCK_FIB_HAS_CUSTOM:-1}" == "1" ]]; then
                printf '%s via 192.0.2.1 dev eth0\n' "$4"
            fi
            exit 0
        fi
        printf 'ip %s\n' "$*" >> "$MOCK_LOG"
        exit 0
        ;;
    tc)
        if [[ "${1:-}" == "qdisc" && "${2:-}" == "show" ]]; then
            if [[ -f "$TEST_DIR/mq_handle_1" ]]; then
                printf 'qdisc mq 1: root\nqdisc fq 0: parent 1:1 limit 10000p flow_limit 100p\nqdisc fq 0: parent 1:2 limit 10000p flow_limit 100p\n'
            else
                printf '%s\n' "${MOCK_QDISC:-qdisc fq 0: root refcnt 2 limit 10000p flow_limit 100p}"
            fi
            exit 0
        fi
        if [[ "$*" == *"root handle 1: mq"* ]]; then
            : > "$TEST_DIR/mq_handle_1"
        fi
        printf 'tc %s\n' "$*" >> "$MOCK_LOG"
        exit 0
        ;;
    sysctl)
        case "${1:-}" in
            -n)
                case "${2:-}" in
                    net.ipv4.tcp_congestion_control) echo "${MOCK_CC:-bbr}" ;;
                    net.ipv4.tcp_available_congestion_control) echo "${MOCK_AVAIL:-reno cubic bbr}" ;;
                    net.core.default_qdisc) echo "${MOCK_DQ:-fq}" ;;
                    net.ipv4.tcp_slow_start_after_idle) echo "${MOCK_SSI:-0}" ;;
                    net.ipv4.tcp_thin_linear_timeouts) echo "${MOCK_THIN:-1}" ;;
                    net.ipv4.tcp_no_metrics_save) echo "${MOCK_NMS:-1}" ;;
                    net.ipv4.tcp_mtu_probing) echo "${MOCK_MTU:-1}" ;;
                    net.ipv4.udp_rmem_min) echo "${MOCK_UDPR:-16384}" ;;
                    net.core.rmem_default) echo "${MOCK_RDEF:-524288}" ;;
                    net.ipv4.tcp_keepalive_time) echo "${MOCK_KA_TIME:-300}" ;;
                    net.ipv4.tcp_keepalive_intvl) echo "${MOCK_KA_INTVL:-15}" ;;
                    net.ipv4.tcp_keepalive_probes) echo "${MOCK_KA_PROBES:-5}" ;;
                    net.core.optmem_max) echo "${MOCK_OPTMAX:-131072}" ;;
                    *) echo "0" ;;
                esac
                ;;
            -a)
                printf 'net.core.default_qdisc = fq\n'
                printf 'net.ipv6.conf.all.accept_ra = 2\n'
                ;;
            *) printf 'sysctl %s\n' "$*" >> "$MOCK_LOG" ;;
        esac
        exit 0
        ;;
    systemctl)
        if [[ "${1:-}" == "is-active" ]]; then
            [[ "${MOCK_SKYLINE:-0}" == "1" ]] && exit 0
            exit 3
        fi
        printf 'systemctl %s\n' "$*" >> "$MOCK_LOG"
        exit 0
        ;;
    ethtool) exit 0 ;;
esac
MOCK

for c in uname ip tc sysctl systemctl ethtool; do
    cp "$TEST_DIR/bin/mock" "$TEST_DIR/bin/$c"
    chmod +x "$TEST_DIR/bin/$c"
done

export TEST_DIR
export PATH="$TEST_DIR/bin:$PATH"
export MOCK_LOG="$TEST_DIR/mock.log"
export XANMOD_NET_ALLOW_NONROOT=1
export XANMOD_NET_SYSCTL_DIR="$TEST_DIR/sysctl.d"
export XANMOD_NET_SYSCTL_CONF="$TEST_DIR/sysctl.d/99-z-xanmod-net-baseline.conf"
export XANMOD_NET_CONFIG_DIR="$TEST_DIR/config"
export XANMOD_NET_STATE_DIR="$TEST_DIR/state"
export XANMOD_NET_SYSTEMD_DIR="$TEST_DIR/systemd"
export XANMOD_NET_IFUP_DIR="$TEST_DIR/ifup"
export XANMOD_NET_BIN="$TEST_DIR/xanmod-net-tune"

reset_case() {
    : > "$MOCK_LOG"
    rm -rf "$TEST_DIR/sysctl.d/"* "$TEST_DIR/config/"* "$TEST_DIR/state/"* "$TEST_DIR/systemd/"* "$TEST_DIR/ifup/"* "$TEST_DIR/xanmod-net-tune" "$TEST_DIR/mq_handle_1"
    unset MOCK_DEF4 MOCK_DEF6 MOCK_NH_SPEC MOCK_NH_MAP MOCK_QDISC MOCK_CC MOCK_AVAIL MOCK_DQ MOCK_SKYLINE MOCK_FIB_HAS_CUSTOM MOCK_FIB_CUSTOM_OUT MOCK_SSI MOCK_THIN MOCK_NMS MOCK_MTU MOCK_UDPR MOCK_RDEF MOCK_KA_TIME MOCK_KA_INTVL MOCK_KA_PROBES MOCK_OPTMAX XANMOD_NET_MEM_MB XANMOD_NET_CPUS
}

assert_in() { grep -Fq -- "$1" "$2" || { echo "FAIL: missing '$1' in $2" >&2; cat "$2" >&2; exit 1; }; }
assert_not_in() { if grep -Fq -- "$1" "$2"; then echo "FAIL: unexpected '$1' in $2" >&2; cat "$2" >&2; exit 1; fi; }

# 1. Tier S (460 MiB RAM): safe 512K default buffers, 16M max, 256K notsent_lowat, FQ 16384/2048
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
bash "$SCRIPT" apply >/dev/null
assert_in "Tier S" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.core.rmem_default = 524288" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.core.rmem_max = 16777216" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.ipv4.tcp_notsent_lowat = 262144" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.core.optmem_max = 131072" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.ipv4.tcp_keepalive_time = 300" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.ipv4.tcp_keepalive_intvl = 15" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.ipv4.tcp_keepalive_probes = 5" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.ipv4.udp_rmem_min = 16384" "$XANMOD_NET_SYSCTL_CONF"
assert_in "net.ipv4.tcp_congestion_control = bbr" "$XANMOD_NET_SYSCTL_CONF"
assert_in "tc qdisc replace dev eth0 root fq limit 16384 flow_limit 2048" "$MOCK_LOG"
assert_in "ip -4 route replace default via 192.0.2.1 dev eth0 proto static initcwnd 32 initrwnd 32" "$MOCK_LOG"
assert_in "systemctl enable xanmod-net-tune.service xanmod-net-tune.timer" "$MOCK_LOG"

# 2. Skyline active: MUST preserve CC (must NOT write tcp_congestion_control)
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1 MOCK_SKYLINE=1 MOCK_CC=skyline_cc
bash "$SCRIPT" apply >/dev/null
assert_in "Tier M" "$XANMOD_NET_SYSCTL_CONF"
assert_in "Congestion control preserved (skyline(skyline_cc))" "$XANMOD_NET_SYSCTL_CONF"
assert_not_in "net.ipv4.tcp_congestion_control =" "$XANMOD_NET_SYSCTL_CONF"

# 3. User-pinned reno in another sysctl.d file (like Gomami HK): MUST preserve reno
reset_case
export XANMOD_NET_MEM_MB=3881 XANMOD_NET_CPUS=2 MOCK_CC=reno
printf 'net.ipv4.tcp_congestion_control = reno\n' > "$TEST_DIR/sysctl.d/99-custom.conf"
export MOCK_QDISC=$'qdisc mq 0: root\nqdisc fq 0: parent :1 limit 10000p flow_limit 100p\nqdisc fq 0: parent :2 limit 10000p flow_limit 100p'
bash "$SCRIPT" apply >/dev/null
assert_in "Tier XL" "$XANMOD_NET_SYSCTL_CONF"
assert_in "Congestion control preserved (pinned(reno))" "$XANMOD_NET_SYSCTL_CONF"
assert_not_in "net.ipv4.tcp_congestion_control =" "$XANMOD_NET_SYSCTL_CONF"
# Must assign explicit handle 1: to default mq 0:, then tune child 1:1 and 1:2!
assert_in "tc qdisc replace dev eth0 root handle 1: mq" "$MOCK_LOG"
assert_in "tc qdisc replace dev eth0 parent 1:1 fq limit 40960 flow_limit 8192" "$MOCK_LOG"
assert_in "tc qdisc replace dev eth0 parent 1:2 fq limit 40960 flow_limit 8192" "$MOCK_LOG"
assert_not_in "tc qdisc replace dev eth0 root fq" "$MOCK_LOG"

# 4. Legacy HTB qdisc replacement & IPv6 RA nhid in-place replacement (NO duplicate route) + custom routes.conf
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
export MOCK_QDISC=$'qdisc htb 1: root refcnt 2 r2q 10 default 0x10\nqdisc fq 10: parent 1:10 maxrate 1035Mbit'
export MOCK_DEF6="default nhid 2539942715 via fe80::1 dev eth0 proto ra metric 1024 expires 955sec hoplimit 64 pref medium"
cat > "$TEST_DIR/config/routes.conf" <<'EOF'
# Custom route
154.40.61.32/32 congctl bbr initcwnd 32 initrwnd 32 rto_min 50ms
EOF
bash "$SCRIPT" apply >/dev/null
assert_in "tc qdisc del dev eth0 root" "$MOCK_LOG"
assert_in "tc qdisc replace dev eth0 root fq limit 16384 flow_limit 2048" "$MOCK_LOG"
# Must KEEP nhid and drop via/dev/expires/hoplimit so Linux replaces in-place instead of duplicating!
assert_in "ip -6 route replace default nhid 2539942715 proto ra metric 1024 pref medium initcwnd 32 initrwnd 32" "$MOCK_LOG"
assert_not_in "ip -6 route replace default via fe80::1" "$MOCK_LOG"
assert_in "ip -4 route replace 154.40.61.32/32 via 192.0.2.1 dev eth0 congctl bbr initcwnd 32 initrwnd 32 rto_min 50ms" "$MOCK_LOG"

# 5. Rollback removes only managed files and preserves user files
printf '# user file\n' > "$TEST_DIR/sysctl.d/99-user.conf"
bash "$SCRIPT" rollback >/dev/null
[[ ! -e "$XANMOD_NET_SYSCTL_CONF" ]] || { echo "FAIL: sysctl conf not removed" >&2; exit 1; }
[[ ! -e "$TEST_DIR/systemd/xanmod-net-tune.service" ]] || { echo "FAIL: service not removed" >&2; exit 1; }
[[ ! -e "$TEST_DIR/systemd/xanmod-net-tune.timer" ]] || { echo "FAIL: timer not removed" >&2; exit 1; }
[[ -f "$TEST_DIR/sysctl.d/99-user.conf" ]] || { echo "FAIL: user file touched" >&2; exit 1; }

# 6. Refuse to overwrite unmanaged file at SYSCTL_CONF
reset_case
printf '# not managed\n' > "$XANMOD_NET_SYSCTL_CONF"
if bash "$SCRIPT" apply >/dev/null 2>&1; then
    echo "FAIL: should refuse unmanaged sysctl file" >&2
    exit 1
fi

# 7. Locked initcwnd/initrwnd tokens + ECMP multipath safety + dev-only default route
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
export MOCK_DEF4=$'default dev wg0 scope link initcwnd lock 10\ndefault proto static\n\tnexthop via 192.0.2.1 dev eth0 weight 1'
cat > "$TEST_DIR/config/routes.conf" <<'EOF'
198.51.100.10/32 congctl bbr initcwnd 32
EOF
bash "$SCRIPT" reconcile >/dev/null
# Must strip both `lock` and `10` (no stray `10`), skip ECMP header, and support dev-only custom route
assert_in "ip -4 route replace default dev wg0 scope link initcwnd 32 initrwnd 32" "$MOCK_LOG"
assert_not_in "10 initcwnd" "$MOCK_LOG"
assert_not_in "default proto static initcwnd" "$MOCK_LOG"
assert_in "ip -4 route replace 198.51.100.10/32 dev wg0 congctl bbr initcwnd 32" "$MOCK_LOG"

# 8. Audit respects preserve-qdisc (must NOT false-fail on custom non-fq qdisc)
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
export MOCK_QDISC="qdisc cake 8001: root bandwidth 500Mbit"
export MOCK_DEF4="default via 192.0.2.1 dev eth0 initcwnd 32 initrwnd 32"
: > "$TEST_DIR/config/preserve-qdisc"
bash "$SCRIPT" audit >/dev/null

# 9. Audit catches multi-queue mq child drift beyond line 3 (clsact + 4 queues where queue 4 drifted to 100p)
reset_case
export XANMOD_NET_MEM_MB=3881 XANMOD_NET_CPUS=2
export MOCK_DEF4="default via 192.0.2.1 dev eth0 initcwnd 32 initrwnd 32"
export MOCK_QDISC=$'qdisc clsact ffff: parent ffff:fff1\nqdisc mq 1: root\nqdisc fq 8001: parent 1:1 limit 40960p flow_limit 8192p\nqdisc fq 8002: parent 1:2 limit 40960p flow_limit 8192p\nqdisc fq 8003: parent 1:3 limit 40960p flow_limit 8192p\nqdisc fq 8004: parent 1:4 limit 10000p flow_limit 100p'
if bash "$SCRIPT" audit >/dev/null 2>&1; then
    echo "FAIL: audit missed mq child 1:4 flow_limit 100p drift" >&2
    exit 1
fi

# 10. Audit catches duplicate IPv6 route lacking initcwnd and missing routes.conf entry in FIB
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
export MOCK_QDISC="qdisc fq 8001: root refcnt 2 limit 16384p flow_limit 2048p"
export MOCK_DEF4="default via 192.0.2.1 dev eth0 initcwnd 32 initrwnd 32"
export MOCK_DEF6=$'default via fe80::1 dev eth0 proto ra metric 1024 initcwnd 32 initrwnd 32\ndefault nhid 99 via fe80::1 dev eth0 proto ra metric 1024'
if bash "$SCRIPT" audit >/dev/null 2>&1; then
    echo "FAIL: audit missed second IPv6 default route lacking initcwnd" >&2
    exit 1
fi
export MOCK_DEF6="default nhid 99 via fe80::1 dev eth0 proto ra metric 1024 initcwnd 32 initrwnd 32"
printf '154.40.61.32/32 congctl bbr initcwnd 32\n' > "$TEST_DIR/config/routes.conf"
export MOCK_FIB_HAS_CUSTOM=0
if bash "$SCRIPT" audit >/dev/null 2>&1; then
    echo "FAIL: audit missed missing custom route in FIB" >&2
    exit 1
fi

# 11. Pure nhid default route + linkdown backup route skipped in iface & custom route detection
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
export MOCK_DEF4=$'default via 203.0.113.1 dev eth9 linkdown\ndefault nhid 12 proto static'
export MOCK_DEF6='default nhid 13 proto ra'
export MOCK_NH_MAP=$'id 12 via 192.0.2.1 dev eth0\nid 13 via fe80::1 dev eth6'
cat > "$TEST_DIR/config/routes.conf" <<'EOF'
198.51.100.20/32 congctl bbr initcwnd 32
2001:db8::1/128 congctl bbr initcwnd 20
EOF
bash "$SCRIPT" reconcile >/dev/null
assert_in "tc qdisc replace dev eth0 root fq" "$MOCK_LOG"
assert_in "tc qdisc replace dev eth6 root fq" "$MOCK_LOG"
assert_not_in "dev eth9" "$MOCK_LOG"
assert_in "ip -4 route replace 198.51.100.20/32 via 192.0.2.1 dev eth0 congctl bbr initcwnd 32" "$MOCK_LOG"
assert_in "ip -6 route replace 2001:db8::1/128 via fe80::1 dev eth6 congctl bbr initcwnd 20" "$MOCK_LOG"
assert_in "ip -4 route replace default nhid 12 proto static initcwnd 32 initrwnd 32" "$MOCK_LOG"
assert_in "ip -6 route replace default nhid 13 proto ra initcwnd 32 initrwnd 32" "$MOCK_LOG"

# 12. Config file + separate --initcwnd6/--initrwnd6 + OnBootSec=20s + IPv6 sysctl backup
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
export MOCK_DEF4='default via 192.0.2.1 dev eth0 proto static'
export MOCK_DEF6='default via fe80::1 dev eth0 proto ra'
cat > "$TEST_DIR/config/config" <<'EOF'
INITCWND=24
INITRWND=24
INITCWND6=20
INITRWND6=20
EOF
bash "$SCRIPT" apply --initcwnd6 16 >/dev/null
assert_in "ip -4 route replace default via 192.0.2.1 dev eth0 proto static initcwnd 24 initrwnd 24" "$MOCK_LOG"
assert_in "ip -6 route replace default via fe80::1 dev eth0 proto ra initcwnd 16 initrwnd 20" "$MOCK_LOG"
assert_in "OnBootSec=20s" "$XANMOD_NET_SYSTEMD_DIR/xanmod-net-tune.timer"
assert_in "--initcwnd 24 --initrwnd 24 --initcwnd6 16 --initrwnd6 20" "$XANMOD_NET_SYSTEMD_DIR/xanmod-net-tune.service"
assert_in "--initcwnd 24 --initrwnd 24 --initcwnd6 16 --initrwnd6 20" "$XANMOD_NET_IFUP_DIR/99-xanmod-net-tune"
assert_in "net.ipv6.conf.all.accept_ra = 2" "$XANMOD_NET_STATE_DIR/net-baseline-backup/sysctl.before"
export MOCK_DEF4='default via 192.0.2.1 dev eth0 proto static initcwnd 24 initrwnd 24'
export MOCK_DEF6='default via fe80::1 dev eth0 proto ra initcwnd 16 initrwnd 20'
export MOCK_QDISC="qdisc fq 8001: root refcnt 2 limit 20480p flow_limit 4096p"
bash "$SCRIPT" audit --initcwnd6 16 >/dev/null

# 13. Rollback strips initcwnd/initrwnd on default routes (preserving nhid) and removes managed files
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
export MOCK_DEF4='default nhid 12 proto static initcwnd 32 initrwnd 32'
export MOCK_DEF6='default via fe80::1 dev eth0 proto ra initcwnd lock 16 initrwnd 20'
bash "$SCRIPT" apply >/dev/null
: > "$MOCK_LOG"
bash "$SCRIPT" rollback >/dev/null
assert_in "ip -4 route replace default nhid 12 proto static" "$MOCK_LOG"
assert_not_in "nhid 12 proto static initcwnd" "$MOCK_LOG"
assert_in "ip -6 route replace default via fe80::1 dev eth0 proto ra" "$MOCK_LOG"
assert_not_in "proto ra initcwnd" "$MOCK_LOG"
[[ ! -e "$XANMOD_NET_SYSCTL_CONF" && ! -e "$XANMOD_NET_SYSTEMD_DIR/xanmod-net-tune.service" ]] || {
    echo "FAIL: rollback left managed files behind" >&2
    exit 1
}

# 14. Audit detects custom route attribute mismatch in routes.conf
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
export MOCK_QDISC="qdisc fq 8001: root refcnt 2 limit 16384p flow_limit 2048p"
export MOCK_DEF4='default via 192.0.2.1 dev eth0 initcwnd 32 initrwnd 32'
printf '154.40.61.32/32 congctl bbr rto_min 50ms\n' > "$TEST_DIR/config/routes.conf"
export MOCK_FIB_CUSTOM_OUT='154.40.61.32 via 192.0.2.1 dev eth0 congctl lock cubic rto_min lock 50ms'
if bash "$SCRIPT" audit >/dev/null 2>&1; then
    echo "FAIL: audit missed routes.conf congctl mismatch" >&2
    exit 1
fi

# 15. Audit catches stale default tcp_keepalive_time (7200s)
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
export MOCK_QDISC="qdisc fq 8001: root refcnt 2 limit 16384p flow_limit 2048p"
export MOCK_DEF4='default via 192.0.2.1 dev eth0 initcwnd 32 initrwnd 32'
export MOCK_KA_TIME=7200
if bash "$SCRIPT" audit >/dev/null 2>&1; then
    echo "FAIL: audit missed stale tcp_keepalive_time=7200" >&2
    exit 1
fi

# 16. Inline '#' and ';' comment stripping + LC_ALL=C precedence & /etc/sysctl.conf handling in other_sysctl_pins_non_bbr_cc()
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1 MOCK_CC=reno
printf 'net.ipv4.tcp_congestion_control = reno # pinned by host\n' > "$TEST_DIR/sysctl.d/99-custom.conf"
bash "$SCRIPT" apply >/dev/null
assert_in "Congestion control preserved (pinned(reno))" "$XANMOD_NET_SYSCTL_CONF"
assert_not_in "net.ipv4.tcp_congestion_control =" "$XANMOD_NET_SYSCTL_CONF"

reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1 MOCK_CC=reno
printf 'net.ipv4.tcp_congestion_control = cubic ; lower ASCII Z\n' > "$TEST_DIR/sysctl.d/99-Z-override.conf"
printf 'net.ipv4.tcp_congestion_control = reno ; higher ASCII a\n' > "$TEST_DIR/sysctl.d/99-a-override.conf"
printf 'net.ipv4.tcp_congestion_control = reno ; explicit 99-z last\n' > "$TEST_DIR/sysctl.d/99-z-last.conf"
test_locale="C.UTF-8"
if locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$'; then
    test_locale="en_US.UTF-8"
fi
LC_ALL="$test_locale" bash "$SCRIPT" apply >/dev/null
assert_in "Congestion control preserved (pinned(reno))" "$XANMOD_NET_SYSCTL_CONF"
assert_not_in "net.ipv4.tcp_congestion_control =" "$XANMOD_NET_SYSCTL_CONF"
rm -f "$TEST_DIR/sysctl.d/99-z-last.conf"
LC_ALL="$test_locale" bash "$SCRIPT" apply >/dev/null
assert_in "Congestion control preserved (pinned(reno))" "$XANMOD_NET_SYSCTL_CONF"
grep -Fq 'export LC_ALL=C' "$SCRIPT" || { echo "FAIL: missing export LC_ALL=C in $SCRIPT" >&2; exit 1; }
grep -Fq 'LC_ALL=C sort' "$SCRIPT" || { echo "FAIL: missing LC_ALL=C sort in $SCRIPT" >&2; exit 1; }

mkdir -p "$TEST_DIR/etc_sysctl.d"
printf 'net.ipv4.tcp_congestion_control = cubic # from sysctl.conf\n' > "$TEST_DIR/etc_sysctl.conf"
printf 'net.ipv4.tcp_congestion_control = reno ; from sysctl.d\n' > "$TEST_DIR/etc_sysctl.d/10-cc.conf"
pinned_from_etc=$(
    sed -n '/^other_sysctl_pins_non_bbr_cc()/,/^}/p' "$SCRIPT" \
        | sed -e "s|/etc/sysctl.d|$TEST_DIR/etc_sysctl.d|g" -e "s|/etc/sysctl.conf|$TEST_DIR/etc_sysctl.conf|g" \
        > "$TEST_DIR/pin_fn.sh"
    SYSCTL_DIR="$TEST_DIR/etc_sysctl.d"
    SYSCTL_CONF="$TEST_DIR/etc_sysctl.d/99-z-xanmod-net-baseline.conf"
    # shellcheck disable=SC1091
    source "$TEST_DIR/pin_fn.sh"
    other_sysctl_pins_non_bbr_cc
)
[[ "$pinned_from_etc" == "reno" ]] || { echo "FAIL: expected sysctl.d to override /etc/sysctl.conf, got '$pinned_from_etc'" >&2; exit 1; }
rm -f "$TEST_DIR/etc_sysctl.d/10-cc.conf"
pinned_conf_only=$(
    SYSCTL_DIR="$TEST_DIR/etc_sysctl.d"
    SYSCTL_CONF="$TEST_DIR/etc_sysctl.d/99-z-xanmod-net-baseline.conf"
    # shellcheck disable=SC1091
    source "$TEST_DIR/pin_fn.sh"
    other_sysctl_pins_non_bbr_cc
)
[[ "$pinned_conf_only" == "cubic" ]] || { echo "FAIL: expected /etc/sysctl.conf fallback 'cubic', got '$pinned_conf_only'" >&2; exit 1; }

# 17. tune_custom_routes() normalizes congctl/initcwnd/initrwnd/rto_min lock tokens
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
cat > "$TEST_DIR/config/routes.conf" <<'EOF'
154.40.61.33/32 congctl lock bbr initcwnd lock 32 initrwnd lock 32 rto_min lock 50ms
EOF
bash "$SCRIPT" apply >/dev/null
assert_in "ip -4 route replace 154.40.61.33/32 via 192.0.2.1 dev eth0 congctl bbr initcwnd 32 initrwnd 32 rto_min 50ms" "$MOCK_LOG"
assert_not_in "congctl lock" "$MOCK_LOG"
assert_not_in "initcwnd lock" "$MOCK_LOG"
assert_not_in "initrwnd lock" "$MOCK_LOG"
assert_not_in "rto_min lock" "$MOCK_LOG"

# 18. apply --preserve-qdisc persists --preserve-qdisc into service and if-up.d when flag file is absent
reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
export MOCK_QDISC="qdisc cake 8001: root bandwidth 500Mbit"
bash "$SCRIPT" apply --preserve-qdisc >/dev/null
assert_not_in "tc qdisc replace" "$MOCK_LOG"
assert_in "reconcile --wait-boot --initcwnd 32 --initrwnd 32 --initcwnd6 32 --initrwnd6 32 --preserve-qdisc" "$XANMOD_NET_SYSTEMD_DIR/xanmod-net-tune.service"
assert_in "reconcile --initcwnd 32 --initrwnd 32 --initcwnd6 32 --initrwnd6 32 --preserve-qdisc" "$XANMOD_NET_IFUP_DIR/99-xanmod-net-tune"

reset_case
export XANMOD_NET_MEM_MB=964 XANMOD_NET_CPUS=1
bash "$SCRIPT" apply >/dev/null
assert_not_in "--preserve-qdisc" "$XANMOD_NET_SYSTEMD_DIR/xanmod-net-tune.service"
assert_not_in "--preserve-qdisc" "$XANMOD_NET_IFUP_DIR/99-xanmod-net-tune"

# 19. audit detects optmem_max < 131072 drift and passes at 131072
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
export MOCK_QDISC="qdisc fq 8001: root refcnt 2 limit 16384p flow_limit 2048p"
export MOCK_DEF4='default via 192.0.2.1 dev eth0 initcwnd 32 initrwnd 32'
export MOCK_OPTMAX=65536
if bash "$SCRIPT" audit >"$TEST_DIR/audit.out" 2>"$TEST_DIR/audit.err"; then
    echo "FAIL: audit missed optmem_max=65536 drift" >&2
    exit 1
fi
assert_in "drift: optmem_max=65536" "$TEST_DIR/audit.err"
export MOCK_OPTMAX=131072
bash "$SCRIPT" audit >/dev/null

# 20. apply invokes sysctl --system when XANMOD_NET_RUN_SYSCTL_SYSTEM=1
reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
XANMOD_NET_RUN_SYSCTL_SYSTEM=1 bash "$SCRIPT" apply >/dev/null
assert_in "sysctl -p $XANMOD_NET_SYSCTL_CONF" "$MOCK_LOG"
assert_in "sysctl --system" "$MOCK_LOG"

reset_case
export XANMOD_NET_MEM_MB=460 XANMOD_NET_CPUS=1
bash "$SCRIPT" apply >/dev/null
assert_in "sysctl -p $XANMOD_NET_SYSCTL_CONF" "$MOCK_LOG"
assert_not_in "sysctl --system" "$MOCK_LOG"

# 21. ipv6_expected() recognizes per-interface accept_ra (1 or 2, excluding lo/all/default) when all/default are 0
reset_case
mkdir -p "$TEST_DIR/proc_ipv6/all" "$TEST_DIR/proc_ipv6/default" "$TEST_DIR/proc_ipv6/lo" "$TEST_DIR/proc_ipv6/eth0"
printf '0\n' > "$TEST_DIR/proc_ipv6/all/disable_ipv6"
printf '0\n' > "$TEST_DIR/proc_ipv6/all/accept_ra"
printf '0\n' > "$TEST_DIR/proc_ipv6/default/accept_ra"
printf '2\n' > "$TEST_DIR/proc_ipv6/lo/accept_ra"
printf '0\n' > "$TEST_DIR/proc_ipv6/eth0/accept_ra"
sed -n '/^ipv6_expected()/,/^}/p' "$SCRIPT" \
    | sed "s|/proc/sys/net/ipv6/conf|$TEST_DIR/proc_ipv6|g" \
    > "$TEST_DIR/ipv6_fn.sh"
if (
    ip() { return 0; }
    # shellcheck disable=SC1091
    source "$TEST_DIR/ipv6_fn.sh"
    ipv6_expected
); then
    echo "FAIL: ipv6_expected should ignore lo/accept_ra=2 when all/default/eth0 are 0" >&2
    exit 1
fi
printf '2\n' > "$TEST_DIR/proc_ipv6/eth0/accept_ra"
if ! (
    ip() { return 0; }
    # shellcheck disable=SC1091
    source "$TEST_DIR/ipv6_fn.sh"
    ipv6_expected
); then
    echo "FAIL: ipv6_expected failed to recognize eth0/accept_ra=2" >&2
    exit 1
fi
printf '1\n' > "$TEST_DIR/proc_ipv6/eth0/accept_ra"
if ! (
    ip() { return 0; }
    # shellcheck disable=SC1091
    source "$TEST_DIR/ipv6_fn.sh"
    ipv6_expected
); then
    echo "FAIL: ipv6_expected failed to recognize eth0/accept_ra=1" >&2
    exit 1
fi
printf '08\n' > "$TEST_DIR/proc_ipv6/eth0/accept_ra"
if (
    ip() { return 0; }
    # shellcheck disable=SC1091
    source "$TEST_DIR/ipv6_fn.sh"
    ipv6_expected
); then
    echo "FAIL: ipv6_expected should return false for eth0/accept_ra=08" >&2
    exit 1
fi
printf '01\n' > "$TEST_DIR/proc_ipv6/eth0/accept_ra"
if ! (
    ip() { return 0; }
    # shellcheck disable=SC1091
    source "$TEST_DIR/ipv6_fn.sh"
    ipv6_expected
); then
    echo "FAIL: ipv6_expected failed base-10 check for eth0/accept_ra=01" >&2
    exit 1
fi

echo "PASS: all vps-net-tune tests passed"

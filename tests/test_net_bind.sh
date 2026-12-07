#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
NET_BIND="$REPO_ROOT/core/net_bind.sh"
EXTRACT="$REPO_ROOT/core/extract_report_stats.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

assert_eq() {
    local actual="$1"
    local expected="$2"
    local label="$3"
    if [[ "$actual" != "$expected" ]]; then
        echo "FAIL [$label]"
        echo "  expected: $expected"
        echo "  actual:   $actual"
        exit 1
    fi
}

# 创建模拟 ip 命令，覆盖同网口多 IPv4、同网口双栈、跨网口 IPv6、NAT 内网地址、虚拟网卡与临时/过期 IPv6
MOCK_IP="$TMP_ROOT/mock_ip.sh"
cat > "$MOCK_IP" << 'EOF'
#!/usr/bin/env bash
case "$*" in
    "-o addr show"|"addr show")
        cat << 'OUT'
1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever
1: lo    inet6 ::1/128 scope host \       valid_lft forever preferred_lft forever
2: eth0@if9    inet 203.0.113.10/24 brd 203.0.113.255 scope global eth0\       valid_lft forever preferred_lft forever
2: eth0@if9    inet 203.0.113.11/24 brd 203.0.113.255 scope global secondary eth0\       valid_lft forever preferred_lft forever
2: eth0@if9    inet 172.31.10.5/20 scope global eth0\       valid_lft forever preferred_lft forever
2: eth0@if9    inet6 2001:db8:1::10/64 scope global dynamic mngtmpaddr \       valid_lft 86399sec preferred_lft 14399sec
2: eth0@if9    inet6 2001:db8:1::99/64 scope global temporary dynamic \       valid_lft 3600sec preferred_lft 1800sec
2: eth0@if9    inet6 2001:db8:1::dead/64 scope global deprecated \       valid_lft 3600sec preferred_lft 0sec
2: eth0@if9    inet6 fe80::1/64 scope link \       valid_lft forever preferred_lft forever
3: eth1    inet6 2001:db8:2::20/64 scope global \       valid_lft forever preferred_lft forever
4: docker0    inet 172.17.0.1/16 scope global docker0\       valid_lft forever preferred_lft forever
5: warp    inet 172.16.0.2/32 scope global warp\       valid_lft forever preferred_lft forever
6: tun0    inet 10.8.0.2/24 scope global tun0\       valid_lft forever preferred_lft forever
OUT
        ;;
    "link show dev eth0"|"link show dev eth1")
        echo "2: ${3}: <BROADCAST,MULTICAST,UP,LOWER_UP>"
        exit 0
        ;;
    "link show dev "*)
        exit 1
        ;;
    *)
        exit 1
        ;;
esac
EOF
chmod +x "$MOCK_IP"

export NET_IP_CMD="$MOCK_IP"
source "$NET_BIND"

# 1. 测试全网口全局地址枚举 (过滤虚拟网卡、link-local、temporary、deprecated，保留多 IP 与跨网口双栈)
mapfile -t ENUM_ADDRS < <(net_enumerate_local_addrs)
assert_eq "${#ENUM_ADDRS[@]}" "5" "enumerate global addr count"
assert_eq "${ENUM_ADDRS[0]}" "4|203.0.113.10|eth0" "enum addr 0"
assert_eq "${ENUM_ADDRS[1]}" "4|203.0.113.11|eth0" "enum addr 1"
assert_eq "${ENUM_ADDRS[2]}" "4|172.31.10.5|eth0" "enum addr 2 (NAT local)"
assert_eq "${ENUM_ADDRS[3]}" "6|2001:db8:1::10|eth0" "enum addr 3 (same-NIC IPv6)"
assert_eq "${ENUM_ADDRS[4]}" "6|2001:db8:2::20|eth1" "enum addr 4 (cross-NIC IPv6)"

# 2. 测试旧版单 IP 配置兼容 (含带方括号的 IPv6 BIND_IP 历史缺陷修复)
BIND_TARGETS=""
IP_PREF="6"
PUBLIC_IP="[2001:db8:1::10]"
BIND_IP="[2001:db8:1::10]"
mapfile -t LEGACY_LIST < <(net_list_targets)
assert_eq "${#LEGACY_LIST[@]}" "1" "legacy target count"
assert_eq "${LEGACY_LIST[0]}" "6|[2001:db8:1::10]|2001:db8:1::10|auto" "legacy IPv6 normalized"

net_build_curl_args "${LEGACY_LIST[0]}" "true"
assert_eq "$NET_BIND_STATUS" "ok" "legacy bracketed IPv6 bind status"
assert_eq "${NET_CURL_ARGS[*]}" "--interface 2001:db8:1::10 -6" "legacy IPv6 curl args without brackets"

# 3. 测试同网口多 IPv4 + 同网口/跨网口 IPv4+IPv6 + NAT 源绑 + dev 网口绑定
BIND_TARGETS="4|203.0.113.10|203.0.113.10|eth0,4|203.0.113.11|203.0.113.11|eth0,4|54.1.2.3|172.31.10.5|eth0,6|[2001:db8:1::10]|2001:db8:1::10|eth0,6|[2001:db8:2::20]|dev:eth1|eth1"
assert_eq "$(net_target_count)" "5" "multi target count"

mapfile -t MULTI_LIST < <(net_list_targets)
net_build_curl_args "${MULTI_LIST[0]}" "false"
assert_eq "$NET_BIND_STATUS" "ok" "multi v4 #1 status"
assert_eq "${NET_CURL_ARGS[*]}" "--interface 203.0.113.10 -4" "multi v4 #1 curl args"
HASH_V4_1="$NET_TARGET_HASH"

net_build_curl_args "${MULTI_LIST[1]}" "false"
assert_eq "$NET_BIND_STATUS" "ok" "multi v4 #2 status"
assert_eq "${NET_CURL_ARGS[*]}" "--interface 203.0.113.11 -4" "multi v4 #2 curl args"
HASH_V4_2="$NET_TARGET_HASH"

net_build_curl_args "${MULTI_LIST[2]}" "false"
assert_eq "$NET_BIND_STATUS" "ok" "NAT local source bind status"
assert_eq "${NET_CURL_ARGS[*]}" "--interface 172.31.10.5 -4" "NAT local source curl args"
assert_eq "$NET_TARGET_PUBLIC" "54.1.2.3" "NAT public ip preserved"

net_build_curl_args "${MULTI_LIST[3]}" "false"
assert_eq "$NET_BIND_STATUS" "ok" "same-NIC v6 status"
assert_eq "${NET_CURL_ARGS[*]}" "--interface 2001:db8:1::10 -6" "same-NIC v6 curl args"
HASH_V6_1="$NET_TARGET_HASH"

net_build_curl_args "${MULTI_LIST[4]}" "false"
assert_eq "$NET_BIND_STATUS" "ok" "cross-NIC dev bind status"
assert_eq "${NET_CURL_ARGS[*]}" "--interface eth1 -6" "cross-NIC dev bind curl args"
assert_eq "$NET_TARGET_LABEL" "[2001:db8:2::20]@eth1" "cross-NIC label"

# 验证不同出口的 Cookie 哈希物理隔离，互不碰撞
if [[ "$HASH_V4_1" == "$HASH_V4_2" ]] || [[ "$HASH_V4_1" == "$HASH_V6_1" ]]; then
    echo "FAIL [hash isolation]: expected distinct hashes"
    exit 1
fi

# 4. 测试前缀碰撞防护 (203.0.113.1 不应误匹配到 203.0.113.10) 与多出口严格离线拦截
if net_build_curl_args "4|203.0.113.1|203.0.113.1|eth0" "false"; then
    echo "FAIL [prefix collision / strict missing]: expected failure for offline IP 203.0.113.1"
    exit 1
fi
assert_eq "$NET_BIND_STATUS" "missing" "strict mode missing status"

# 单出口模式允许降级默认路由
net_build_curl_args "4|203.0.113.1|203.0.113.1|eth0" "true"
assert_eq "$NET_BIND_STATUS" "fallback" "single mode fallback status"
assert_eq "${NET_CURL_ARGS[*]}" "-4" "single mode fallback args"

# 5. 测试 COMM_IP 容灾弹匣组装与去重
COMM_OUT=$(net_build_comm_ip "$BIND_TARGETS" "203.0.113.10" "2001:db8:9::99")
assert_eq "$COMM_OUT" "203.0.113.10_203.0.113.11_54.1.2.3_[2001:db8:1::10]_[2001:db8:2::20]_[2001:db8:9::99]" "COMM_IP multi-target assembly"

# 6. 测试大站群游标轮转 (5 个出口, max_parallel=2, 连续 3 轮覆盖并正确回绕)
CURSOR_FILE="$TMP_ROOT/.ip_cursor"
mapfile -t W1 < <(net_select_batch_targets "$CURSOR_FILE" 2 "true")
mapfile -t W2 < <(net_select_batch_targets "$CURSOR_FILE" 2 "true")
mapfile -t W3 < <(net_select_batch_targets "$CURSOR_FILE" 2 "true")
assert_eq "${#W1[@]}" "2" "round-robin wave 1 count"
assert_eq "${W1[0]}" "${MULTI_LIST[0]}" "wave 1 item 0"
assert_eq "${W1[1]}" "${MULTI_LIST[1]}" "wave 1 item 1"
assert_eq "${W2[0]}" "${MULTI_LIST[2]}" "wave 2 item 0"
assert_eq "${W2[1]}" "${MULTI_LIST[3]}" "wave 2 item 1"
assert_eq "${W3[0]}" "${MULTI_LIST[4]}" "wave 3 item 0"
assert_eq "${W3[1]}" "${MULTI_LIST[0]}" "wave 3 wraparound item 1"

# 手动触发模式不截断，返回全部 5 个出口
mapfile -t MANUAL_ALL < <(net_select_batch_targets "$CURSOR_FILE" 2 "false")
assert_eq "${#MANUAL_ALL[@]}" "5" "manual batch returns all targets"

# 7. 测试带多出口标签的日志行与 extract_report_stats.sh 完全兼容
MULTI_LOG=$(cat << 'LOG'
[2026-12-07 10:00:00 UTC] [v4.3.6] [START] [Google ] [US] [203.0.113.10@eth0] ========== 唤醒网络模拟器 [区域: Los Angeles] ==========
[2026-12-07 10:00:04 UTC] [v4.3.6] [START] [Google ] [US] [[2001:db8:2::20]@eth1] ========== 唤醒网络模拟器 [区域: Los Angeles] ==========
[2026-12-07 10:05:10 UTC] [v4.3.6] [SCORE] [Google ] [US] [203.0.113.10@eth0] 自检结论: ✅ 目标区域达成 (Jump: US | Prem: US | Music: US)
[2026-12-07 10:05:22 UTC] [v4.3.6] [SCORE] [Google ] [US] [[2001:db8:2::20]@eth1] 自检结论: ⚠️ 区域发生漂移！目标 US，实际 (Jump: JP | Prem: JP | Music: JP)
[2026-12-07 10:20:00 UTC] [v4.3.6] [START] [Trust  ] [US] [203.0.113.10@eth0] ========== 启动区域 IP 信用净化会话 ==========
[2026-12-07 10:22:00 UTC] [v4.3.6] [SCORE] [Trust  ] [US] [203.0.113.10@eth0] 自检结论: ✅ 信用净化完成 (已成功注入 4 条无害流量)
LOG
)
STATS_OUT=$(printf '%s\n' "$MULTI_LOG" | "$EXTRACT" "2026-12-07")
assert_eq "$STATS_OUT" "2 2 1 0 1 0 1 1 1 0" "extract_report_stats compatibility with tagged multi-IP logs"

# 8. 测试多出口日报分 IP 末次快照提取 (防止 IPv4/IPv6 或前缀 IP 互相串行)
V4_SNAP=$(printf '%s\n' "$MULTI_LOG" | awk -v rd="2026-12-07" -v lbl="[203.0.113.10@eth0]" -v pub="[203.0.113.10]" '
    $5 == "[SCORE]" && substr($0, 2, 10) == rd {
        if (index($0, lbl) > 0 || index($0, pub) > 0) line = $0
    }
    END { print line }
')
V6_SNAP=$(printf '%s\n' "$MULTI_LOG" | awk -v rd="2026-12-07" -v lbl="[[2001:db8:2::20]@eth1]" -v pub="[[2001:db8:2::20]]" '
    $5 == "[SCORE]" && substr($0, 2, 10) == rd {
        if (index($0, lbl) > 0 || index($0, pub) > 0) line = $0
    }
    END { print line }
')
PREFIX_SNAP=$(printf '%s\n' "$MULTI_LOG" | awk -v rd="2026-12-07" -v lbl="[203.0.113.1@eth0]" -v pub="[203.0.113.1]" '
    $5 == "[SCORE]" && substr($0, 2, 10) == rd {
        if (index($0, lbl) > 0 || index($0, pub) > 0) line = $0
    }
    END { print line }
')
[[ "$V4_SNAP" == *"信用净化完成"* ]] || { echo "FAIL [v4 snapshot]: $V4_SNAP"; exit 1; }
[[ "$V6_SNAP" == *"区域发生漂移"* ]] || { echo "FAIL [v6 snapshot]: $V6_SNAP"; exit 1; }
assert_eq "$PREFIX_SNAP" "" "prefix IP 203.0.113.1 must not match 203.0.113.10 snapshot"

# 9. 测试 install/net_engine.sh 的配置原子更新与弹匣拼装
source "$REPO_ROOT/install/net_engine.sh"
TEST_CONF="$TMP_ROOT/config.conf"
cat > "$TEST_CONF" << 'CONF'
NODE_NAME="host-ABCD"
REGION_CODE="US"
IP_PREF="4"
PUBLIC_IP="203.0.113.10"
BIND_IP="203.0.113.10"
COMM_IP="203.0.113.10"
CONF

_ne_upsert_config_key "$TEST_CONF" "BIND_TARGETS" "4|203.0.113.10|203.0.113.10|eth0,6|[2001:db8:2::20]|2001:db8:2::20|eth1"
_ne_upsert_config_key "$TEST_CONF" "COMM_IP" "203.0.113.10_[2001:db8:2::20]"
_ne_upsert_config_key "$TEST_CONF" "MAX_PARALLEL_IPS" "4"

source "$TEST_CONF"
assert_eq "$NODE_NAME" "host-ABCD" "reconfig preserves NODE_NAME"
assert_eq "$REGION_CODE" "US" "reconfig preserves REGION_CODE"
assert_eq "$BIND_TARGETS" "4|203.0.113.10|203.0.113.10|eth0,6|[2001:db8:2::20]|2001:db8:2::20|eth1" "reconfig writes BIND_TARGETS"
assert_eq "$COMM_IP" "203.0.113.10_[2001:db8:2::20]" "reconfig updates COMM_IP"
assert_eq "$MAX_PARALLEL_IPS" "4" "reconfig writes MAX_PARALLEL_IPS"

NE_COMM=$(_ne_build_comm_ip "$BIND_TARGETS" "203.0.113.10" "2001:db8:3::30")
assert_eq "$NE_COMM" "203.0.113.10_[2001:db8:2::20]_[2001:db8:3::30]" "net_engine COMM_IP dedup & append"

echo "net_bind unit & regression tests passed!"

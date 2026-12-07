#!/bin/bash
# ==========================================================
# 模块名称: net_bind.sh
# 核心功能: 统一多 IP / IPv4+IPv6 双栈出站绑定、网卡发现与并发调度引擎
# 槽位规范: <proto>|<public_ip>|<bind_src>|<iface>
#   - proto     : 4 或 6
#   - public_ip : 公网展示/种子 IP (IPv6 自动加 [] 护盾)
#   - bind_src  : 实际绑定源 (无括号本地 IP / dev:<网卡名> / auto)
#   - iface     : 所属网口名称 (如 eth0 / eth1 / auto)
# ==========================================================

# 防止重复 source
if [ "${_IPS_NET_BIND_LOADED:-0}" == "1" ]; then
    return 0 2>/dev/null || exit 0
fi
_IPS_NET_BIND_LOADED="1"

# 可被单元测试覆盖的底层命令钩子
NET_IP_CMD="${NET_IP_CMD:-ip}"
NET_CURL_CMD="${NET_CURL_CMD:-curl}"

# --- [基础 IP 格式处理] ---

net_strip_ip() {
    printf '%s' "$1" | tr -d '[] \t\r\n'
}

net_wrap_ip() {
    local raw
    raw=$(net_strip_ip "$1")
    if [ -z "$raw" ]; then
        printf ''
    elif [[ "$raw" == *":"* ]] && [[ "$raw" != dev:* ]]; then
        printf '[%s]' "$raw"
    else
        printf '%s' "$raw"
    fi
}

net_detect_proto() {
    local val
    val=$(net_strip_ip "$1")
    if [[ "$val" == *":"* ]]; then
        printf '6'
    else
        printf '4'
    fi
}

net_is_valid_ipv4() {
    local ip
    ip=$(net_strip_ip "$1")
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local o1 o2 o3 o4
    IFS='.' read -r o1 o2 o3 o4 <<< "$ip"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
        [ "$oct" -ge 0 ] 2>/dev/null && [ "$oct" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}

net_is_valid_ipv6() {
    local ip
    ip=$(net_strip_ip "$1")
    [[ "$ip" == *":"* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]
}

net_is_virtual_iface() {
    local dev="${1%%@*}"
    [[ "$dev" =~ ^(lo|warp|wgcf|tun|tap|docker|br-|veth|virbr|cni|flannel|kube|cali|tailscale|zt|utun) ]]
}

net_is_fake_public_v4() {
    local ip
    ip=$(net_strip_ip "$1")
    [[ "$ip" =~ ^104\.28\. ]] || \
    [[ "$ip" =~ ^10\. ]] || \
    [[ "$ip" =~ ^127\. ]] || \
    [[ "$ip" =~ ^169\.254\. ]] || \
    [[ "$ip" =~ ^192\.168\. ]] || \
    [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] || \
    [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\. ]]
}

net_is_fake_public_v6() {
    local ip
    ip=$(net_strip_ip "$1")
    [[ "$ip" =~ ^([Ff][Ee]80:|::1$|[Ff][CcDd][0-9a-fA-F]{2}:) ]]
}

# --- [槽位规范化与兼容解析] ---

net_normalize_target() {
    local spec="$1"
    spec=$(printf '%s' "$spec" | tr -d '\r\n')
    [ -z "$spec" ] && return 1

    local proto="" pub="" src="" iface=""
    if [[ "$spec" == *"|"* ]]; then
        IFS='|' read -r proto pub src iface <<< "$spec"
    else
        # 兼容简写：纯 IP 或 dev:<ifname>[:4|:6]
        if [[ "$spec" == dev:* ]]; then
            local rest="${spec#dev:}"
            if [[ "$rest" == *:4 ]]; then
                proto="4"; iface="${rest%:4}"; src="dev:${iface}"; pub="dev:${iface}"
            elif [[ "$rest" == *:6 ]]; then
                proto="6"; iface="${rest%:6}"; src="dev:${iface}"; pub="dev:${iface}"
            else
                proto="${IP_PREF:-4}"; iface="$rest"; src="dev:${iface}"; pub="dev:${iface}"
            fi
        else
            local raw
            raw=$(net_strip_ip "$spec")
            proto=$(net_detect_proto "$raw")
            pub=$(net_wrap_ip "$raw")
            src="$raw"
            iface="auto"
        fi
    fi

    proto=$(printf '%s' "$proto" | tr -cd '46')
    src=$(printf '%s' "$src" | tr -d ' \t\r\n')
    iface=$(printf '%s' "$iface" | tr -d ' \t\r\n')

    # 剥离 bind_src 可能残留的方括号 (非 dev: 前缀)
    if [[ "$src" != dev:* ]] && [ "$src" != "auto" ] && [ -n "$src" ]; then
        src=$(net_strip_ip "$src")
    fi

    # 规范化 public_ip
    if [[ "$pub" != dev:* ]] && [ "$pub" != "auto" ] && [ -n "$pub" ]; then
        pub=$(net_wrap_ip "$pub")
    fi

    # 推断缺失协议栈
    if [ -z "$proto" ]; then
        if [[ "$src" != dev:* ]] && [ "$src" != "auto" ] && [ -n "$src" ]; then
            proto=$(net_detect_proto "$src")
        elif [[ "$pub" != dev:* ]] && [ "$pub" != "auto" ] && [ -n "$pub" ]; then
            proto=$(net_detect_proto "$pub")
        else
            proto="${IP_PREF:-4}"
        fi
    fi

    [ -z "$pub" ] && pub="${src:-auto}"
    [ -z "$src" ] && src="auto"
    if [ -z "$iface" ]; then
        if [[ "$src" == dev:* ]]; then
            iface="${src#dev:}"
        else
            iface="auto"
        fi
    fi

    printf '%s|%s|%s|%s\n' "$proto" "$pub" "$src" "$iface"
}

net_build_legacy_target() {
    local raw_pub raw_bind proto pub src
    raw_pub=$(net_strip_ip "${PUBLIC_IP:-}")
    raw_bind=$(net_strip_ip "${BIND_IP:-}")

    if [ -n "$raw_bind" ]; then
        proto=$(net_detect_proto "$raw_bind")
    elif [ -n "$raw_pub" ]; then
        proto=$(net_detect_proto "$raw_pub")
    else
        proto="${IP_PREF:-4}"
    fi
    [[ "$proto" != "4" && "$proto" != "6" ]] && proto="4"

    if [ -n "$raw_pub" ]; then
        pub=$(net_wrap_ip "$raw_pub")
    elif [ -n "$raw_bind" ]; then
        pub=$(net_wrap_ip "$raw_bind")
    else
        pub="auto"
    fi

    if [ -n "$raw_bind" ]; then
        src="$raw_bind"
    else
        src="auto"
    fi

    printf '%s|%s|%s|auto\n' "$proto" "$pub" "$src"
}

# 按行输出去重后的全部目标槽位
net_list_targets() {
    local raw_list="${1:-${BIND_TARGETS:-}}"
    local seen="|"
    local emitted=0

    if [ -n "$raw_list" ]; then
        local item norm
        local old_ifs="$IFS"
        IFS=','
        for item in $raw_list; do
            IFS="$old_ifs"
            item=$(printf '%s' "$item" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            [ -z "$item" ] && continue
            norm=$(net_normalize_target "$item") || continue
            if [[ "$seen" != *"|${norm}|"* ]]; then
                printf '%s\n' "$norm"
                seen="${seen}${norm}|"
                emitted=1
            fi
        done
        IFS="$old_ifs"
    fi

    if [ "$emitted" -eq 0 ]; then
        net_build_legacy_target
    fi
}

net_target_count() {
    local count=0
    local line
    while IFS= read -r line; do
        [ -n "$line" ] && count=$((count + 1))
    done < <(net_list_targets "${1:-${BIND_TARGETS:-}}")
    printf '%d\n' "$count"
}

net_is_multi_target() {
    local cnt
    cnt=$(net_target_count "${1:-${BIND_TARGETS:-}}")
    [ "$cnt" -gt 1 ]
}

# 解析单个槽位并写入全局变量 (兼容 Bash 4.2+)
net_parse_target() {
    local norm
    norm=$(net_normalize_target "$1")
    IFS='|' read -r NET_TARGET_PROTO NET_TARGET_PUBLIC NET_TARGET_BIND_SRC NET_TARGET_IFACE <<< "$norm"
    NET_TARGET_SPEC="$norm"

    if [[ "$NET_TARGET_PUBLIC" == dev:* ]] || [ "$NET_TARGET_PUBLIC" == "auto" ]; then
        NET_TARGET_PUBLIC_RAW="$NET_TARGET_PUBLIC"
    else
        NET_TARGET_PUBLIC_RAW=$(net_strip_ip "$NET_TARGET_PUBLIC")
    fi

    if [ -n "$NET_TARGET_IFACE" ] && [ "$NET_TARGET_IFACE" != "auto" ]; then
        NET_TARGET_LABEL="${NET_TARGET_PUBLIC}@${NET_TARGET_IFACE}"
    else
        NET_TARGET_LABEL="${NET_TARGET_PUBLIC}"
    fi

    # 保持与旧版本单 IP 节点的 Cookie 哈希一致 (基于 PUBLIC_IP)
    local seed_str="$NET_TARGET_PUBLIC"
    if [ "$seed_str" == "auto" ] || [ -z "$seed_str" ]; then
        seed_str="v${NET_TARGET_PROTO}_${NET_TARGET_BIND_SRC}_${NET_TARGET_IFACE}"
    fi
    NET_TARGET_HASH=$(printf '%s' "$seed_str" | cksum | awk '{print $1}')
}

# --- [本地网卡/IP 存活校验与 curl 参数构建] ---

# 查询某个本机 IP 归属的网口名 (支持 iproute2 与 BusyBox)
net_find_iface_for_ip() {
    local target_ip
    target_ip=$(net_strip_ip "$1")
    [ -z "$target_ip" ] && return 1

    "$NET_IP_CMD" -o addr show 2>/dev/null | awk -v tgt="$target_ip" '
        {
            dev = $2
            sub(/@.*/, "", dev)
            addr = $4
            sub(/\/.*/, "", addr)
            if (addr == tgt) {
                print dev
                exit 0
            }
        }
    '
}

# 校验本地绑定源是否在线
net_check_local_bind() {
    local bind_src="$1"
    local hint_iface="${2:-auto}"

    if [ -z "$bind_src" ] || [ "$bind_src" == "auto" ]; then
        return 0
    fi

    if [[ "$bind_src" == dev:* ]]; then
        local dev_name="${bind_src#dev:}"
        [ -z "$dev_name" ] && return 1
        "$NET_IP_CMD" link show dev "$dev_name" >/dev/null 2>&1
        return $?
    fi

    local raw_ip
    raw_ip=$(net_strip_ip "$bind_src")
    [ -z "$raw_ip" ] && return 1

    # 优先精确匹配 ip -o addr show，避免 1.2.3.1 误匹配 1.2.3.10
    local found_dev=""
    found_dev=$(net_find_iface_for_ip "$raw_ip")
    if [ -n "$found_dev" ]; then
        return 0
    fi

    # 兜底：若系统 ip 不支持 -o，使用普通 ip addr show 的边界正则校验
    "$NET_IP_CMD" addr show 2>/dev/null | awk -v tgt="$raw_ip" '
        ($1 == "inet" || $1 == "inet6") {
            addr = $2
            sub(/\/.*/, "", addr)
            if (addr == tgt) { found = 1; exit 0 }
        }
        END { exit(found ? 0 : 1) }
    '
}

# 构建单个目标的 curl 参数数组
# 用法: net_build_curl_args "<spec>" [allow_fallback:true|false]
# 输出全局变量:
#   NET_CURL_ARGS       - Bash 数组 (可直接传给 curl "${NET_CURL_ARGS[@]}")
#   NET_DYNAMIC_IP_PREF - "-4" 或 "-6"
#   NET_BIND_STATUS     - ok | auto | fallback | missing
#   NET_BIND_REASON     - 人类可读说明
net_build_curl_args() {
    local spec="$1"
    local allow_fallback="${2:-true}"

    net_parse_target "$spec"
    NET_CURL_ARGS=()
    NET_DYNAMIC_IP_PREF="-${NET_TARGET_PROTO}"
    NET_BIND_STATUS="auto"
    NET_BIND_REASON=""

    if [ -z "$NET_TARGET_BIND_SRC" ] || [ "$NET_TARGET_BIND_SRC" == "auto" ]; then
        NET_CURL_ARGS=("$NET_DYNAMIC_IP_PREF")
        NET_BIND_STATUS="auto"
        NET_BIND_REASON="协议栈自动路由 (IPv${NET_TARGET_PROTO})"
        return 0
    fi

    local iface_arg=""
    if [[ "$NET_TARGET_BIND_SRC" == dev:* ]]; then
        iface_arg="${NET_TARGET_BIND_SRC#dev:}"
        if net_check_local_bind "$NET_TARGET_BIND_SRC" "$NET_TARGET_IFACE"; then
            NET_CURL_ARGS=(--interface "$iface_arg" "$NET_DYNAMIC_IP_PREF")
            NET_BIND_STATUS="ok"
            NET_BIND_REASON="绑定网口 ${iface_arg} (IPv${NET_TARGET_PROTO})"
            return 0
        fi
    else
        iface_arg=$(net_strip_ip "$NET_TARGET_BIND_SRC")
        if net_check_local_bind "$iface_arg" "$NET_TARGET_IFACE"; then
            NET_CURL_ARGS=(--interface "$iface_arg" "$NET_DYNAMIC_IP_PREF")
            NET_BIND_STATUS="ok"
            if [ -n "$NET_TARGET_IFACE" ] && [ "$NET_TARGET_IFACE" != "auto" ]; then
                NET_BIND_REASON="绑定源地址 ${iface_arg} [${NET_TARGET_IFACE}] (IPv${NET_TARGET_PROTO})"
            else
                NET_BIND_REASON="绑定源地址 ${iface_arg} (IPv${NET_TARGET_PROTO})"
            fi
            return 0
        fi
    fi

    # 绑定源丢失时的降级策略：单出口兼容老版默认路由降级；多出口严格禁止跨 IP 串跑
    if [ "$allow_fallback" == "true" ]; then
        NET_CURL_ARGS=("$NET_DYNAMIC_IP_PREF")
        NET_BIND_STATUS="fallback"
        NET_BIND_REASON="绑定源 (${NET_TARGET_BIND_SRC}) 不存在，已降级至系统默认 IPv${NET_TARGET_PROTO} 路由"
        return 0
    else
        NET_CURL_ARGS=()
        NET_BIND_STATUS="missing"
        NET_BIND_REASON="绑定源 (${NET_TARGET_BIND_SRC}) 在本机网卡已离线，多出口模式下禁止串跑到其他 IP"
        return 1
    fi
}

# --- [公网出口探测与多宿主弹匣拼装] ---

# 通过指定协议与绑定源探测公网出站 IP
net_probe_egress_ip() {
    local proto="$1"
    local bind_src="${2:-auto}"
    local timeout_sec="${3:-3}"
    local bind_args=()

    if [ -n "$bind_src" ] && [ "$bind_src" != "auto" ]; then
        if [[ "$bind_src" == dev:* ]]; then
            bind_args=(--interface "${bind_src#dev:}")
        else
            bind_args=(--interface "$(net_strip_ip "$bind_src")")
        fi
    fi

    local urls=()
    if [ "$proto" == "6" ]; then
        urls=("https://api.ip.sb/ip" "https://ipv6.icanhazip.com" "https://ifconfig.me")
    else
        urls=("https://api.ip.sb/ip" "https://ipv4.icanhazip.com" "https://ifconfig.me")
    fi

    local url out
    for url in "${urls[@]}"; do
        out=$("$NET_CURL_CMD" "${bind_args[@]}" "-${proto}" -s --connect-timeout "$timeout_sec" -m "$timeout_sec" "$url" 2>/dev/null | head -n 1 | tr -d '[:space:]')
        if [ "$proto" == "4" ] && net_is_valid_ipv4 "$out"; then
            printf '%s\n' "$out"
            return 0
        elif [ "$proto" == "6" ] && net_is_valid_ipv6 "$out"; then
            printf '%s\n' "$out"
            return 0
        fi
    done
    return 1
}

# 枚举本机物理/主网卡上的全部全局单播地址，输出: proto|local_ip|iface
net_enumerate_local_addrs() {
    "$NET_IP_CMD" -o addr show 2>/dev/null | awk '
        $0 ~ /scope global/ && $0 !~ /(deprecated|tentative|dadfailed|temporary)/ {
            dev = $2
            sub(/@.*/, "", dev)
            if (dev ~ /^(lo|warp|wgcf|tun|tap|docker|br-|veth|virbr|cni|flannel|kube|cali|tailscale|zt|utun)/) next
            fam = $3
            addr = $4
            sub(/\/.*/, "", addr)
            if (fam == "inet" && addr !~ /^(127\.|169\.254\.)/) {
                print "4|" addr "|" dev
            } else if (fam == "inet6" && addr !~ /^([Ff][Ee]80:|::1$|[Ff][CcDd][0-9a-fA-F]{2}:)/) {
                print "6|" addr "|" dev
            }
        }
    ' | awk '!seen[$0]++'
}

# 组装多宿主容灾通讯弹匣 COMM_IP (主绑定公网 IP 列表优先，再追加未重复的备用 v4/v6)
net_build_comm_ip() {
    local targets_csv="${1:-${BIND_TARGETS:-}}"
    local extra_v4="${2:-}"
    local extra_v6="${3:-}"
    local result=""
    local seen="|"
    local line

    while IFS= read -r line; do
        [ -z "$line" ] && continue
        net_parse_target "$line"
        if [ -n "$NET_TARGET_PUBLIC" ] && [ "$NET_TARGET_PUBLIC" != "auto" ] && [[ "$NET_TARGET_PUBLIC" != dev:* ]]; then
            if [[ "$seen" != *"|${NET_TARGET_PUBLIC}|"* ]]; then
                [ -z "$result" ] && result="$NET_TARGET_PUBLIC" || result="${result}_${NET_TARGET_PUBLIC}"
                seen="${seen}${NET_TARGET_PUBLIC}|"
            fi
        fi
    done < <(net_list_targets "$targets_csv")

    if [ -n "$extra_v4" ]; then
        local safe_v4
        safe_v4=$(net_strip_ip "$extra_v4")
        if net_is_valid_ipv4 "$safe_v4" && [[ "$seen" != *"|${safe_v4}|"* ]]; then
            [ -z "$result" ] && result="$safe_v4" || result="${result}_${safe_v4}"
            seen="${seen}${safe_v4}|"
        fi
    fi

    if [ -n "$extra_v6" ]; then
        local safe_v6
        safe_v6=$(net_wrap_ip "$extra_v6")
        if net_is_valid_ipv6 "$safe_v6" && [[ "$seen" != *"|${safe_v6}|"* ]]; then
            [ -z "$result" ] && result="$safe_v6" || result="${result}_${safe_v6}"
            seen="${seen}${safe_v6}|"
        fi
    fi

    printf '%s\n' "$result"
}

# 根据 BIND_TARGETS 计算本轮要执行的槽位列表 (支持站群大数量游标轮转)
# 用法: net_select_batch_targets <cursor_file> <max_parallel> <scheduled_mode:true|false>
net_select_batch_targets() {
    local cursor_file="$1"
    local max_parallel="${2:-4}"
    local scheduled_mode="${3:-false}"

    [[ "$max_parallel" =~ ^[0-9]+$ ]] && [ "$max_parallel" -ge 1 ] || max_parallel=4

    local all_targets=()
    mapfile -t all_targets < <(net_list_targets)
    local total=${#all_targets[@]}
    [ "$total" -eq 0 ] && return 0

    if [ "$scheduled_mode" != "true" ] || [ "$total" -le "$max_parallel" ]; then
        printf '%s\n' "${all_targets[@]}"
        return 0
    fi

    local cursor=0
    if [ -f "$cursor_file" ]; then
        cursor=$(cat "$cursor_file" 2>/dev/null | tr -cd '0-9')
        [ -z "$cursor" ] && cursor=0
    fi
    cursor=$(( cursor % total ))

    local i idx
    for ((i=0; i<max_parallel; i++)); do
        idx=$(( (cursor + i) % total ))
        printf '%s\n' "${all_targets[$idx]}"
    done

    local next_cursor=$(( (cursor + max_parallel) % total ))
    mkdir -p "$(dirname "$cursor_file")" 2>/dev/null || true
    printf '%d\n' "$next_cursor" > "$cursor_file" 2>/dev/null || true
}

# 多目标受控并发调度器 (用于 mod_google.sh / mod_trust.sh 自身重入)
# 用法: net_dispatch_self "<script_path>" [max_parallel] [scheduled_mode:true|false]
net_dispatch_self() {
    local script_path="$1"
    local max_parallel="${2:-${MAX_PARALLEL_IPS:-4}}"
    local scheduled_mode="${3:-false}"
    local cursor_file="${INSTALL_DIR:-/opt/ip_sentinel}/core/.ip_cursor"

    [[ "$max_parallel" =~ ^[0-9]+$ ]] && [ "$max_parallel" -ge 1 ] || max_parallel=4

    local batch=()
    mapfile -t batch < <(net_select_batch_targets "$cursor_file" "$max_parallel" "$scheduled_mode")
    local count=${#batch[@]}
    [ "$count" -eq 0 ] && return 0

    local pids=()
    local running=0
    local idx=0
    local spec

    for spec in "${batch[@]}"; do
        # 除首个外增加微错峰，防止多出口同毫秒齐发产生突刺特征
        if [ "$idx" -gt 0 ]; then
            local stagger
            if [ -t 1 ]; then
                stagger=$((1 + RANDOM % 3))
            else
                stagger=$((2 + RANDOM % 11))
            fi
            sleep "$stagger"
        fi

        nice -n 19 bash "$script_path" --target "$spec" &
        pids+=("$!")
        running=$((running + 1))
        idx=$((idx + 1))

        # 手动触发大站群 (> max_parallel) 时按并发上限分波次执行
        if [ "$running" -ge "$max_parallel" ]; then
            local p
            for p in "${pids[@]}"; do
                wait "$p" 2>/dev/null || true
            done
            pids=()
            running=0
        fi
    done

    local p
    for p in "${pids[@]}"; do
        wait "$p" 2>/dev/null || true
    done
    return 0
}

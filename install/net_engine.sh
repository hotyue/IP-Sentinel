#!/bin/bash
# ==========================================================
# 模块名称: net_engine.sh
# 核心功能: 全网口多 IP / IPv4+IPv6 双栈探测、多选绑定、容灾弹匣装填、
#           老节点平滑迁移及独立网络绑定重配入口
# ==========================================================

_ne_strip_ip() {
    printf '%s' "$1" | tr -d '[] \t\r\n'
}

_ne_wrap_ip() {
    local raw
    raw=$(_ne_strip_ip "$1")
    if [ -z "$raw" ]; then
        printf ''
    elif [[ "$raw" == *":"* ]] && [[ "$raw" != dev:* ]]; then
        printf '[%s]' "$raw"
    else
        printf '%s' "$raw"
    fi
}

_ne_is_valid_v4() {
    local ip
    ip=$(_ne_strip_ip "$1")
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local o1 o2 o3 o4
    IFS='.' read -r o1 o2 o3 o4 <<< "$ip"
    for oct in "$o1" "$o2" "$o3" "$o4"; do
        [ "$oct" -ge 0 ] 2>/dev/null && [ "$oct" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}

_ne_is_valid_v6() {
    local ip
    ip=$(_ne_strip_ip "$1")
    [[ "$ip" == *":"* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]
}

_ne_is_fake_v4() {
    local ip
    ip=$(_ne_strip_ip "$1")
    [[ "$ip" =~ ^104\.28\. ]] || \
    [[ "$ip" =~ ^10\. ]] || \
    [[ "$ip" =~ ^127\. ]] || \
    [[ "$ip" =~ ^169\.254\. ]] || \
    [[ "$ip" =~ ^192\.168\. ]] || \
    [[ "$ip" =~ ^172\.(1[6-9]|2[0-9]|3[0-1])\. ]] || \
    [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\. ]]
}

_ne_is_fake_v6() {
    local ip
    ip=$(_ne_strip_ip "$1")
    [[ "$ip" =~ ^([Ff][Ee]80:|::1$|[Ff][CcDd][0-9a-fA-F]{2}:) ]]
}

_ne_find_iface_for_ip() {
    local target_ip
    target_ip=$(_ne_strip_ip "$1")
    [ -z "$target_ip" ] && return 1
    ip -o addr show 2>/dev/null | awk -v tgt="$target_ip" '
        {
            dev = $2; sub(/@.*/, "", dev)
            addr = $4; sub(/\/.*/, "", addr)
            if (addr == tgt) { print dev; exit 0 }
        }
    '
}

_ne_probe_egress() {
    local proto="$1"
    local bind_src="$2"
    local bind_args=()
    if [ -n "$bind_src" ] && [ "$bind_src" != "auto" ]; then
        if [[ "$bind_src" == dev:* ]]; then
            bind_args=(--interface "${bind_src#dev:}")
        else
            bind_args=(--interface "$(_ne_strip_ip "$bind_src")")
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
        out=$(curl "${bind_args[@]}" "-${proto}" -s --connect-timeout 3 -m 3 "$url" 2>/dev/null | head -n 1 | tr -d '[:space:]')
        if [ "$proto" == "4" ] && _ne_is_valid_v4 "$out"; then
            printf '%s\n' "$out"
            return 0
        elif [ "$proto" == "6" ] && _ne_is_valid_v6 "$out"; then
            printf '%s\n' "$out"
            return 0
        fi
    done
    return 1
}

_ne_build_comm_ip() {
    local targets_csv="$1"
    local extra_v4="${2:-}"
    local extra_v6="${3:-}"
    local result=""
    local seen="|"

    local old_ifs="$IFS"
    local item proto pub src iface
    IFS=','
    for item in $targets_csv; do
        IFS="$old_ifs"
        [ -z "$item" ] && continue
        IFS='|' read -r proto pub src iface <<< "$item"
        if [ -n "$pub" ] && [ "$pub" != "auto" ] && [[ "$pub" != dev:* ]]; then
            pub=$(_ne_wrap_ip "$pub")
            if [[ "$seen" != *"|${pub}|"* ]]; then
                [ -z "$result" ] && result="$pub" || result="${result}_${pub}"
                seen="${seen}${pub}|"
            fi
        fi
    done
    IFS="$old_ifs"

    if [ -n "$extra_v4" ]; then
        local clean_v4
        clean_v4=$(_ne_strip_ip "$extra_v4")
        if _ne_is_valid_v4 "$clean_v4" && [[ "$seen" != *"|${clean_v4}|"* ]]; then
            [ -z "$result" ] && result="$clean_v4" || result="${result}_${clean_v4}"
            seen="${seen}${clean_v4}|"
        fi
    fi

    if [ -n "$extra_v6" ]; then
        local clean_v6
        clean_v6=$(_ne_wrap_ip "$extra_v6")
        if _ne_is_valid_v6 "$clean_v6" && [[ "$seen" != *"|${clean_v6}|"* ]]; then
            [ -z "$result" ] && result="$clean_v6" || result="${result}_${clean_v6}"
            seen="${seen}${clean_v6}|"
        fi
    fi

    printf '%s\n' "$result"
}

_ne_upsert_config_key() {
    local file="$1"
    local key="$2"
    local val="$3"
    local tmp_file="${file}.tmp.$$"

    if [ ! -f "$file" ]; then
        printf '%s="%s"\n' "$key" "$val" > "$file"
        return 0
    fi

    awk -v k="$key" -v v="$val" '
        BEGIN { updated = 0 }
        index($0, k "=") == 1 {
            print k "=\"" v "\""
            updated = 1
            next
        }
        { print }
        END {
            if (!updated) print k "=\"" v "\""
        }
    ' "$file" > "$tmp_file" && mv "$tmp_file" "$file"
    chmod 600 "$file" 2>/dev/null || true
}

_ne_parse_manual_entries() {
    local raw_input="$1"
    MANUAL_PARSED_TARGETS=()
    local normalized
    normalized=$(printf '%s' "$raw_input" | tr ',; \t' '\n' | sed '/^$/d')

    local token
    while IFS= read -r token; do
        [ -z "$token" ] && continue

        if [[ "$token" == dev:* ]]; then
            local rest="${token#dev:}"
            local dev_name="" proto=""
            if [[ "$rest" == *:4 ]]; then
                dev_name="${rest%:4}"; proto="4"
            elif [[ "$rest" == *:6 ]]; then
                dev_name="${rest%:6}"; proto="6"
            else
                dev_name="$rest"; proto="4"
            fi
            dev_name=$(printf '%s' "$dev_name" | tr -cd 'a-zA-Z0-9._:@-')
            if [ -z "$dev_name" ]; then
                echo -e " \033[31m❌ 无效的网口指定: $token\033[0m"
                continue
            fi
            if ! ip link show dev "$dev_name" >/dev/null 2>&1; then
                echo -e " \033[33m⚠️ 警告: 本机未找到网口 ${dev_name}，仍按要求写入绑定配置。\033[0m"
            fi
            local probed_ip=""
            probed_ip=$(_ne_probe_egress "$proto" "dev:${dev_name}" || true)
            if [ -n "$probed_ip" ]; then
                local safe_pub
                safe_pub=$(_ne_wrap_ip "$probed_ip")
                echo -e " \033[32m✅ 网口 ${dev_name} (IPv${proto}) 探测出口: ${safe_pub}\033[0m"
                MANUAL_PARSED_TARGETS+=("${proto}|${safe_pub}|dev:${dev_name}|${dev_name}")
            else
                echo -e " \033[33m⚠️ 网口 ${dev_name} (IPv${proto}) 暂未测出公网出口，将按网口模式绑定。\033[0m"
                MANUAL_PARSED_TARGETS+=("${proto}|dev:${dev_name}|dev:${dev_name}|${dev_name}")
            fi
            continue
        fi

        local raw_ip
        raw_ip=$(printf '%s' "${token%%/*}" | tr -cd 'a-fA-F0-9.:')
        local proto=""
        if _ne_is_valid_v6 "$raw_ip"; then
            proto="6"
        elif _ne_is_valid_v4 "$raw_ip"; then
            proto="4"
        else
            echo -e " \033[31m❌ 忽略无效 IP 格式: $token\033[0m"
            continue
        fi

        local safe_pub
        safe_pub=$(_ne_wrap_ip "$raw_ip")
        local local_iface=""
        local_iface=$(_ne_find_iface_for_ip "$raw_ip" || true)

        local test_target="https://1.1.1.1"
        [ "$proto" == "6" ] && test_target="https://[2606:4700:4700::1111]"

        if curl --interface "$raw_ip" "-${proto}" -sI --connect-timeout 3 -m 3 "$test_target" >/dev/null 2>&1; then
            local egress_pub=""
            egress_pub=$(_ne_probe_egress "$proto" "$raw_ip" || true)
            if [ -n "$egress_pub" ]; then
                safe_pub=$(_ne_wrap_ip "$egress_pub")
            fi
            echo -e " \033[32m✅ ${safe_pub} [网口: ${local_iface:-auto}] 原生/源地址直绑验证通过。\033[0m"
            MANUAL_PARSED_TARGETS+=("${proto}|${safe_pub}|${raw_ip}|${local_iface:-auto}")
        elif [ -n "$local_iface" ]; then
            echo -e " \033[33m⚠️ ${safe_pub} 存在于本机网口 ${local_iface}，但试射 1.1.1.1 超时（请检查策略路由），已按源地址锁定。\033[0m"
            MANUAL_PARSED_TARGETS+=("${proto}|${safe_pub}|${raw_ip}|${local_iface}")
        else
            echo -e " \033[33m⚠️ ${safe_pub} 不在本机网卡上，判定为 NAT/虚拟路由架构，交由内核 IPv${proto} 默认路由。\033[0m"
            MANUAL_PARSED_TARGETS+=("${proto}|${safe_pub}|auto|auto")
        fi
    done <<< "$normalized"
}

_ne_print_selected_summary() {
    local targets_csv="$1"
    local old_ifs="$IFS"
    local idx=1 item proto pub src iface
    echo -e "\n\033[32m✅ 已锁定以下网络绑定出口:\033[0m"
    IFS=','
    for item in $targets_csv; do
        IFS="$old_ifs"
        [ -z "$item" ] && continue
        IFS='|' read -r proto pub src iface <<< "$item"
        local icon="🌐"
        [ "$proto" == "6" ] && icon="🌌"
        echo -e "  ${idx}) ${icon} IPv${proto}: \033[36m${pub}\033[0m  (绑定源: ${src} | 网口: ${iface})"
        idx=$((idx + 1))
    done
    IFS="$old_ifs"
}

do_network_probe() {
    if [ "$UPGRADE_MODE" == "false" ] || [ "${RECONFIG_NET_MODE:-false}" == "true" ]; then
        echo -e "\n\033[36m[4.5/7] 正在扫描本机所有网口与多 IP / 双栈可用出口 (全网口雷达扫描中)...\033[0m"

        local probe_dir="${SECURE_TMP:-/tmp}/net_probe_$$"
        mkdir -p "$probe_dir"

        # 1. 枚举本机所有物理/主网卡的全局单播地址 (含同网口多 IP 及跨网口 IPv4/IPv6)
        local local_entries=()
        mapfile -t local_entries < <(ip -o addr show 2>/dev/null | awk '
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
        ' | awk '!seen[$0]++')

        # 统计每个 (dev, proto) 下的地址数量，便于单地址副网卡自动尝试 dev:<iface> 绑定
        local pids=()
        local running=0
        local idx=0
        local entry

        for entry in "${local_entries[@]}"; do
            [ -z "$entry" ] && continue
            idx=$((idx + 1))
            local p_proto p_local p_dev
            IFS='|' read -r p_proto p_local p_dev <<< "$entry"

            local dev_proto_cnt=0
            local check_e
            for check_e in "${local_entries[@]}"; do
                [[ "$check_e" == "${p_proto}|"*"|${p_dev}" ]] && dev_proto_cnt=$((dev_proto_cnt + 1))
            done

            (
                local pub="" bind_src="$p_local" mode_tag=""
                pub=$(_ne_probe_egress "$p_proto" "$p_local" || true)
                if [ -z "$pub" ] && [ "$dev_proto_cnt" -eq 1 ]; then
                    pub=$(_ne_probe_egress "$p_proto" "dev:${p_dev}" || true)
                    if [ -n "$pub" ]; then
                        bind_src="dev:${p_dev}"
                        mode_tag="网口直绑"
                    fi
                fi

                if [ -z "$pub" ]; then
                    printf 'FAIL|%s|%s|%s\n' "$p_proto" "$p_local" "$p_dev" > "${probe_dir}/r_${idx}"
                    exit 0
                fi

                if [ "$p_proto" == "4" ] && _ne_is_fake_v4 "$pub"; then
                    printf 'FAKE|%s|%s|%s|%s\n' "$p_proto" "$pub" "$p_local" "$p_dev" > "${probe_dir}/r_${idx}"
                    exit 0
                fi
                if [ "$p_proto" == "6" ] && _ne_is_fake_v6 "$pub"; then
                    printf 'FAKE|%s|%s|%s|%s\n' "$p_proto" "$pub" "$p_local" "$p_dev" > "${probe_dir}/r_${idx}"
                    exit 0
                fi

                local safe_pub
                safe_pub=$(_ne_wrap_ip "$pub")
                if [ -z "$mode_tag" ]; then
                    if [ "$pub" == "$p_local" ]; then
                        mode_tag="直连"
                    else
                        mode_tag="NAT源绑:${p_local}"
                    fi
                fi
                printf 'OK|%s|%s|%s|%s|%s\n' "$p_proto" "$safe_pub" "$bind_src" "$p_dev" "$mode_tag" > "${probe_dir}/r_${idx}"
            ) &
            pids+=("$!")
            running=$((running + 1))
            if [ "$running" -ge 8 ]; then
                for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done
                pids=()
                running=0
            fi
        done
        for p in "${pids[@]}"; do wait "$p" 2>/dev/null || true; done

        # 2. 同时探测默认路由的 IPv4 / IPv6 (兼容 OpenVZ/容器 NAT 以及组装容灾弹匣)
        DETECT_V4=""
        DETECT_V6=""
        local raw_def_v4 raw_def_v6 v4_def_dev v6_def_dev
        raw_def_v4=$(_ne_probe_egress "4" "auto" || true)
        raw_def_v6=$(_ne_probe_egress "6" "auto" || true)

        if [ -n "$raw_def_v4" ]; then
            v4_def_dev=$(ip route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1)
            if [[ "$v4_def_dev" =~ ^(warp|wgcf|tun|tap|docker|br-|lo) ]] || _ne_is_fake_v4 "$raw_def_v4"; then
                echo -e " \033[33m⚠️ 雷达警告: 默认 IPv4 出口 ($raw_def_v4) 经由虚拟网卡 (${v4_def_dev:-unknown}) 或假公网段，已隔离。\033[0m"
            else
                DETECT_V4="$raw_def_v4"
            fi
        fi

        if [ -n "$raw_def_v6" ]; then
            v6_def_dev=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1)
            if [[ "$v6_def_dev" =~ ^(warp|wgcf|tun|tap|docker|br-|lo) ]] || _ne_is_fake_v6 "$raw_def_v6"; then
                echo -e " \033[33m⚠️ 雷达警告: 默认 IPv6 出口 ($raw_def_v6) 经由虚拟网卡 (${v6_def_dev:-unknown}) 或保留段，已隔离。\033[0m"
            else
                DETECT_V6="$raw_def_v6"
            fi
        fi

        # 3. 汇总去重候选列表
        local CAND_PROTO=()
        local CAND_PUB=()
        local CAND_SRC=()
        local CAND_IFACE=()
        local CAND_MODE=()
        local seen_keys="|"
        local failed_notes=()

        local i
        for ((i=1; i<=idx; i++)); do
            [ -f "${probe_dir}/r_${i}" ] || continue
            local line status c_proto c_pub c_src c_dev c_mode
            IFS='|' read -r status c_proto c_pub c_src c_dev c_mode < "${probe_dir}/r_${i}"
            if [ "$status" == "OK" ]; then
                local dedup_key="${c_proto}|${c_pub}"
                if [[ "$seen_keys" != *"|${dedup_key}|"* ]]; then
                    CAND_PROTO+=("$c_proto")
                    CAND_PUB+=("$c_pub")
                    CAND_SRC+=("$c_src")
                    CAND_IFACE+=("$c_dev")
                    CAND_MODE+=("$c_mode")
                    seen_keys="${seen_keys}${dedup_key}|"
                fi
            elif [ "$status" == "FAKE" ]; then
                echo -e " \033[33m⚠️ 雷达隔离: 网口 ${c_dev} (${c_src}) 出站映射为异常公网 ${c_pub}，已跳过。\033[0m"
            elif [ "$status" == "FAIL" ]; then
                failed_notes+=("IPv${c_proto} ${c_pub} (${c_src})")
            fi
        done
        rm -rf "$probe_dir" 2>/dev/null || true

        # 若默认路由探测到的 V4/V6 不在网口直测结果中 (如单路由 NAT 容器)，补入候选池
        if [ -n "$DETECT_V4" ] && [[ "$seen_keys" != *"|4|${DETECT_V4}|"* ]]; then
            CAND_PROTO+=("4")
            CAND_PUB+=("$DETECT_V4")
            CAND_SRC+=("auto")
            CAND_IFACE+=("${v4_def_dev:-auto}")
            CAND_MODE+=("默认路由NAT")
            seen_keys="${seen_keys}4|${DETECT_V4}|"
        fi
        if [ -n "$DETECT_V6" ]; then
            local safe_def_v6
            safe_def_v6=$(_ne_wrap_ip "$DETECT_V6")
            if [[ "$seen_keys" != *"|6|${safe_def_v6}|"* ]]; then
                CAND_PROTO+=("6")
                CAND_PUB+=("$safe_def_v6")
                CAND_SRC+=("auto")
                CAND_IFACE+=("${v6_def_dev:-auto}")
                CAND_MODE+=("默认路由NAT")
                seen_keys="${seen_keys}6|${safe_def_v6}|"
            fi
        fi

        if [ ${#failed_notes[@]} -gt 0 ]; then
            echo -e " \033[90mℹ️ 已跳过 ${#failed_notes[@]} 个出站探测超时的本地地址 (多网卡若缺策略路由可通过手动模式指定)。\033[0m"
        fi

        # 统计是否存在双栈候选
        local first_v4_idx=-1
        local first_v6_idx=-1
        for i in "${!CAND_PROTO[@]}"; do
            if [ "${CAND_PROTO[$i]}" == "4" ] && [ "$first_v4_idx" -lt 0 ]; then
                first_v4_idx="$i"
            elif [ "${CAND_PROTO[$i]}" == "6" ] && [ "$first_v6_idx" -lt 0 ]; then
                first_v6_idx="$i"
            fi
        done

        # 4. 交互选择 (支持单选 / 多选 / 双栈快捷 / 全选 / 手动输入)
        SELECTED_TARGETS=()
        if [ ${#CAND_PUB[@]} -eq 0 ]; then
            echo -e "\033[33m⚠️ 雷达受阻：未能自动探测到可用公网出口，请手动指定。\033[0m"
            while [ ${#SELECTED_TARGETS[@]} -eq 0 ]; do
                read -p "请输入要绑定的公网 IP 或网口 (支持逗号分隔多个，如 1.2.3.4,2001:db8::1 或 dev:eth0:4): " RAW_MANUAL_INPUT
                _ne_parse_manual_entries "$RAW_MANUAL_INPUT"
                SELECTED_TARGETS=("${MANUAL_PARSED_TARGETS[@]}")
                if [ ${#SELECTED_TARGETS[@]} -eq 0 ]; then
                    echo -e "\033[31m❌ 未识别到有效 IP 或网口，请重新输入。\033[0m"
                fi
            done
        else
            echo -e "📍 发现 \033[32m${#CAND_PUB[@]}\033[0m 个可用网络出口 (支持单选、多选、同/跨网口 IPv4+IPv6 双栈):"
            for i in "${!CAND_PUB[@]}"; do
                local num=$((i + 1))
                local tag_default=""
                [ "$num" -eq 1 ] && tag_default=" (默认)"
                if [ "${CAND_PROTO[$i]}" == "4" ]; then
                    echo -e "  ${num}) 🌐 IPv4: ${CAND_PUB[$i]}  \033[90m[网口: ${CAND_IFACE[$i]} | ${CAND_MODE[$i]}]\033[0m${tag_default}"
                else
                    echo -e "  ${num}) 🌌 IPv6: ${CAND_PUB[$i]}  \033[90m[网口: ${CAND_IFACE[$i]} | ${CAND_MODE[$i]}]\033[0m${tag_default}"
                fi
            done
            echo ""
            echo -e "💡 \033[36m选择方式:\033[0m"
            echo "   • 直接回车         : 仅绑定第 1 项"
            echo "   • 多选组合 (如 1,3): 用逗号或空格分隔多个序号，同时养护多个 IP / 跨网口双栈"
            if [ "$first_v4_idx" -ge 0 ] && [ "$first_v6_idx" -ge 0 ]; then
                echo -e "   • 输入 \033[32md\033[0m (dual)    : 一键同时绑定 IPv4 (#$((first_v4_idx+1))) + IPv6 (#$((first_v6_idx+1)))"
            fi
            if [ "${#CAND_PUB[@]}" -gt 1 ]; then
                echo -e "   • 输入 \033[32ma\033[0m (all)     : 一键绑定以上全部 ${#CAND_PUB[@]} 个出口"
            fi
            echo -e "   • 输入 \033[33mm\033[0m (manual)  : 手动指定一个或多个 IP / 网口 (支持 dev:eth1:6 格式)"

            while [ ${#SELECTED_TARGETS[@]} -eq 0 ]; do
                read -p "请输入选择 (默认1): " IP_CHOICE
                IP_CHOICE=$(printf '%s' "${IP_CHOICE:-1}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                local lower_choice
                lower_choice=$(printf '%s' "$IP_CHOICE" | tr 'A-Z' 'a-z')

                if [ "$lower_choice" == "a" ] || [ "$lower_choice" == "all" ]; then
                    for i in "${!CAND_PUB[@]}"; do
                        SELECTED_TARGETS+=("${CAND_PROTO[$i]}|${CAND_PUB[$i]}|${CAND_SRC[$i]}|${CAND_IFACE[$i]}")
                    done
                elif [ "$lower_choice" == "d" ] || [ "$lower_choice" == "dual" ]; then
                    if [ "$first_v4_idx" -ge 0 ] && [ "$first_v6_idx" -ge 0 ]; then
                        SELECTED_TARGETS+=(
                            "${CAND_PROTO[$first_v4_idx]}|${CAND_PUB[$first_v4_idx]}|${CAND_SRC[$first_v4_idx]}|${CAND_IFACE[$first_v4_idx]}"
                            "${CAND_PROTO[$first_v6_idx]}|${CAND_PUB[$first_v6_idx]}|${CAND_SRC[$first_v6_idx]}|${CAND_IFACE[$first_v6_idx]}"
                        )
                    else
                        echo -e "\033[33m⚠️ 本机未同时探测到 IPv4 与 IPv6 出口，请手动输入序号或输入 m 手动指定。\033[0m"
                    fi
                elif [ "$lower_choice" == "m" ] || [ "$lower_choice" == "manual" ]; then
                    read -p "请输入要绑定的公网 IP 或网口 (逗号/空格分隔多个，如 1.2.3.4,2001:db8::1 或 dev:eth1:6): " RAW_MANUAL_INPUT
                    _ne_parse_manual_entries "$RAW_MANUAL_INPUT"
                    SELECTED_TARGETS=("${MANUAL_PARSED_TARGETS[@]}")
                    [ ${#SELECTED_TARGETS[@]} -eq 0 ] && echo -e "\033[31m❌ 未识别到有效绑定项，请重新选择。\033[0m"
                else
                    local tokens
                    tokens=$(printf '%s' "$IP_CHOICE" | tr ',; \t' '\n' | sed '/^$/d')
                    local sel_seen="|"
                    local invalid=0
                    local tok
                    while IFS= read -r tok; do
                        [ -z "$tok" ] && continue
                        if [[ "$tok" =~ ^[0-9]+$ ]] && [ "$tok" -ge 1 ] && [ "$tok" -le "${#CAND_PUB[@]}" ]; then
                            local c_idx=$((tok - 1))
                            local spec="${CAND_PROTO[$c_idx]}|${CAND_PUB[$c_idx]}|${CAND_SRC[$c_idx]}|${CAND_IFACE[$c_idx]}"
                            if [[ "$sel_seen" != *"|${spec}|"* ]]; then
                                SELECTED_TARGETS+=("$spec")
                                sel_seen="${sel_seen}${spec}|"
                            fi
                        else
                            echo -e "\033[31m❌ 选项 '${tok}' 超出范围 [1-${#CAND_PUB[@]}]，请重新输入。\033[0m"
                            invalid=1
                            break
                        fi
                    done <<< "$tokens"
                    [ "$invalid" -eq 1 ] && SELECTED_TARGETS=()
                fi
            done
        fi

        # 5. 生成 BIND_TARGETS 与向后兼容的主出口变量
        BIND_TARGETS=$(IFS=','; printf '%s' "${SELECTED_TARGETS[*]}")

        local primary_proto primary_pub primary_src primary_iface
        IFS='|' read -r primary_proto primary_pub primary_src primary_iface <<< "${SELECTED_TARGETS[0]}"

        IP_PREF="$primary_proto"
        SAFE_PUBLIC_IP="$primary_pub"
        PUBLIC_IP=$(_ne_strip_ip "$primary_pub")
        if [ "$primary_src" == "auto" ]; then
            BIND_IP=""
        else
            BIND_IP="$primary_src"
        fi

        MAX_PARALLEL_IPS="${MAX_PARALLEL_IPS:-4}"
        if [ "${#SELECTED_TARGETS[@]}" -gt 4 ]; then
            echo -e "\n\033[36m💡 您绑定了 ${#SELECTED_TARGETS[@]} 个出口，单轮默认并发上限为 ${MAX_PARALLEL_IPS} 个 (超出将按周期公平轮转防过载)。\033[0m"
            read -p "请输入单轮最大并发养护 IP 数 [1-16] (回车保持默认 ${MAX_PARALLEL_IPS}): " INPUT_PAR
            if [[ "$INPUT_PAR" =~ ^[0-9]+$ ]] && [ "$INPUT_PAR" -ge 1 ] && [ "$INPUT_PAR" -le 16 ]; then
                MAX_PARALLEL_IPS="$INPUT_PAR"
            fi
        fi

        _ne_print_selected_summary "$BIND_TARGETS"
    fi
}

do_assemble_fallback() {
    if [ "$UPGRADE_MODE" == "false" ]; then
        echo -e "\n\033[36m[4.6/7] 正在装填通讯容灾防线 (Multi-IP Fallback)...\033[0m"

        SAFE_COMM_IP=$(_ne_build_comm_ip "$BIND_TARGETS" "${DETECT_V4:-}" "${DETECT_V6:-}")
        [ -z "$SAFE_COMM_IP" ] && SAFE_COMM_IP="$SAFE_PUBLIC_IP"
        COMM_IP="$SAFE_COMM_IP"

        if [[ "$COMM_IP" == *"_"* ]]; then
            echo -e " \033[32m✅ 成功组装多宿主容灾通讯专线: $SAFE_COMM_IP\033[0m"
        else
            echo -e " \033[33m⚠️ 本机仅有单一出口，建立单轨通讯模式: $SAFE_COMM_IP\033[0m"
        fi
        echo -e "\033[32m✅ 哨兵主对外联络点已锁定至: $SAFE_PUBLIC_IP (共 ${#SELECTED_TARGETS[@]} 个养护出口)\033[0m"

        # [身份分离] 分离底层系统锚定的不可变主键，与暴露给上层展示的可变别名
        IP_HASH=$(echo "${SAFE_PUBLIC_IP:-127.0.0.1}" | md5sum | cut -c 1-4 | tr 'a-z' 'A-Z')
        NODE_NAME="$(hostname | tr -cd 'a-zA-Z0-9' | cut -c 1-10)-${IP_HASH}"
        NODE_ALIAS="$NODE_NAME"

        if [[ -n "$TG_TOKEN" ]] && [[ -n "$CHAT_ID" ]]; then
            echo -e "\n\033[36m[4.8/7] 节点展示别名设定 (用于面板友好显示)...\033[0m"
            echo -e "💡 系统底层的不可变主键为: \033[33m${NODE_NAME}\033[0m"
            read -p "请输入节点展示别名 (如'纽约机房', 回车使用默认): " CUSTOM_ALIAS

            if [ -n "$CUSTOM_ALIAS" ]; then
                # 挂载 UTF-8 环境，防止原生 Bash 在 C Locale 下对多字节汉字进行错误截断
                export LC_ALL=C.UTF-8 2>/dev/null || export LC_ALL=en_US.UTF-8 2>/dev/null || true
                CLEAN_ALIAS=$(echo "$CUSTOM_ALIAS" | tr -d '"'\''\`\$\|&;<>\n\r')
                NODE_ALIAS="${CLEAN_ALIAS:0:20}"
                [ -z "$NODE_ALIAS" ] && NODE_ALIAS="$NODE_NAME"
            fi
            echo -e "✅ 已锁定节点展示别名: \033[32m$NODE_ALIAS\033[0m"
        fi
    fi
}

do_write_config() {
    if [ "$UPGRADE_MODE" == "false" ]; then
        echo -e "\n[5/7] 正在从云端数据仓库拉取 [${CITY_NAME}] 节点的底层规则..."
        REGION_JSON_FILE="${INSTALL_DIR}/data/regions/${COUNTRY_ID}/${STATE_ID}/${CITY_ID}.json"
        curl -fsSL --connect-timeout 10 --retry 3 "${REPO_RAW_URL}/data/regions/${COUNTRY_ID}/${STATE_ID}/${CITY_ID}.json" -o "$REGION_JSON_FILE"

        if [ ! -s "$REGION_JSON_FILE" ]; then
            echo "❌ 拉取或解析规则失败！请检查仓库是否公开或网络是否畅通。"
            exit 1
        fi

        REGION_NAME=$(jq -r '.region_name' "$REGION_JSON_FILE")
        BASE_LAT=$(jq -r '.google_module.base_lat' "$REGION_JSON_FILE")
        BASE_LON=$(jq -r '.google_module.base_lon' "$REGION_JSON_FILE")
        LANG_PARAMS=$(jq -r '.google_module.lang_params' "$REGION_JSON_FILE")
        VALID_URL_SUFFIX=$(jq -r '.google_module.valid_url_suffix' "$REGION_JSON_FILE")

        cat > "$CONFIG_FILE" << EOF
# IP-Sentinel 本地固化配置 (生成时间: $(date '+%Y-%m-%d %H:%M:%S'))
AGENT_VERSION="$TARGET_VERSION"
REGION_CODE="$REGION_CODE"
REGION_NAME="$REGION_NAME"
BASE_LAT="$BASE_LAT"
BASE_LON="$BASE_LON"
LANG_PARAMS="$LANG_PARAMS"
VALID_URL_SUFFIX="$VALID_URL_SUFFIX"

# 模块开关状态
ENABLE_GOOGLE="$ENABLE_GOOGLE"
ENABLE_TRUST="$ENABLE_TRUST"

TG_TOKEN="$TG_TOKEN"
TG_API_URL="$TG_API_URL"
CHAT_ID="$CHAT_ID"
AGENT_PORT="$AGENT_PORT"
INSTALL_DIR="$INSTALL_DIR"
LOG_FILE="${INSTALL_DIR}/logs/sentinel.log"

IP_PREF="$IP_PREF"
PUBLIC_IP="$SAFE_PUBLIC_IP"
BIND_IP="$BIND_IP"
BIND_TARGETS="$BIND_TARGETS"
MAX_PARALLEL_IPS="${MAX_PARALLEL_IPS:-4}"
COMM_IP="$SAFE_COMM_IP"

NODE_NAME="$NODE_NAME"
NODE_ALIAS="$NODE_ALIAS"

ENABLE_OTA="$ENABLE_OTA"
EOF

        chmod 600 "$CONFIG_FILE"
    fi
}

do_smooth_migrate() {
    if [ "$UPGRADE_MODE" == "true" ]; then
        if ! grep -q "^PUBLIC_IP=" "$CONFIG_FILE"; then
            echo -e "\n🔄 [平滑迁移] 正在对老节点进行无损双核身份架构升级..."

            MIGRATE_IP=$(curl -${IP_PREF:-4} -s -m 5 api.ip.sb/ip | tr -d '[:space:]')
            MIGRATE_IP=$(_ne_wrap_ip "$MIGRATE_IP")

            echo -n "🕵️ 正在进行补发链路试射 (NAT与双栈嗅探)..."
            RAW_TEST_IP=$(_ne_strip_ip "$MIGRATE_IP")
            if [[ "$RAW_TEST_IP" == *":"* ]]; then
                TEST_TARGET="https://[2606:4700:4700::1111]"
            else
                TEST_TARGET="https://1.1.1.1"
            fi

            if curl --interface "$RAW_TEST_IP" -sI -m 3 "$TEST_TARGET" >/dev/null 2>&1; then
                echo -e " \033[32m✅ 原生直连，网卡死锁已继承。\033[0m"
                NEW_BIND_IP="$RAW_TEST_IP"
            else
                echo -e " \033[33m⚠️ 发现 NAT 架构，已自动卸除老版本的物理枷锁。\033[0m"
                NEW_BIND_IP=""
            fi

            _ne_upsert_config_key "$CONFIG_FILE" "BIND_IP" "$NEW_BIND_IP"
            _ne_upsert_config_key "$CONFIG_FILE" "PUBLIC_IP" "$MIGRATE_IP"

            SAFE_PUBLIC_IP="$MIGRATE_IP"
            BIND_IP="$NEW_BIND_IP"
        else
            SAFE_PUBLIC_IP="${PUBLIC_IP}"
        fi

        # 迁移/补齐 BIND_TARGETS (已配置多 IP 的节点完全保留原选择)
        if ! grep -q "^BIND_TARGETS=" "$CONFIG_FILE" || [ -z "${BIND_TARGETS:-}" ]; then
            local mig_raw_bind mig_proto mig_src mig_iface
            mig_raw_bind=$(_ne_strip_ip "${BIND_IP:-}")
            if [ -n "$mig_raw_bind" ]; then
                [[ "$mig_raw_bind" == *":"* ]] && mig_proto="6" || mig_proto="4"
                mig_src="$mig_raw_bind"
                mig_iface=$(_ne_find_iface_for_ip "$mig_raw_bind" || true)
                [ -z "$mig_iface" ] && mig_iface="auto"
            else
                [[ "$SAFE_PUBLIC_IP" == *":"* ]] && mig_proto="6" || mig_proto="${IP_PREF:-4}"
                mig_src="auto"
                mig_iface="auto"
            fi
            BIND_TARGETS="${mig_proto}|$(_ne_wrap_ip "$SAFE_PUBLIC_IP")|${mig_src}|${mig_iface}"
            _ne_upsert_config_key "$CONFIG_FILE" "BIND_TARGETS" "$BIND_TARGETS"
            echo -e " \033[32m✅ 已将历史单 IP 配置无损迁移至多出口格式: ${BIND_TARGETS}\033[0m"
        fi

        if ! grep -q "^MAX_PARALLEL_IPS=" "$CONFIG_FILE"; then
            MAX_PARALLEL_IPS="4"
            _ne_upsert_config_key "$CONFIG_FILE" "MAX_PARALLEL_IPS" "$MAX_PARALLEL_IPS"
        fi

        # [多宿主容灾重构] 保留所有已绑定公网 IP，再追加可用备选 V4/V6
        echo -e "\n🔄 [平滑迁移] 正在同步多宿主容灾弹匣..."

        local RAW_V4 RAW_V6 V4_DEV V6_DEV
        RAW_V4=$(curl -4 -s -m 3 api.ip.sb/ip 2>/dev/null | tr -d '[:space:]')
        RAW_V6=$(curl -6 -s -m 3 api.ip.sb/ip 2>/dev/null | tr -d '[:space:]')

        V4_DEV=$(ip route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1)
        if [[ "$V4_DEV" =~ ^(warp|wgcf|tun|tap|docker|br-|lo) ]] || _ne_is_fake_v4 "$RAW_V4"; then
            RAW_V4=""
        fi

        V6_DEV=$(ip -6 route get 2001:4860:4860::8888 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n 1)
        if [[ "$V6_DEV" =~ ^(warp|wgcf|tun|tap|docker|br-|lo) ]] || _ne_is_fake_v6 "$RAW_V6"; then
            RAW_V6=""
        fi

        local NEW_COMM_IP
        NEW_COMM_IP=$(_ne_build_comm_ip "$BIND_TARGETS" "$RAW_V4" "$RAW_V6")
        [ -z "$NEW_COMM_IP" ] && NEW_COMM_IP="$SAFE_PUBLIC_IP"

        _ne_upsert_config_key "$CONFIG_FILE" "COMM_IP" "$NEW_COMM_IP"
        SAFE_COMM_IP="$NEW_COMM_IP"

        echo -e " \033[32m✅ 容灾通讯专线已对齐: $SAFE_COMM_IP\033[0m"

        if ! grep -q "^NODE_NAME=" "$CONFIG_FILE"; then
            TMP_HASH=$(echo "${SAFE_PUBLIC_IP:-127.0.0.1}" | md5sum | cut -c 1-4 | tr 'a-z' 'A-Z')
            NODE_NAME="$(hostname | tr -cd 'a-zA-Z0-9' | cut -c 1-10)-${TMP_HASH}"
            NODE_ALIAS="$NODE_NAME"
            _ne_upsert_config_key "$CONFIG_FILE" "NODE_NAME" "$NODE_NAME"
            _ne_upsert_config_key "$CONFIG_FILE" "NODE_ALIAS" "$NODE_ALIAS"
        else
            NODE_NAME=$(grep "^NODE_NAME=" "$CONFIG_FILE" | cut -d'"' -f2)
            NODE_ALIAS=$(grep "^NODE_ALIAS=" "$CONFIG_FILE" | cut -d'"' -f2)
            if [ -z "$NODE_ALIAS" ]; then
                NODE_ALIAS="$NODE_NAME"
                _ne_upsert_config_key "$CONFIG_FILE" "NODE_ALIAS" "$NODE_ALIAS"
            fi
        fi

        if ! grep -q "^ENABLE_OTA=" "$CONFIG_FILE"; then
            ENABLE_OTA="false"
            _ne_upsert_config_key "$CONFIG_FILE" "ENABLE_OTA" "$ENABLE_OTA"
        else
            ENABLE_OTA=$(grep "^ENABLE_OTA=" "$CONFIG_FILE" | cut -d'"' -f2)
        fi
    fi
}

# ==========================================================
# 独立入口: 重新配置网络绑定 IP (保留区域、Bot、节点主键与日志)
# ==========================================================
do_reconfig_network() {
    echo -e "\n🔧 \033[36m[网络绑定重配] 正在读取现有节点档案...\033[0m"

    if [ ! -f "$CONFIG_FILE" ]; then
        echo -e "\033[31m❌ 未检测到配置文件 (${CONFIG_FILE})，请先执行选项 [1] 完成首次部署。\033[0m"
        exit 1
    fi

    source "$CONFIG_FILE"
    local OLD_COMM_IP="${COMM_IP:-}"
    local OLD_TARGETS="${BIND_TARGETS:-${IP_PREF:-4}|${PUBLIC_IP:-auto}|${BIND_IP:-auto}|auto}"

    echo -e "📋 当前节点信息 (以下非网络配置将被完整保留):"
    echo -e "   节点主键 : ${NODE_NAME:-未知}"
    echo -e "   节点别名 : ${NODE_ALIAS:-${NODE_NAME:-未知}}"
    echo -e "   守护战区 : ${REGION_NAME:-${REGION_CODE:-未知}}"
    echo -e "   当前绑定 : ${OLD_TARGETS}"
    echo -e "   通讯弹匣 : ${OLD_COMM_IP:-未知}"

    RECONFIG_NET_MODE="true"
    UPGRADE_MODE="false"
    do_network_probe
    RECONFIG_NET_MODE="false"

    SAFE_COMM_IP=$(_ne_build_comm_ip "$BIND_TARGETS" "${DETECT_V4:-}" "${DETECT_V6:-}")
    [ -z "$SAFE_COMM_IP" ] && SAFE_COMM_IP="$SAFE_PUBLIC_IP"
    COMM_IP="$SAFE_COMM_IP"

    _ne_upsert_config_key "$CONFIG_FILE" "IP_PREF" "$IP_PREF"
    _ne_upsert_config_key "$CONFIG_FILE" "PUBLIC_IP" "$SAFE_PUBLIC_IP"
    _ne_upsert_config_key "$CONFIG_FILE" "BIND_IP" "$BIND_IP"
    _ne_upsert_config_key "$CONFIG_FILE" "BIND_TARGETS" "$BIND_TARGETS"
    _ne_upsert_config_key "$CONFIG_FILE" "MAX_PARALLEL_IPS" "${MAX_PARALLEL_IPS:-4}"
    _ne_upsert_config_key "$CONFIG_FILE" "COMM_IP" "$SAFE_COMM_IP"

    # 重置站群轮转游标，确保新绑定立即从首项生效
    rm -f "${INSTALL_DIR}/core/.ip_cursor" 2>/dev/null || true

    echo -e "\n\033[32m✅ 网络绑定配置已原子写入 ${CONFIG_FILE}！\033[0m"
    echo -e "📡 最新容灾通讯弹匣: \033[36m${SAFE_COMM_IP}\033[0m"

    # 若当前节点运行的是尚未包含 net_bind.sh 的老版本内核，提示一键同步核心脚本
    if [ ! -f "${INSTALL_DIR}/core/net_bind.sh" ]; then
        echo -e "\n\033[33m⚠️ 检测到本机核心脚本尚未升级到支持多 IP 引擎的新版 (缺少 core/net_bind.sh)。\033[0m"
        read -p "👉 是否立即静默更新核心执行引擎以使多 IP 绑定立即生效？(y/n, 默认y): " SYNC_CORE_CHOICE
        if [[ -z "$SYNC_CORE_CHOICE" || "$SYNC_CORE_CHOICE" =~ ^[Yy]$ ]]; then
            UPGRADE_MODE="true"
            if type do_deploy_core >/dev/null 2>&1; then
                do_deploy_core
                if type do_inject_daemon >/dev/null 2>&1; then
                    do_inject_daemon
                elif is_systemd 2>/dev/null; then
                    systemctl start ip-sentinel-runner.timer ip-sentinel-updater.timer ip-sentinel-report.timer >/dev/null 2>&1 || true
                    systemctl restart ip-sentinel-agent-daemon.service >/dev/null 2>&1 || true
                fi
            else
                echo -e "\033[33m💡 请选择菜单 [1] 执行一次平滑升级，以同步最新多 IP 执行核心。\033[0m"
            fi
        fi
    else
        # 重启守护进程刷新实时状态快照
        if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
            systemctl restart ip-sentinel-agent-daemon.service >/dev/null 2>&1 || true
        elif pgrep -f 'webhook.py' >/dev/null 2>&1; then
            pkill -f 'core/webhoo[k].py' >/dev/null 2>&1 || true
            nohup bash "${INSTALL_DIR}/core/agent_daemon.sh" >/dev/null 2>&1 &
        fi
    fi

    # 若接入了 Telegram 司令部且通讯弹匣发生变化，提示推送最新注册暗号
    if [[ -n "${TG_TOKEN:-}" ]] && [[ -n "${CHAT_ID:-}" ]]; then
        local need_push="false"
        if [ "$SAFE_COMM_IP" != "$OLD_COMM_IP" ]; then
            echo -e "\n\033[33m📡 检测到通讯弹匣已更新 (${OLD_COMM_IP} -> ${SAFE_COMM_IP})。\033[0m"
            read -p "👉 是否立即向 Telegram 推送最新注册指令以同步给 Master 司令部？(y/n, 默认y): " PUSH_REG_CHOICE
            [[ -z "$PUSH_REG_CHOICE" || "$PUSH_REG_CHOICE" =~ ^[Yy]$ ]] && need_push="true"
        else
            read -p "👉 是否向 Telegram 发送本次网络绑定变更通知？(y/n, 默认n): " PUSH_REG_CHOICE
            [[ "$PUSH_REG_CHOICE" =~ ^[Yy]$ ]] && need_push="true"
        fi

        if [ "$need_push" == "true" ]; then
            local api_url="${TG_API_URL:-}"
            if [ -z "$api_url" ]; then
                if [ "$TG_TOKEN" == "OFFICIAL_GATEWAY_MODE" ]; then
                    api_url="https://omni-gateway.samanthaestime296.workers.dev"
                else
                    api_url="https://api.telegram.org/bot${TG_TOKEN}/sendMessage"
                fi
            fi
            local safe_comm_esc
            safe_comm_esc=$(printf '%s' "$SAFE_COMM_IP" | sed 's/_/\\_/g')
            local reg_msg="#REGISTER#|${REGION_CODE:-unknown}|${NODE_NAME}|${SAFE_COMM_IP}|${AGENT_PORT:-9527}|${NODE_ALIAS:-$NODE_NAME}|${ENABLE_OTA:-false}"
            local txt_msg="🔧 *IP-Sentinel 网络绑定已更新！*
📍 节点：\`${NODE_ALIAS:-$NODE_NAME}\`
🌐 绑定出口数：\`${#SELECTED_TARGETS[@]}\` 个
📡 最新通讯弹匣：\`${safe_comm_esc}\`
🔌 端口：\`${AGENT_PORT:-9527}\`

🔑 *若通讯 IP 有变动，请点击下方指令复制并回复给机器人同步：*
\`${reg_msg}\`"
            local json_payload push_res
            json_payload=$(jq -n --arg cid "$CHAT_ID" --arg txt "$txt_msg" --arg cb "manage:${NODE_NAME}" '{chat_id: $cid, text: $txt, parse_mode: "Markdown", reply_markup: {inline_keyboard: [[{text: "⚙️ 调出该节点控制台", callback_data: $cb}]]}}')
            push_res=$(curl -s -X POST "$api_url" -H "Content-Type: application/json" -d "$json_payload")
            if echo "$push_res" | grep -q '"ok":true'; then
                echo -e "\033[32m✅ 已将最新网络绑定与注册指令推送至 Telegram！\033[0m"
            else
                echo -e "\033[33m⚠️ Telegram 推送失败，您可稍后通过菜单选项 [3] 重发注册指令。\033[0m"
            fi
        fi
    fi

    echo -e "\n========================================================"
    echo -e "🎉 网络绑定重配完成！新绑定将在下一次养护/探测立即生效。"
    echo -e "========================================================\n"
    exit 0
}

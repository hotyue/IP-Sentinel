#!/bin/bash
# ==========================================================
# IP-Sentinel: 深海声呐 (IP 质量全维异步检测模块)
# 核心功能: 多出口/双栈精准路由、第三方 API 容灾获取、流媒体解锁链路剖析
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-/opt/ip_sentinel/config.conf}"
[ ! -f "$CONFIG_FILE" ] && exit 1
source "$CONFIG_FILE"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"

if [ -f "${SCRIPT_DIR}/net_bind.sh" ]; then
    source "${SCRIPT_DIR}/net_bind.sh"
elif [ -f "${INSTALL_DIR}/core/net_bind.sh" ]; then
    source "${INSTALL_DIR}/core/net_bind.sh"
else
    echo "缺少网络绑定引擎 net_bind.sh！退出执行。"
    exit 1
fi

# ----------------------------------------------------------
# ----------------------------------------------------------
# 1. 固定版本探针加载 (校验失败时关闭，多出口共享一次已校验下载)
# ----------------------------------------------------------
PROBE_SCRIPT="${INSTALL_DIR}/core/ip_probe.sh"
VERIFY_HELPER="${INSTALL_DIR}/core/ipquality_verify.sh"
if [ ! -s "$VERIFY_HELPER" ]; then
    echo "IPQuality verification helper is missing; probe will not run." >&2
    exit 1
fi
# shellcheck disable=SC1090
source "$VERIFY_HELPER"

TARGET_LIST=()
mapfile -t TARGET_LIST < <(net_list_targets)
PROBE_READY=false
if [ -f "$PROBE_SCRIPT" ] && [ ! -L "$PROBE_SCRIPT" ] && \
    ipquality_verify_sha256 "$PROBE_SCRIPT" "$IPQUALITY_SHA256"; then
    PROBE_READY=true
else
    # 使用配置中的可用绑定路由尝试一次固定来源下载；同一份校验通过的文件供所有目标复用。
    for spec in "${TARGET_LIST[@]}"; do
        [ -z "$spec" ] && continue
        if ! net_build_curl_args "$spec" "false"; then
            continue
        fi
        if ipquality_ensure_script "$PROBE_SCRIPT" "${NET_CURL_ARGS[@]}"; then
            PROBE_READY=true
            break
        fi
    done
fi

if [ "$PROBE_READY" != "true" ]; then
    echo "Pinned IPQuality download or SHA-256 verification failed; probe will not run." >&2
    exit 1
fi

# ----------------------------------------------------------
# 2. 极速预检与辅助解析函数
# ----------------------------------------------------------
preflight_check() {
    local curl_args=("-s" "-m" "4")
    local i next
    for ((i=1; i<=$#; i++)); do
        if [[ "${!i}" == "-i" ]]; then
            next=$((i + 1))
            curl_args+=("--interface" "${!next}")
        elif [[ "${!i}" == "-4" ]]; then
            curl_args+=("-4")
        elif [[ "${!i}" == "-6" ]]; then
            curl_args+=("-6")
        fi
    done
    curl "${curl_args[@]}" "https://www.cloudflare.com/cdn-cgi/trace" >/dev/null 2>&1
    return $?
}

parse_media() {
    local json_data="$1"
    local svc="$2"
    local status reg type
    status=$(echo "$json_data" | jq -r ".Media.${svc}.Status // \"未知\"" 2>/dev/null)
    reg=$(echo "$json_data" | jq -r ".Media.${svc}.Region // \"\"" 2>/dev/null)
    type=$(echo "$json_data" | jq -r ".Media.${svc}.Type // \"\"" 2>/dev/null)

    if [[ "$status" == *"解锁"* ]]; then
        echo "🟢 ${reg} (${type})"
    elif [[ "$status" == *"仅"* ]] || [[ "$status" == *"机房"* ]] || [[ "$status" == *"待支持"* ]]; then
        echo "🟡 ${status} ${reg}"
    elif [[ "$status" == *"屏蔽"* ]] || [[ "$status" == *"失败"* ]] || [[ "$status" == *"中国"* ]] || [[ "$status" == *"禁"* ]]; then
        echo "🔴 ${status}"
    else
        echo "⚪ ${status}"
    fi
}

send_quality_error() {
    local slot_title="$1"
    local target_ip_disp="$2"
    local reason="$3"
    curl -s -X POST "${TG_API_URL}" \
        -d "chat_id=${CHAT_ID}" \
        -d "parse_mode=Markdown" \
        -d "text=❌ *深海声呐探测失败*
📍 节点：\`${slot_title}\`
🌐 锁定IP：\`${target_ip_disp}\`
⚠️ *${reason}*" >/dev/null
}

# ----------------------------------------------------------
# 3. 单出口实弹打靶与情报萃取
# ----------------------------------------------------------
run_quality_for_target() {
    local spec="$1"
    local idx="$2"
    local total="$3"

    local allow_fallback="true"
    [ "$total" -gt 1 ] && allow_fallback="false"

    local slot_title="${NODE_ALIAS:-${NODE_NAME:-Unknown}}"
    net_parse_target "$spec"
    if [ "$total" -gt 1 ]; then
        slot_title="${slot_title} [IPv${NET_TARGET_PROTO} ${idx}/${total} | ${NET_TARGET_IFACE}]"
    fi

    if ! net_build_curl_args "$spec" "$allow_fallback"; then
        send_quality_error "$slot_title" "${NET_TARGET_PUBLIC}" "${NET_BIND_REASON}"
        return 1
    fi

    local PROBE_ARGS=("-y" "-j" "-f")
    if [ "$NET_BIND_STATUS" == "ok" ]; then
        if [[ "$NET_TARGET_BIND_SRC" == dev:* ]]; then
            PROBE_ARGS+=("-i" "${NET_TARGET_BIND_SRC#dev:}")
        elif [ -n "$NET_TARGET_BIND_SRC" ] && [ "$NET_TARGET_BIND_SRC" != "auto" ]; then
            PROBE_ARGS+=("-i" "$NET_TARGET_BIND_SRC")
        fi
    fi
    PROBE_ARGS+=("-${NET_TARGET_PROTO}")

    # [寻路雷达] 单出口沿用三级阶梯容灾；多出口严格锁定协议/绑定源，避免跨 IP 误报
    local FINAL_ARGS=()
    if preflight_check "${PROBE_ARGS[@]}"; then
        FINAL_ARGS=("${PROBE_ARGS[@]}")
    elif [ "$total" -eq 1 ]; then
        local FALLBACK_ARGS=("-y" "-j" "-f" "-${NET_TARGET_PROTO}")
        if preflight_check "${FALLBACK_ARGS[@]}"; then
            FINAL_ARGS=("${FALLBACK_ARGS[@]}")
        else
            FINAL_ARGS=("-y" "-j" "-f")
        fi
    else
        send_quality_error "$slot_title" "${NET_TARGET_PUBLIC}" "该绑定出口链路预检超时 (IPv${NET_TARGET_PROTO} / ${NET_TARGET_BIND_SRC})，为避免串测其他 IP 已跳过本次探测。"
        return 1
    fi

    local RAW_OUTPUT JSON_DATA ESC IP_ADDR
    RAW_OUTPUT=$(timeout 300 bash "$PROBE_SCRIPT" "${FINAL_ARGS[@]}" 2>/dev/null)
    JSON_DATA="{${RAW_OUTPUT#*\{}"
    ESC=$(printf '\033')
    JSON_DATA=$(printf "%s" "$JSON_DATA" | sed -e "s/${ESC}\[[0-9;]*[a-zA-Z]//g" -e "s/${ESC}[0-9;]*[a-zA-Z]//g" -e "s/x1b\\[[0-9;]*[a-zA-Z]//g" -e "s/x1b[0-9;]*[a-zA-Z]//g")
    IP_ADDR=$(echo "$JSON_DATA" | jq -r '.Head.IP // empty' 2>/dev/null)

    if [ -z "$IP_ADDR" ]; then
        send_quality_error "$slot_title" "${NET_TARGET_PUBLIC}" "未收到有效回波。检测源超时或数据解析受阻。"
        return 1
    fi

    local ASN ORG CITY COUNTRY IP_TYPE USAGE_TYPE
    ASN=$(echo "$JSON_DATA" | jq -r '.Info.ASN // "Unknown"' 2>/dev/null)
    ORG=$(echo "$JSON_DATA" | jq -r '.Info.Organization // "Unknown"' 2>/dev/null)
    CITY=$(echo "$JSON_DATA" | jq -r '.Info.City.Name // "Unknown"' 2>/dev/null)
    COUNTRY=$(echo "$JSON_DATA" | jq -r '.Info.Region.Name // "Unknown"' 2>/dev/null)
    IP_TYPE=$(echo "$JSON_DATA" | jq -r '.Info.Type // "未知属性"' 2>/dev/null)
    USAGE_TYPE=$(echo "$JSON_DATA" | jq -r '.Type.Usage.IPinfo // "未知场景"' 2>/dev/null)

    local SCAM_SCORE ABUSE_SCORE IPQS_SCORE IP2L_SCORE FRAUD_RISK
    SCAM_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.SCAMALYTICS // "0"' 2>/dev/null)
    ABUSE_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.AbuseIPDB // "0"' 2>/dev/null)
    IPQS_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.IPQS // "0"' 2>/dev/null)
    IP2L_SCORE=$(echo "$JSON_DATA" | jq -r '.Score.IP2LOCATION // "0"' 2>/dev/null)
    FRAUD_RISK=$(echo "$JSON_DATA" | jq -r '.Score.ipapi // "0%"' 2>/dev/null)

    [ "$SCAM_SCORE" == "null" ] || [ -z "$SCAM_SCORE" ] && SCAM_SCORE="N/A"
    [ "$ABUSE_SCORE" == "null" ] || [ -z "$ABUSE_SCORE" ] && ABUSE_SCORE="N/A"
    [ "$IPQS_SCORE" == "null" ] || [ -z "$IPQS_SCORE" ] && IPQS_SCORE="N/A"
    [ "$IP2L_SCORE" == "null" ] || [ -z "$IP2L_SCORE" ] && IP2L_SCORE="N/A"
    [ "$FRAUD_RISK" == "null" ] || [ -z "$FRAUD_RISK" ] && FRAUD_RISK="N/A"

    local IS_PROXY="🟢 干净"
    if echo "$JSON_DATA" | jq -e '.Factor.Proxy | to_entries | any(.value == true)' >/dev/null 2>&1 || \
       echo "$JSON_DATA" | jq -e '.Factor.VPN | to_entries | any(.value == true)' >/dev/null 2>&1; then
        IS_PROXY="🟡 疑似代理/VPN"
    fi

    local NF_STAT YT_STAT DP_STAT TK_STAT GPT_STAT APV_STAT
    NF_STAT=$(parse_media "$JSON_DATA" "Netflix")
    YT_STAT=$(parse_media "$JSON_DATA" "Youtube")
    DP_STAT=$(parse_media "$JSON_DATA" "DisneyPlus")
    TK_STAT=$(parse_media "$JSON_DATA" "TikTok")
    GPT_STAT=$(parse_media "$JSON_DATA" "ChatGPT")
    APV_STAT=$(parse_media "$JSON_DATA" "AmazonPrimeVideo")

    local RAW_NF_STAT RAW_YT_REG RAW_YT_STAT
    RAW_NF_STAT=$(echo "$JSON_DATA" | jq -r '.Media.Netflix.Status // "Unknown"' 2>/dev/null)
    RAW_YT_REG=$(echo "$JSON_DATA" | jq -r '.Media.Youtube.Region // ""' 2>/dev/null)
    RAW_YT_STAT=$(echo "$JSON_DATA" | jq -r '.Media.Youtube.Status // "Unknown"' 2>/dev/null)

    local PORT25 P25_TEXT DNS_BLACK DNS_MARK
    PORT25=$(echo "$JSON_DATA" | jq -r '.Mail.Port25 // "false"' 2>/dev/null)
    [ "$PORT25" == "true" ] && P25_TEXT="✅ 畅通" || P25_TEXT="❌ 封堵"
    DNS_BLACK=$(echo "$JSON_DATA" | jq -r '.Mail.DNSBlacklist.Blacklisted // "0"' 2>/dev/null)
    DNS_MARK=$(echo "$JSON_DATA" | jq -r '.Mail.DNSBlacklist.Marked // "0"' 2>/dev/null)

    local WARNING_MSG=""
    if [[ "$RAW_YT_REG" == "CN" ]] || [[ "$RAW_YT_STAT" == *"中国"* ]]; then
        WARNING_MSG=$'\n🚨 **[高危] 该节点已被 Google 判定为中国大陆 (送中)！**\n'
    fi

    local LOCAL_VER="${AGENT_VERSION:-未知}"
    local CURRENT_TIME
    CURRENT_TIME=$(date -u "+%Y-%m-%d %H:%M:%S UTC")

    local LINK_IP
    if [[ "$IP_ADDR" != *"*"* ]]; then
        LINK_IP=$(net_strip_ip "$IP_ADDR")
    elif [ -n "$NET_TARGET_PUBLIC_RAW" ] && [ "$NET_TARGET_PUBLIC_RAW" != "auto" ] && [[ "$NET_TARGET_PUBLIC_RAW" != dev:* ]]; then
        LINK_IP="$NET_TARGET_PUBLIC_RAW"
    else
        LINK_IP=$(net_strip_ip "${PUBLIC_IP:-$IP_ADDR}")
    fi

    local REPORT="🎯 *IP-Sentinel 深海声呐报告*
📍 节点：\`${slot_title}\`
🌐 地址：\`${IP_ADDR}\`${WARNING_MSG}

*🏢 物理身份与网络属性*
\`AS${ASN}\` | \`${ORG}\`
**定位:** \`${COUNTRY} - ${CITY}\`
**属性:** \`${IP_TYPE}\` | \`${USAGE_TYPE}\`
**探针:** ${IS_PROXY}

*🛡️ 欺诈雷达 (0为最优)*
• **Scamalytics:** \`${SCAM_SCORE}/100\`
• **AbuseIPDB:** \`${ABUSE_SCORE}/100\`
• **IPQS:** \`${IPQS_SCORE}/100\`
• **IP2Location:** \`${IP2L_SCORE}/100\`
• **IPAPI 风险率:** \`${FRAUD_RISK}\`

*🎬 核心业务解锁*
• **YouTube:** ${YT_STAT}
• **Netflix:** ${NF_STAT}
• **Disney+:** ${DP_STAT}
• **PrimeVideo:** ${APV_STAT}
• **TikTok:** ${TK_STAT}
• **ChatGPT:** ${GPT_STAT}

*✉️ 邮局与污染度*
• **25 端口出站:** ${P25_TEXT}
• **DNS 污染库:** 严重 \`${DNS_BLACK}\` | 轻微 \`${DNS_MARK}\`

_👉 [🔍 详细信用图谱直达 (Scamalytics)](https://scamalytics.com/ip/${LINK_IP})_

⏱️ \`${CURRENT_TIME}\` | ⚙️ \`v${LOCAL_VER}\`"

    local SAFE_SCAM_SCORE RAW_GOOG_STAT RAW_GPT_STAT S_GOOG S_NF S_GPT CB_DATA JSON_PAYLOAD
    SAFE_SCAM_SCORE=$(echo "$SCAM_SCORE" | tr -cd '0-9')
    [ -z "$SAFE_SCAM_SCORE" ] && SAFE_SCAM_SCORE="0"

    RAW_GOOG_STAT="${RAW_YT_REG:-$RAW_YT_STAT}"
    [ -z "$RAW_GOOG_STAT" ] && RAW_GOOG_STAT="未知"
    RAW_GPT_STAT=$(echo "$JSON_DATA" | jq -r '.Media.ChatGPT.Status // "未知"' 2>/dev/null)

    S_GOOG=$(echo "$RAW_GOOG_STAT" | tr -d '\n\r ')
    S_NF=$(echo "$RAW_NF_STAT" | tr -d '\n\r ')
    S_GPT=$(echo "$RAW_GPT_STAT" | tr -d '\n\r ')
    CB_DATA="svq|${NODE_NAME}|${SAFE_SCAM_SCORE}|${S_GOOG}|${S_NF}|${S_GPT}"

    JSON_PAYLOAD=$(jq -n \
      --arg cid "$CHAT_ID" \
      --arg txt "$REPORT" \
      --arg cb "$CB_DATA" \
      --arg cb_manage "manage:${NODE_NAME}" \
      '{
        chat_id: $cid,
        text: $txt,
        parse_mode: "Markdown",
        disable_web_page_preview: true,
        reply_markup: {
          inline_keyboard: [
            [{text: "📥 将本次体检录入趋势库", callback_data: $cb}],
            [{text: "⚙️ 调出该节点控制台", callback_data: $cb_manage}]
          ]
        }
      }')

    curl -s -X POST "${TG_API_URL}" -H "Content-Type: application/json" -d "$JSON_PAYLOAD" >/dev/null
}

# ==========================================================
# 4. 顺序遍历全部绑定出口 (规避探针临时文件并发冲突，并即时回传卡片)
# ==========================================================
TOTAL_TARGETS=${#TARGET_LIST[@]}
[ "$TOTAL_TARGETS" -eq 0 ] && exit 1

idx=0
for spec in "${TARGET_LIST[@]}"; do
    idx=$((idx + 1))
    run_quality_for_target "$spec" "$idx" "$TOTAL_TARGETS"
done

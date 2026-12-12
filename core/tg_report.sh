#!/bin/bash

# ==========================================================
# 脚本名称: tg_report.sh
# 核心功能: 收集并聚合终端特征、提取执行快照、侦测云端版本并生成简报
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATS_SCRIPT="${SCRIPT_DIR}/extract_report_stats.sh"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"
CONFIG_FILE="${CONFIG_FILE:-${INSTALL_DIR}/config.conf}"
LOG_FILE="${LOG_FILE:-${INSTALL_DIR}/logs/sentinel.log}"

# --- [基础自检] ---
if [ ! -f "$CONFIG_FILE" ]; then exit 1; fi
source "$CONFIG_FILE"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"
LOG_FILE="${LOG_FILE:-${INSTALL_DIR}/logs/sentinel.log}"

if [ -f "${SCRIPT_DIR}/net_bind.sh" ]; then
    source "${SCRIPT_DIR}/net_bind.sh"
elif [ -f "${INSTALL_DIR}/core/net_bind.sh" ]; then
    source "${INSTALL_DIR}/core/net_bind.sh"
else
    echo "缺少网络绑定引擎 net_bind.sh！退出执行。"
    exit 1
fi

if [ -z "$TG_TOKEN" ] || [ -z "$CHAT_ID" ]; then
    echo "⚠️ 未配置 Telegram 机器人参数，取消播报。"
    exit 0
fi

# ==========================================================
# [防线 1] 并发风暴熔断机制 (60s 冷却池)
# ==========================================================
LOCK_FILE="${INSTALL_DIR}/core/.report_lock"
if [ -f "$LOCK_FILE" ]; then
    LAST_RUN=$(cat "$LOCK_FILE" 2>/dev/null)
    NOW=$(date +%s)
    # 严格校验最后执行时间的合法性，防御密集回调
    if [[ "$LAST_RUN" =~ ^[0-9]+$ ]]; then
        if [ $((NOW - LAST_RUN)) -lt 60 ]; then
            echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] [v${AGENT_VERSION:-未知}] [WARN ] [Report ] [SYSTEM] ⚠️ 战报请求过于频繁，触发 60 秒防并发风暴拦截。" >> "${INSTALL_DIR}/logs/sentinel.log"
            exit 0
        fi
    fi
fi
echo $(date +%s) > "$LOCK_FILE"

# ==========================================================
# 1. 节点元数据与双轨身份解析
# ==========================================================
if [ -z "$NODE_NAME" ]; then
    IP_HASH=$(echo "${PUBLIC_IP:-127.0.0.1}" | md5sum | cut -c 1-4 | tr 'a-z' 'A-Z')
    NODE_NAME="$(hostname | cut -c 1-10)-${IP_HASH}"
fi
NODE_ALIAS="${NODE_ALIAS:-$NODE_NAME}"

# ----------------------------------------------------------
# [容灾探针] 统一多出口/双栈实时 IP 与 ISP 情报探测
# ----------------------------------------------------------
probe_isp_info() {
    local isp=""
    isp=$(curl "$@" -s -m 5 ipinfo.io/org 2>/dev/null)
    if [ -z "$isp" ] || [[ "$isp" == *"error"* ]]; then
        isp=$(curl "$@" -s -m 5 ip-api.com/line/?fields=isp 2>/dev/null)
    fi
    if [ -z "$isp" ] || [[ "$isp" == *"error"* ]]; then
        if command -v jq >/dev/null 2>&1; then
            isp=$(curl "$@" -s -m 5 api.ip.sb/geoip | jq -r '.organization' 2>/dev/null)
        fi
    fi
    isp=$(echo "$isp" | sed -E 's/^AS[0-9]+ //')
    [ -z "$isp" ] || [ "$isp" == "null" ] && isp="未知 ISP"
    if [[ "$isp" == *"Cloudflare"* ]]; then
        printf '%s' "Cloudflare Warp 🛰️"
    else
        printf '%s' "${isp} 🏠"
    fi
}

TARGET_LIST=()
mapfile -t TARGET_LIST < <(net_list_targets)
TOTAL_TARGETS=${#TARGET_LIST[@]}

NET_SUMMARY_BLOCK=""
if [ "$TOTAL_TARGETS" -le 1 ]; then
    net_build_curl_args "${TARGET_LIST[0]}" "true"
    CURRENT_IP=$(net_probe_egress_ip "$NET_TARGET_PROTO" "$( [ "$NET_BIND_STATUS" == "ok" ] && echo "$NET_TARGET_BIND_SRC" || echo "auto" )" 5 || true)
    [ -z "$CURRENT_IP" ] && CURRENT_IP="${NET_TARGET_PUBLIC:-${PUBLIC_IP:-$BIND_IP}}"
    CURRENT_IP=$(net_wrap_ip "$CURRENT_IP")
    IP_TYPE=$(probe_isp_info "${NET_CURL_ARGS[@]}")
    NET_SUMMARY_BLOCK="📡 **出口 IP**: \`${CURRENT_IP}\`
🛡️ **IP 属性**: ${IP_TYPE}"
else
    NET_SUMMARY_BLOCK="📡 **多出口网络态势 (${TOTAL_TARGETS} 个绑定)**:"
    for spec in "${TARGET_LIST[@]}"; do
        if ! net_build_curl_args "$spec" "false"; then
            NET_SUMMARY_BLOCK="${NET_SUMMARY_BLOCK}
• \`IPv${NET_TARGET_PROTO}\` (\`${NET_TARGET_IFACE}\`): \`${NET_TARGET_PUBLIC}\` | ⚠️ 网卡/IP 离线"
        else
            LIVE_IP=$(net_probe_egress_ip "$NET_TARGET_PROTO" "$( [ "$NET_BIND_STATUS" == "ok" ] && echo "$NET_TARGET_BIND_SRC" || echo "auto" )" 4 || true)
            if [ -n "$LIVE_IP" ]; then
                LIVE_IP=$(net_wrap_ip "$LIVE_IP")
                SLOT_ISP=$(probe_isp_info "${NET_CURL_ARGS[@]}")
                NET_SUMMARY_BLOCK="${NET_SUMMARY_BLOCK}
• \`IPv${NET_TARGET_PROTO}\` (\`${NET_TARGET_IFACE}\`): \`${LIVE_IP}\` | ${SLOT_ISP}"
            else
                NET_SUMMARY_BLOCK="${NET_SUMMARY_BLOCK}
• \`IPv${NET_TARGET_PROTO}\` (\`${NET_TARGET_IFACE}\`): \`${NET_TARGET_PUBLIC}\` | ⚠️ 路由超时"
            fi
        fi
    done
fi

# [全视界旗帜引擎] 动态国旗渲染装配
BASE_CC="${REGION_CODE%%-*}"
case "$BASE_CC" in
    US) FLAG="🇺🇸" ;; JP) FLAG="🇯🇵" ;; HK) FLAG="🇭🇰" ;; TW) FLAG="🇹🇼" ;; SG) FLAG="🇸🇬" ;;
    UK|GB) FLAG="🇬🇧" ;; DE) FLAG="🇩🇪" ;; FR) FLAG="🇫🇷" ;; NL) FLAG="🇳🇱" ;; CA) FLAG="🇨🇦" ;;
    AU) FLAG="🇦🇺" ;; KR) FLAG="🇰🇷" ;; IN) FLAG="🇮🇳" ;; BR) FLAG="🇧🇷" ;; RU) FLAG="🇷🇺" ;;
    CH) FLAG="🇨🇭" ;; SE) FLAG="🇸🇪" ;; NO) FLAG="🇳🇴" ;; DK) FLAG="🇩🇰" ;; FI) FLAG="🇫🇮" ;;
    IT) FLAG="🇮🇹" ;; ES) FLAG="🇪🇸" ;; PT) FLAG="🇵🇹" ;; IE) FLAG="🇮🇪" ;; PL) FLAG="🇵🇱" ;;
    AT) FLAG="🇦🇹" ;; BE) FLAG="🇧🇪" ;; TR) FLAG="🇹🇷" ;; ZA) FLAG="🇿🇦" ;; AE) FLAG="🇦🇪" ;;
    MY) FLAG="🇲🇾" ;; ID) FLAG="🇮🇩" ;; VN) FLAG="🇻🇳" ;; TH) FLAG="🇹🇭" ;; PH) FLAG="🇵🇭" ;;
    NZ) FLAG="🇳🇿" ;; AR) FLAG="🇦🇷" ;; CL) FLAG="🇨🇱" ;; MX) FLAG="🇲🇽" ;; IL) FLAG="🇮🇱" ;;
    SA) FLAG="🇸🇦" ;; EG) FLAG="🇪🇬" ;; NG) FLAG="🇳🇬" ;; KE) FLAG="🇰🇪" ;; RO) FLAG="🇷🇴" ;;
    BG) FLAG="🇧🇬" ;; CZ) FLAG="🇨🇿" ;; HU) FLAG="🇭🇺" ;; GR) FLAG="🇬🇷" ;; UA) FLAG="🇺🇦" ;;
    MO) FLAG="🇲🇴" ;; KH) FLAG="🇰🇭" ;; MM) FLAG="🇲🇲" ;; LA) FLAG="🇱🇦" ;;
    MN) FLAG="🇲🇳" ;; NP) FLAG="🇳🇵" ;; BD) FLAG="🇧🇩" ;;
    *) FLAG="🌐" ;;
esac

# ==========================================================
# 2. 行为日志萃取与快照分析
# ==========================================================
LOG_TAIL_LINES=$((1500 * TOTAL_TARGETS))
[ "$LOG_TAIL_LINES" -lt 1500 ] && LOG_TAIL_LINES=1500
[ "$LOG_TAIL_LINES" -gt 10000 ] && LOG_TAIL_LINES=10000
LOG_CONTENT=$(tail -n "$LOG_TAIL_LINES" "$LOG_FILE" 2>/dev/null)

if [ -z "$LOG_CONTENT" ]; then
    read -r -d '' MSG <<EOT
🛑 **[IP-Sentinel] 告警：节点异常**
----------------------------
📍 **节点名称**: \`${NODE_ALIAS}\`
⚠️ **警告**: 过去 24 小时无运行日志！
🛠️ **建议**: 节点可能刚部署完毕，请在面板手动执行一次养护动作。
EOT
else
    report_latest_snapshot() {
        # 与统计口径对齐：只取报告日期当天的最后一条 SCORE（Trust 标签含空格，需剥离后再比模块名）
        printf '%s\n' "$LOG_CONTENT" | awk -v rd="$REPORT_UTC_DATE" '$5 == "[SCORE]" && substr($0, 2, 10) == rd {m = $6; gsub(/[\[\] ]/, "", m); if (m == "Google" || m == "Trust") line = $0} END {print line}'
    }

    REPORT_UTC_DATE=$(date -u '+%Y-%m-%d')
    LAST_LOG_LINE=$(report_latest_snapshot)
    LAST_MOD=$(echo "$LAST_LOG_LINE" | awk '{mod=$6; gsub(/[\[\] ]/, "", mod); print mod}')
    if { [ "$LAST_MOD" == "Google" ] && [ "$ENABLE_GOOGLE" != "true" ]; } || \
       { [ "$LAST_MOD" == "Trust" ] && [ "$ENABLE_TRUST" != "true" ]; }; then
        LAST_LOG_LINE=""
        LAST_MOD=""
    fi
    LAST_TIME=$(echo "$LAST_LOG_LINE" | awk '{ts=$1; sub(/^\[/, "", ts); print ts, $2}')
    # 以「自检结论:」为锚点截取，避免固定字段数对 Trust 标签（[Trust  ] 被空白切分）错位
    LAST_SCORE=$(echo "$LAST_LOG_LINE" | sed -E 's/^.*自检结论:[[:space:]]*//')

    # START 只表示发起量；SCORE 是结束判据，成功率只按已结束轮次归一化
    if [ ! -r "$STATS_SCRIPT" ] || [ ! -x "$STATS_SCRIPT" ] || [ ! -s "$STATS_SCRIPT" ]; then
        echo "❌ 战报统计组件缺失：$STATS_SCRIPT" >> "${INSTALL_DIR}/logs/error.log"
        exit 1
    fi
    STATS=$(printf '%s\n' "$LOG_CONTENT" | "$STATS_SCRIPT" "$REPORT_UTC_DATE")
    read -r G_TOTAL G_ENDED G_SUCCESS G_FAILED G_WARN G_ABORT \
             T_TOTAL T_ENDED T_SUCCESS T_FAILED <<< "${STATS:-}" || true
    : "${G_TOTAL:=0}" "${G_ENDED:=0}" "${G_SUCCESS:=0}" "${G_FAILED:=0}" \
      "${G_WARN:=0}" "${G_ABORT:=0}" "${T_TOTAL:=0}" "${T_ENDED:=0}" \
      "${T_SUCCESS:=0}" "${T_FAILED:=0}"
    [ "$ENABLE_GOOGLE" == "true" ] || { G_TOTAL=0; G_ENDED=0; G_SUCCESS=0; G_FAILED=0; G_WARN=0; G_ABORT=0; }
    [ "$ENABLE_TRUST" == "true" ] || { T_TOTAL=0; T_ENDED=0; T_SUCCESS=0; T_FAILED=0; }

    MSG="📊 **IP-Sentinel 每日简报 (${FLAG} ${REGION_NAME})**
----------------------------
📍 **节点名称**: \`${NODE_ALIAS}\`
${NET_SUMMARY_BLOCK}"

    # 统计 Google 纠偏阵列数据
    if [ "$ENABLE_GOOGLE" == "true" ]; then
        G_RATE="0.0"
        [ "$G_ENDED" -gt 0 ] && G_RATE=$(awk "BEGIN {printf \"%.1f\", ($G_SUCCESS/$G_ENDED)*100}")

        MSG="$MSG

🎯 **[Google 区域纠偏]**
🚀 执行总数: ${G_TOTAL} 次 | 已结束: ${G_ENDED} 次 (成功率: **${G_RATE}%**)
✅ 成功: ${G_SUCCESS} | ❌ 送中: ${G_FAILED} | ⚠️ 警告: ${G_WARN} | 🚨 熔断: ${G_ABORT}"
    fi

    # 统计 Trust 净化阵列数据
    if [ "$ENABLE_TRUST" == "true" ]; then
        T_RATE="0.0"
        [ "$T_ENDED" -gt 0 ] && T_RATE=$(awk "BEGIN {printf \"%.1f\", ($T_SUCCESS/$T_ENDED)*100}")

        MSG="$MSG

🔰 **[IP 信用净化]**
🚀 净化总数: ${T_TOTAL} 轮 | 已结束: ${T_ENDED} 轮 (成功率: **${T_RATE}%**)
✅ 成功注入: ${T_SUCCESS} | ❌ 访问受阻: ${T_FAILED}"
    fi

    # 追加末次快照 (多出口按 IP 分列展示，单出口保持原有简洁视图)
    if [ "$TOTAL_TARGETS" -le 1 ]; then
        MSG="$MSG

🕒 **最近执行快照:  \`${LAST_MOD:-"System"} \`**
时间: ${LAST_TIME:-"暂无数据"} (UTC)
结论: ${LAST_SCORE:-"暂无数据"}"
    else
        MSG="$MSG

🕒 **最近执行快照 (各绑定出口明细)**"
        for spec in "${TARGET_LIST[@]}"; do
            net_parse_target "$spec"
            SLOT_LINE=$(printf '%s\n' "$LOG_CONTENT" | awk -v rd="$REPORT_UTC_DATE" -v lbl="[${NET_TARGET_LABEL}]" -v pub="[${NET_TARGET_PUBLIC}]" -v eg="$ENABLE_GOOGLE" -v et="$ENABLE_TRUST" '
                $5 == "[SCORE]" && substr($0, 2, 10) == rd {
                    m = $6; gsub(/[\[\] ]/, "", m)
                    if ((m == "Google" && eg == "true") || (m == "Trust" && et == "true")) {
                        if (index($0, lbl) > 0 || index($0, pub) > 0) line = $0
                    }
                }
                END { print line }
            ')
            if [ -n "$SLOT_LINE" ]; then
                S_MOD=$(echo "$SLOT_LINE" | awk '{mod=$6; gsub(/[\[\] ]/, "", mod); print mod}')
                S_TIME=$(echo "$SLOT_LINE" | awk '{ts=$1; sub(/^\[/, "", ts); print ts, $2}')
                S_SCORE=$(echo "$SLOT_LINE" | sed -E 's/^.*自检结论:[[:space:]]*//')
                MSG="$MSG
• \`${NET_TARGET_LABEL}\` [\`${S_MOD}\` ${S_TIME} UTC]
  ${S_SCORE}"
            else
                MSG="$MSG
• \`${NET_TARGET_LABEL}\`: 暂无今日记录"
            fi
        done
    fi

fi

# ==========================================================
# 3. 云端版本探针与 OTA 调度模块
# ==========================================================
LOCAL_VER="${AGENT_VERSION:-未知}"
# [时间线对齐] 强制采用绝对 UTC 时间消除多节点的系统偏差
REPORT_UTC_TIME=$(date -u "+%Y-%m-%d %H:%M:%S UTC")

REPO_RAW_URL="https://raw.githubusercontent.com/hotyue/IP-Sentinel/main"
REMOTE_VER=$(curl -s -m 3 "${REPO_RAW_URL}/version.txt" | grep "^AGENT_VERSION=" | cut -d'=' -f2 | tr -d '[:space:]')

MSG="$MSG
----------------------------
🛡️ **系统引擎状态**
⏱️ 战报生成: \`${REPORT_UTC_TIME}\`"

# 根据云端版本一致性自动渲染更新提示面板
if [ -n "$REMOTE_VER" ]; then
    if [ "$REMOTE_VER" != "$LOCAL_VER" ]; then
        MSG="$MSG
当前运行版本: \`v${LOCAL_VER}\`
✨ **发现新版本**: \`v${REMOTE_VER}\` (建议更新)
💡 *系统提示：检测到新版引擎，建议通过中枢控制台执行 OTA 热更新！*"
    else
        MSG="$MSG
当前运行版本: \`v${LOCAL_VER}\` (✅已是最新)
💡 *IP-Sentinel 持续为您守护节点。*
*若本项目对您有帮助，欢迎前往 GitHub 赐予 🌟*"
    fi
else
    MSG="$MSG
当前运行版本: \`v${LOCAL_VER}\`
💡 *IP-Sentinel 持续为您守护节点。*
*若本项目对您有帮助，欢迎前往 GitHub 赐予 🌟*"
fi

# --- [下发 API 载荷] ---
JSON_PAYLOAD=$(jq -n \
  --arg cid "$CHAT_ID" \
  --arg txt "$MSG" \
  --arg cb "manage:${NODE_NAME}" \
  '{
    chat_id: $cid,
    text: $txt,
    parse_mode: "Markdown",
    disable_web_page_preview: true,
    reply_markup: {
      inline_keyboard: [[{"text": "⚙️ 调出该节点控制台", "callback_data": $cb}]]
    }
  }')

RESPONSE=$(curl -s -m 10 -X POST "${TG_API_URL}" \
    -H "Content-Type: application/json" \
    -d "$JSON_PAYLOAD")

if [[ "$RESPONSE" != *"\"ok\":true"* ]]; then
    echo "❌ 战报发送失败！API 响应: $RESPONSE" >> "${INSTALL_DIR}/logs/error.log"
else
    echo "✅ 战报推送成功！"
fi

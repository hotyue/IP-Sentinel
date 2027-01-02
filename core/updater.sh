#!/bin/bash

# ==========================================================
# 脚本名称: updater.sh
# 核心功能: 指纹防惊群错峰轮换、LBS 底层静默分发、深度探针签名防伪
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"
CONFIG_FILE="${CONFIG_FILE:-${INSTALL_DIR}/config.conf}"
UA_TIME_FILE="${INSTALL_DIR}/core/.ua_last_update"

REPO_RAW_URL="https://raw.githubusercontent.com/hotyue/IP-Sentinel/main"

# --- [底层数据链装载] ---
if [ ! -f "$CONFIG_FILE" ]; then
    exit 1
fi
source "$CONFIG_FILE"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"
LOG_FILE="${LOG_FILE:-${INSTALL_DIR}/logs/sentinel.log}"

if [ -f "${SCRIPT_DIR}/net_bind.sh" ]; then
    source "${SCRIPT_DIR}/net_bind.sh"
elif [ -f "${INSTALL_DIR}/core/net_bind.sh" ]; then
    source "${INSTALL_DIR}/core/net_bind.sh"
fi

# --- [全局态势日志系统] ---
log() {
    local local_ver="${AGENT_VERSION:-未知}"
    
    mkdir -p "${INSTALL_DIR}/logs"

    local core_msg=$(printf "[v%-5s] [%-5s] [%-7s] [%s] %s" "$local_ver" "$2" "$1" "$REGION_CODE" "$3")
    # 强制剔除节点宿主机本地时差，严格对齐指挥部 UTC 基准
    echo "[$(date -u '+%Y-%m-%d %H:%M:%S UTC')] $core_msg" >> "$LOG_FILE"

    if command -v logger >/dev/null 2>&1; then
        logger -t ip-sentinel "$core_msg"
    else
        echo "$core_msg"
    fi
}

log "Updater" "INFO " "========== 触发后台静默 OTA 热数据更新 =========="

# ==========================================================
# [网络路由锁定] 多出口容灾拉取器 (按绑定出口依次尝试，全阻断时默认路由兜底)
# ==========================================================
UPDATER_TARGETS=()
if type net_list_targets >/dev/null 2>&1; then
    mapfile -t UPDATER_TARGETS < <(net_list_targets)
fi

updater_fetch() {
    local url="$1"
    local out_file="$2"
    rm -f "$out_file" 2>/dev/null || true

    local spec
    for spec in "${UPDATER_TARGETS[@]}"; do
        [ -z "$spec" ] && continue
        if net_build_curl_args "$spec" "false"; then
            if curl "${NET_CURL_ARGS[@]}" --fail --location --silent --show-error \
                --connect-timeout 8 --max-time 20 --retry 2 --retry-delay 1 \
                --proto '=https' --proto-redir '=https' "$url" -o "$out_file" 2>/dev/null; then
                [ -s "$out_file" ] && return 0
            fi
            rm -f "$out_file" 2>/dev/null || true
        fi
    done

    # 全部绑定出口受阻时 (例如纯 IPv6 绑定拉取 GitHub)，降级默认路由兜底
    if curl --fail --location --silent --show-error \
        --connect-timeout 8 --max-time 20 --retry 2 --retry-delay 1 \
        --proto '=https' --proto-redir '=https' "$url" -o "$out_file" 2>/dev/null && \
        [ -s "$out_file" ]; then
        return 0
    fi
    rm -f "$out_file" 2>/dev/null || true
    return 1
}

# ==========================================================
# [指纹池滚动更新] 错峰调度防惊群风暴算法
# 强制设定 30 天超长冷静期以规避 Github 限流与特征同构
# ==========================================================
NOW=$(date +%s)
LAST_UPDATE=0

if [ -f "$UA_TIME_FILE" ]; then
    LAST_UPDATE=$(cat "$UA_TIME_FILE" | tr -d '\r\n')
fi

if ! [[ "$LAST_UPDATE" =~ ^[0-9]+$ ]]; then
    LAST_UPDATE=0
fi

DIFF=$((NOW - LAST_UPDATE))

if [ "$DIFF" -ge 2592000 ] || [ "$LAST_UPDATE" -eq 0 ]; then
    TMP_UA="/tmp/ip_sentinel_ua.txt"
    updater_fetch "${REPO_RAW_URL}/data/user_agents.txt" "$TMP_UA" || true
    
    if [ -s "$TMP_UA" ]; then
        mv "$TMP_UA" "${INSTALL_DIR}/data/user_agents.txt"
        echo "$NOW" > "$UA_TIME_FILE"
        log "Updater" "INFO " "✅ 设备指纹池 (User-Agents) 30天错峰滚动更新成功"
    else
        log "Updater" "WARN " "❌ UA 池拉取失败，保留本地旧数据防崩溃"
        rm -f "$TMP_UA"
    fi
else
    DAYS_LEFT=$(((2592000 - DIFF) / 86400))
    log "Updater" "INFO " "⏳ 设备指纹池处于 30 天静默期 (剩余约 ${DAYS_LEFT} 天)，跳过拉取"
fi

# ----------------------------------------------------------
# [态势感知热更] 动态注入本土高权热搜及战区 LBS 规则
# ----------------------------------------------------------
TMP_KW="/tmp/ip_sentinel_kw.txt"
updater_fetch "${REPO_RAW_URL}/data/keywords/kw_${REGION_CODE}.txt" "$TMP_KW" || true

if [ -s "$TMP_KW" ]; then
    mv "$TMP_KW" "${INSTALL_DIR}/data/keywords/kw_${REGION_CODE}.txt"
    log "Updater" "INFO " "✅ 区域搜索词库 (kw_${REGION_CODE}) 每日同步成功"
else
    log "Updater" "WARN " "❌ 搜索词库拉取失败，保留本地旧数据防崩溃"
    rm -f "$TMP_KW"
fi

REGION_JSON_FILE=$(find "${INSTALL_DIR}/data/regions" -name "*.json" 2>/dev/null | head -n 1)

if [ -n "$REGION_JSON_FILE" ] && [ -f "$REGION_JSON_FILE" ]; then
    REL_PATH=${REGION_JSON_FILE#*${INSTALL_DIR}/}
    TMP_JSON="/tmp/ip_sentinel_region.json"
    
    updater_fetch "${REPO_RAW_URL}/${REL_PATH}" "$TMP_JSON" || true
    
    if [ -s "$TMP_JSON" ]; then
        mv "$TMP_JSON" "$REGION_JSON_FILE"
        log "Updater" "INFO " "✅ 核心战区规则库 ($REL_PATH) 每日同步成功"
    else
        log "Updater" "WARN " "❌ 战区规则库拉取失败，保留本地旧数据"
        rm -f "$TMP_JSON"
    fi
fi

# ==========================================================
# [固定来源校验] 外置 IPQuality 探针仅通过固定 SHA-256 后更新
# ==========================================================
VERIFY_HELPER="${INSTALL_DIR}/core/ipquality_verify.sh"
PROBE_SCRIPT="${INSTALL_DIR}/core/ip_probe.sh"
if [ ! -s "$VERIFY_HELPER" ]; then
    log "Updater" "WARN " "❌ IPQuality 校验 helper 缺失，跳过探针更新"
else
    # shellcheck disable=SC1090
    source "$VERIFY_HELPER"
    if ipquality_fetch_install_verified updater_fetch \
        "$IPQUALITY_URL" "$IPQUALITY_SHA256" "$PROBE_SCRIPT"; then
        log "Updater" "INFO " "✅ 固定提交的 IPQuality 探针已通过 SHA-256 校验并原子更新"
    else
        log "Updater" "WARN " "❌ 固定 IPQuality 下载或 SHA-256 校验失败，保留旧探针"
    fi
fi

# ==========================================================
# [空间瘦身] 长效健康清理与爆栈预防机制
# ==========================================================
if [ -f "$LOG_FILE" ]; then
    TARGET_CNT=${#UPDATER_TARGETS[@]}
    [ "$TARGET_CNT" -lt 1 ] && TARGET_CNT=1
    KEEP_LINES=$((2000 * TARGET_CNT))
    [ "$KEEP_LINES" -gt 10000 ] && KEEP_LINES=10000
    tail -n "$KEEP_LINES" "$LOG_FILE" > "${LOG_FILE}.tmp"
    mv "${LOG_FILE}.tmp" "$LOG_FILE"
    log "Updater" "INFO " "🧹 系统日志已完成定期清理瘦身 (保留最新 ${KEEP_LINES} 行)"
fi

log "Updater" "INFO " "========== OTA 养料注入与系统维护结束 =========="

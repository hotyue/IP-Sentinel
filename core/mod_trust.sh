#!/bin/bash

# ==========================================================
# 脚本名称: mod_trust.sh
# 核心功能: 动态扫描本地 LBS 冷数据，提取权威白名单，执行流量净化
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"
CONFIG_FILE="${CONFIG_FILE:-${INSTALL_DIR}/config.conf}"
UA_FILE="${INSTALL_DIR}/data/user_agents.txt"
REPO_RAW_URL="https://raw.githubusercontent.com/hotyue/IP-Sentinel/main"

# 解析可选单目标参数 (--target "<proto>|<pub>|<src>|<iface>")
ARG_TARGET_SPEC=""
while [ $# -gt 0 ]; do
    case "$1" in
        --target)
            ARG_TARGET_SPEC="${2:-}"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

# --- [基础环境校验] ---
[ ! -f "$CONFIG_FILE" ] && exit 1
source "$CONFIG_FILE"
INSTALL_DIR="${INSTALL_DIR:-/opt/ip_sentinel}"
UA_FILE="${INSTALL_DIR}/data/user_agents.txt"

REGION=${REGION_CODE:-"US"}
LOG_FILE="${LOG_FILE:-${INSTALL_DIR}/logs/sentinel.log}"

# --- [日志规范化组件] ---
log_msg() {
    local TYPE=$1
    local MSG=$2
    local TIME=$(date -u "+%Y-%m-%d %H:%M:%S UTC")
    local local_ver="${AGENT_VERSION:-未知}"

    mkdir -p "$(dirname "$LOG_FILE")"
    printf "[%s] [v%-5s] [%-5s] [Trust  ] [%s] %s\n" \
        "$TIME" "$local_ver" "$TYPE" "$REGION" "$MSG" | tee -a "$LOG_FILE"
}

# 加载统一多 IP / 双栈网络绑定引擎
if [ -f "${SCRIPT_DIR}/net_bind.sh" ]; then
    source "${SCRIPT_DIR}/net_bind.sh"
elif [ -f "${INSTALL_DIR}/core/net_bind.sh" ]; then
    source "${INSTALL_DIR}/core/net_bind.sh"
else
    echo "缺少网络绑定引擎 net_bind.sh！退出执行。"
    exit 1
fi

# --- [多出口自动调度入口] ---
TOTAL_TARGETS=$(net_target_count)
if [ -z "$ARG_TARGET_SPEC" ] && [ "$TOTAL_TARGETS" -gt 1 ]; then
    log_msg "INFO " "🔀 检测到多出口绑定 (共 ${TOTAL_TARGETS} 个出口，单轮并发上限 ${MAX_PARALLEL_IPS:-4})，启动错峰并发信用净化..."
    net_dispatch_self "${BASH_SOURCE[0]}" "${MAX_PARALLEL_IPS:-4}" "${IPS_SCHEDULED:-false}"
    log_msg "INFO " "🔀 本轮多出口信用净化全部调度完成。"
    exit 0
fi

ACTIVE_TARGET_SPEC="$ARG_TARGET_SPEC"
if [ -z "$ACTIVE_TARGET_SPEC" ]; then
    ACTIVE_TARGET_SPEC=$(net_list_targets | head -n 1)
fi

ALLOW_FALLBACK="true"
[ "$TOTAL_TARGETS" -gt 1 ] && ALLOW_FALLBACK="false"

if ! net_build_curl_args "$ACTIVE_TARGET_SPEC" "$ALLOW_FALLBACK"; then
    log_msg "WARN " "[${NET_TARGET_LABEL}] ⚠️ ${NET_BIND_REASON}，跳过本出口。"
    exit 0
fi

TARGET_LOG_TAG="${NET_TARGET_LABEL}"

# ==========================================================
# 1. 动态获取配置 (拓扑自适应与兜底机制)
# ==========================================================
# 利用 find 穿透多级子目录，自动抓取安装时落地的专属 json 文件
REGION_JSON_FILE=$(find "${INSTALL_DIR}/data/regions" -name "*.json" 2>/dev/null | head -n 1)

# [容灾兜底] 如果本地 json 异常，回退拉取云端通用大区配置
if [ -z "$REGION_JSON_FILE" ] || [ ! -f "$REGION_JSON_FILE" ]; then
    REGION_JSON_FILE="${INSTALL_DIR}/data/regions/${REGION}.json"
    mkdir -p "${INSTALL_DIR}/data/regions"
    curl "${NET_CURL_ARGS[@]}" -sL "${REPO_RAW_URL}/data/regions/${REGION}.json" -o "$REGION_JSON_FILE"
fi

# 解析安全网址数组
if [ -f "$REGION_JSON_FILE" ]; then
    if command -v jq >/dev/null 2>&1; then
        mapfile -t TRUST_URLS < <(jq -r '.trust_module.white_urls[]' "$REGION_JSON_FILE" 2>/dev/null)
    else
        log_msg "WARN " "[${TARGET_LOG_TAG}] 系统未安装 jq，白名单解析降级为兜底模式。"
        TRUST_URLS=()
    fi
fi

# [极限容灾] 提供国际通用无害白名单防全盘崩溃
if [ ${#TRUST_URLS[@]} -eq 0 ]; then
    TRUST_URLS=("https://en.wikipedia.org/wiki/Special:Random" "https://www.apple.com/" "https://www.microsoft.com/")
fi

# ==========================================================
# 2. 锁定单次会话指纹 (Hash-Seeded Persona)
# ==========================================================
if [ -f "$UA_FILE" ]; then
    mapfile -t UA_POOL < <(grep -v '^$' "$UA_FILE")
    TOTAL_UA=${#UA_POOL[@]}
    
    if [ "$TOTAL_UA" -gt 0 ]; then
        # 每个绑定出口以自身公网 IP 作为哈希种子，防范 NAT 及多 IP 指纹同质化特征
        SEED="${NET_TARGET_HASH}"
        
        # 构建当前节点的固定设备组映射
        IDX1=$(( SEED % TOTAL_UA ))
        IDX2=$(( (SEED * 17) % TOTAL_UA ))
        IDX3=$(( (SEED * 31) % TOTAL_UA ))
        
        MY_UA_POOL=("${UA_POOL[$IDX1]}" "${UA_POOL[$IDX2]}" "${UA_POOL[$IDX3]}")
        
        # 模拟真实的家庭多设备环境进行会话隔离
        CURRENT_UA=${MY_UA_POOL[$RANDOM % 3]}
    else
        CURRENT_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    fi
else
    CURRENT_UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
fi

# ==========================================================
# 3. 执行流量净化行动
# ==========================================================
log_msg "START" "[${TARGET_LOG_TAG}] ========== 启动区域 IP 信用净化会话 =========="
log_msg "INFO " "[${TARGET_LOG_TAG}] 已载入 [${REGION}] 区域白名单，配置库条目: ${#TRUST_URLS[@]} 个"
log_msg "INFO " "[${TARGET_LOG_TAG}] 已锁定本地伪装指纹: $(echo $CURRENT_UA | cut -d' ' -f1-2)..."

# -----------------------------------------------------------
# [v4.1.6] Cookie 持久化身份库 (Trust 按出口专属物理隔离)
# 消除无记忆爬虫特征，积累顶级 CDN 的访客信誉分
# -----------------------------------------------------------
COOKIE_DIR="${INSTALL_DIR}/data/cookies"
mkdir -p "$COOKIE_DIR"

NODE_HASH="${NET_TARGET_HASH}"
COOKIE_FILE="${COOKIE_DIR}/trust_${NODE_HASH}.txt"

# [互斥锁] 防止同一出口并发净化导致 Cookie 文件读写冲突 (多出口互不阻塞)
LOCK_FILE="${COOKIE_FILE}.lock"
exec 200>"$LOCK_FILE"
flock -n 200 || {
    log_msg "WARN " "[${TARGET_LOG_TAG}] 检测到该出口已有 Trust 会话运行，跳过本轮。"
    exit 0
}

# 定期清理废弃 Cookie，防爆栈
find "$COOKIE_DIR" -type f -name "trust_*.txt" -mtime +14 -delete 2>/dev/null || true

# ----------------------------------------------------------
# 网络锚定与协议自适应 (由 net_bind.sh 统一构造)
# ----------------------------------------------------------
if [ "$NET_BIND_STATUS" == "fallback" ]; then
    log_msg "WARN " "[${TARGET_LOG_TAG}] ${NET_BIND_REASON}"
else
    log_msg "INFO " "[${TARGET_LOG_TAG}] 底层路由锁定: ${NET_BIND_REASON}"
fi

STEP_COUNT=$((RANDOM % 4 + 3))
SUCCESS_INJECT=0

for ((i=1; i<=STEP_COUNT; i++)); do
    TARGET_URL=${TRUST_URLS[$((RANDOM % ${#TRUST_URLS[@]}))]}
    
    # [v4.1.6] 统一数组化执行、挂载持久化 Cookie (-b -c) 并精准捕获底层死因
    HTTP_CODE=$(curl "${NET_CURL_ARGS[@]}" \
        -b "$COOKIE_FILE" -c "$COOKIE_FILE" -A "$CURRENT_UA" \
        -H "Accept: text/html,application/xhtml+xml;q=0.9,image/avif,image/webp,*/*;q=0.8" \
        -H "Accept-Language: en-US,en;q=0.9" \
        -H "Sec-Fetch-Dest: document" \
        -H "Sec-Fetch-Mode: navigate" \
        -H "Upgrade-Insecure-Requests: 1" \
        --compressed \
        -s -L -o /dev/null -w "%{http_code}" -m 15 "$TARGET_URL")
    CURL_EXIT=$?

    # [v4.1.6 修复] 精准错误码映射，防空值塌陷
    if [ $CURL_EXIT -ne 0 ]; then
        case $CURL_EXIT in
            6)  HTTP_CODE="ERR_DNS" ;;
            7)  HTTP_CODE="ERR_CONN" ;;
            28) HTTP_CODE="ERR_TIMEOUT" ;;
            35) HTTP_CODE="ERR_TLS" ;;
            56) HTTP_CODE="ERR_RESET" ;;
            *)  HTTP_CODE="ERR_${CURL_EXIT}" ;;
        esac
        log_msg "WARN " "[${TARGET_LOG_TAG}] 动作[$i/$STEP_COUNT]异常 | 底层错误: $HTTP_CODE | 阻拦: ${TARGET_URL:0:40}..."
    else
        # 扩大 HTTP 状态码容错区间：包含各大骨干 CDN 常见的 20x 及 30x 状态转移
        if [[ "$HTTP_CODE" =~ ^[23] ]]; then
            log_msg "EXEC " "[${TARGET_LOG_TAG}] 动作[$i/$STEP_COUNT]完成 | 状态: $HTTP_CODE | 注入: ${TARGET_URL:0:40}..."
            ((SUCCESS_INJECT++))
        else
            log_msg "WARN " "[${TARGET_LOG_TAG}] 动作[$i/$STEP_COUNT]异常 | 状态: $HTTP_CODE | 阻拦: ${TARGET_URL:0:40}..."
        fi
    fi

    # [v4.1.6] 泊松长尾生物钟拉伸，模拟人类真实阅读扫视习惯
    if [ $i -lt $STEP_COUNT ]; then
        SLEEP_DICE=$((RANDOM % 100))
        if [ $SLEEP_DICE -lt 45 ]; then
            SLEEP_TIME=$((8 + RANDOM % 13))    # 8 - 20s (45%)
        elif [ $SLEEP_DICE -lt 80 ]; then
            SLEEP_TIME=$((20 + RANDOM % 41))   # 20 - 60s (35%)
        elif [ $SLEEP_DICE -lt 95 ]; then
            SLEEP_TIME=$((60 + RANDOM % 121))  # 60 - 180s (15%)
        else
            SLEEP_TIME=$((180 + RANDOM % 300)) # 180 - 480s (5%)
        fi
        log_msg "WAIT " "[${TARGET_LOG_TAG}] 正在浏览本地高权重页面，模拟停留 ${SLEEP_TIME}s..."
        sleep "$SLEEP_TIME"
    fi
done

# ==========================================================
# 4. 结论判定与输出
# ==========================================================
if [ "$SUCCESS_INJECT" -ge $((STEP_COUNT / 2)) ]; then
    log_msg "SCORE" "[${TARGET_LOG_TAG}] 自检结论: ✅ 信用净化完成 (已成功注入 $SUCCESS_INJECT 条无害流量)"
else
    log_msg "SCORE" "[${TARGET_LOG_TAG}] 自检结论: ❌ 净化受阻 (部分站点拦截或网络超时)"
fi

log_msg "END  " "[${TARGET_LOG_TAG}] ========== 会话结束，释放进程 =========="
log_msg "INFO " "[${TARGET_LOG_TAG}] 系统级调度完毕，信任因子持续积累中..."
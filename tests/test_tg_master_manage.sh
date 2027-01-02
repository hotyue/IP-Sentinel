#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MASTER_SCRIPT="$SCRIPT_DIR/../master/tg_master.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/master"
LOG_FILE="$TMP_ROOT/curl_calls.log"
NEXT_ID_FILE="$TMP_ROOT/next_id"
echo "54" > "$NEXT_ID_FILE"

cat > "$TMP_ROOT/bin/curl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$LOG_FILE"
if [[ "\$*" == *"/sendMessage"* ]]; then
    id=\$(cat "$NEXT_ID_FILE")
    echo \$((id + 1)) > "$NEXT_ID_FILE"
    printf '{"ok":true,"result":{"message_id":%s}}\n' "\$id"
else
    printf '{"ok":true,"result":true}\n'
fi
STUB
chmod +x "$TMP_ROOT/bin/curl"

# Extract render_ui() and the manage:* handler block directly from tg_master.sh
RENDER_UI_DEF="$(awk '/^render_ui\(\) \{/,/^\}/' "$MASTER_SCRIPT")"
MANAGE_BLOCK="$(awk '/^[[:space:]]+manage:\*\)$/{flag=1; next} flag && /^[[:space:]]+;;$/{exit} flag' "$MASTER_SCRIPT")"

[ -n "$RENDER_UI_DEF" ] || { echo "failed to extract render_ui"; exit 1; }
[ -n "$MANAGE_BLOCK" ] || { echo "failed to extract manage:* block"; exit 1; }

run_manage_case() {
    local case_name="$1"
    local clicked_msg_id="$2"
    local existing_last_ui="$3"  # "__MISSING__" means remove file

    : > "$LOG_FILE"
    if [ "$existing_last_ui" = "__MISSING__" ]; then
        rm -f "$TMP_ROOT/master/.last_ui_id"
    else
        printf '%s\n' "$existing_last_ui" > "$TMP_ROOT/master/.last_ui_id"
    fi

    (
        export PATH="$TMP_ROOT/bin:$PATH"
        MASTER_DIR="$TMP_ROOT/master"
        TG_TOKEN="test-token"
        IS_OFFICIAL_GATEWAY="false"
        CHAT_ID="123456"
        TEXT="manage:node-1"
        MSG_ID="$clicked_msg_id"

        db_exec() {
            if [[ "$1" == *"node_alias"* ]]; then
                echo "Test-Node"
            else
                echo "true|true|true|192.0.2.1|2026-12-30 12:00:00"
            fi
        }

        eval "$RENDER_UI_DEF"
        eval "$MANAGE_BLOCK"
    )

    echo "=== $case_name ==="
    cat "$LOG_FILE"
}

# Case 1: Clicked from a report/log/quality card (MSG_ID=52 != .last_ui_id=50)
run_manage_case "report_card_preserved" "52" "50"
if grep -q "message_id=52" "$LOG_FILE"; then
    echo "FAIL: report card (52) must not be deleted or stripped"
    exit 1
fi
grep -q "deleteMessage.*message_id=50" "$LOG_FILE" || { echo "FAIL: previous menu (50) should be cleaned up"; exit 1; }
grep -q "/sendMessage" "$LOG_FILE" || { echo "FAIL: new manage panel should be sent"; exit 1; }
[ "$(cat "$TMP_ROOT/master/.last_ui_id")" = "54" ] || { echo "FAIL: .last_ui_id should be 54"; exit 1; }

# Case 2: Clicked from the current menu panel (MSG_ID=54 == .last_ui_id=54)
run_manage_case "menu_panel_replaced" "54" "54"
grep -q "deleteMessage.*message_id=54" "$LOG_FILE" || { echo "FAIL: current menu panel (54) should be deleted"; exit 1; }
[ "$(cat "$TMP_ROOT/master/.last_ui_id")" = "55" ] || { echo "FAIL: .last_ui_id should be 55"; exit 1; }

# Case 3: .last_ui_id does not exist (MSG_ID=52)
run_manage_case "missing_last_ui_id" "52" "__MISSING__"
if grep -q "message_id=52" "$LOG_FILE"; then
    echo "FAIL: clicked message (52) must not be deleted when .last_ui_id is missing"
    exit 1
fi
[ "$(cat "$TMP_ROOT/master/.last_ui_id")" = "56" ] || { echo "FAIL: .last_ui_id should be 56"; exit 1; }

# Case 4: .last_ui_id is empty (MSG_ID=52)
run_manage_case "empty_last_ui_id" "52" ""
if grep -q "message_id=52" "$LOG_FILE"; then
    echo "FAIL: clicked message (52) must not be deleted when .last_ui_id is empty"
    exit 1
fi
[ "$(cat "$TMP_ROOT/master/.last_ui_id")" = "57" ] || { echo "FAIL: .last_ui_id should be 57"; exit 1; }

echo "tg_master manage regression tests passed!"

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck disable=SC1091
source "${ROOT_DIR}/core/ipquality_verify.sh"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
CORE_DIR="${TMP_ROOT}/core"
mkdir -p "$CORE_DIR"
DEST="${CORE_DIR}/ip_probe.sh"
printf '%s' 'previous verified probe' > "$DEST"
chmod 700 "$DEST"

GOOD_PAYLOAD='verified updater fixture bytes'
GOOD_HASH=$(printf '%s' "$GOOD_PAYLOAD" | sha256sum | awk '{print $1}')
MOCK_MODE=good
MOCK_PAYLOAD="$GOOD_PAYLOAD"
FETCH_RECORD="${TMP_ROOT}/fetch-record"

mock_updater_fetch() {
    local url="$1"
    local output="$2"
    [[ "$url" == https://example.invalid/pinned/ip.sh ]] || return 2
    printf '%s|%s\n' "$output" "$(stat -c '%a' "$(dirname "$output")")" > "$FETCH_RECORD"
    [[ "$MOCK_MODE" != fail ]] || return 22
    printf '%s' "$MOCK_PAYLOAD" > "$output"
}

assert_old_probe_preserved() {
    [[ "$(cat "$DEST")" == 'previous verified probe' ]] || {
        echo "FAIL: old probe was changed after rejected update" >&2
        exit 1
    }
}

assert_no_update_directory() {
    if compgen -G "${CORE_DIR}/.ipquality-update.*" >/dev/null; then
        echo "FAIL: private update directory was not cleaned up" >&2
        exit 1
    fi
}

# Successful update: only the verified bytes replace the old file, staged in a private core-local directory.
ipquality_fetch_install_verified mock_updater_fetch \
    'https://example.invalid/pinned/ip.sh' "$GOOD_HASH" "$DEST"
[[ "$(cat "$DEST")" == "$GOOD_PAYLOAD" ]]
[[ "$(sha256sum "$DEST" | awk '{print $1}')" == "$GOOD_HASH" ]]
[[ "$(stat -c '%a' "$DEST")" == '700' ]]
IFS='|' read -r FETCHED_PATH STAGING_MODE < "$FETCH_RECORD"
[[ "$FETCHED_PATH" == "$CORE_DIR"/.ipquality-update.*/ip_probe.sh ]]
[[ "$STAGING_MODE" == '700' ]]
assert_no_update_directory

# Wrong content / hash mismatch: preserve the current destination byte-for-byte.
printf '%s' 'previous verified probe' > "$DEST"
MOCK_MODE=good
MOCK_PAYLOAD='tampered fixture bytes'
if ipquality_fetch_install_verified mock_updater_fetch \
    'https://example.invalid/pinned/ip.sh' "$GOOD_HASH" "$DEST"; then
    echo 'FAIL: expected wrong hash to be rejected' >&2
    exit 1
fi
assert_old_probe_preserved
assert_no_update_directory

# HTML error page is rejected by the pinned hash and leaves the old probe intact.
MOCK_PAYLOAD='<!doctype html><html><body>upstream error</body></html>'
if ipquality_fetch_install_verified mock_updater_fetch \
    'https://example.invalid/pinned/ip.sh' "$GOOD_HASH" "$DEST"; then
    echo 'FAIL: expected HTML response to be rejected' >&2
    exit 1
fi
assert_old_probe_preserved
assert_no_update_directory

# Fetch failure also preserves the old probe and cleans the private staging directory.
MOCK_MODE=fail
if ipquality_fetch_install_verified mock_updater_fetch \
    'https://example.invalid/pinned/ip.sh' "$GOOD_HASH" "$DEST"; then
    echo 'FAIL: expected download failure' >&2
    exit 1
fi
assert_old_probe_preserved
assert_no_update_directory

printf '%s\n' 'PASS: updater installs verified bytes atomically and preserves old probe on hash, HTML, and fetch failures'

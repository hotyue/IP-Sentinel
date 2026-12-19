#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
# shellcheck disable=SC1091
source "${ROOT_DIR}/core/ipquality_verify.sh"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
mkdir -p "${TMP_ROOT}/bin"

cat > "${TMP_ROOT}/bin/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${FAKE_CURL_MODE:-good}" == "fail" ]]; then
    exit 22
fi
output=""
while (($#)); do
    case "$1" in
        --output)
            output="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done
[[ -n "$output" ]]
printf '%s' "${FAKE_CURL_PAYLOAD:?}" > "$output"
MOCK_CURL
chmod +x "${TMP_ROOT}/bin/curl"

PATH="${TMP_ROOT}/bin:${PATH}"
export PATH
GOOD_PAYLOAD='reviewed fixture bytes'
BAD_PAYLOAD='xykt malicious fixture'
GOOD_HASH=$(printf '%s' "$GOOD_PAYLOAD" | sha256sum | awk '{print $1}')
IPQUALITY_SHA256="$GOOD_HASH"
IPQUALITY_URL='https://example.invalid/pinned/ip.sh'

# A valid cached artifact is reused without contacting curl.
DEST="${TMP_ROOT}/cached.sh"
printf '%s' "$GOOD_PAYLOAD" > "$DEST"
FAKE_CURL_MODE=fail
export FAKE_CURL_MODE
ipquality_ensure_script "$DEST"

# An invalid cache is replaced only by the expected pinned bytes.
printf '%s' 'tampered cache' > "$DEST"
FAKE_CURL_MODE=good
FAKE_CURL_PAYLOAD="$GOOD_PAYLOAD"
export FAKE_CURL_PAYLOAD
ipquality_ensure_script "$DEST"
[[ "$(cat "$DEST")" == "$GOOD_PAYLOAD" ]]
[[ "$(stat -c '%a' "$DEST")" == '700' ]]

# A marker string alone does not pass verification; the old file is preserved.
printf '%s' 'existing verified copy' > "$DEST"
FAKE_CURL_PAYLOAD="$BAD_PAYLOAD"
if ipquality_download_verified_file "$IPQUALITY_URL" "$GOOD_HASH" "$DEST"; then
    echo 'expected mismatched payload to fail verification' >&2
    exit 1
fi
[[ "$(cat "$DEST")" == 'existing verified copy' ]]

# Download failures and non-HTTPS URLs fail closed without replacing the old file.
FAKE_CURL_MODE=fail
if ipquality_download_verified_file "$IPQUALITY_URL" "$GOOD_HASH" "$DEST"; then
    echo 'expected download failure' >&2
    exit 1
fi
if ipquality_download_verified_file 'http://example.invalid/ip.sh' "$GOOD_HASH" "$DEST"; then
    echo 'expected non-HTTPS URL to be rejected' >&2
    exit 1
fi
[[ "$(cat "$DEST")" == 'existing verified copy' ]]

printf '%s\n' 'PASS: cached hash, pinned replacement, bad hash, download failure, HTTPS enforcement, and preservation checks'

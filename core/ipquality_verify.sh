#!/usr/bin/env bash
# Fetch only the reviewed IPQuality artifact. Update the commit and checksum together.
IPQUALITY_COMMIT="a859d1aceac4142ddea5fa0b65574bc17af4c732"
IPQUALITY_SHA256="f8d938b0ac346312a302962dcea88ce346b99cb14a89aa2d9f686936793f9a52"
IPQUALITY_URL="https://raw.githubusercontent.com/xykt/IPQuality/${IPQUALITY_COMMIT}/ip.sh"

ipquality_verify_sha256() {
    local file="$1"
    local expected="$2"
    local actual

    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || return 2
    [ -s "$file" ] || return 1
    actual=$(sha256sum -- "$file" 2>/dev/null | awk '{print $1}') || return 1
    [ "$actual" = "$expected" ]
}

ipquality_download_verified_file() {
    local url="$1"
    local expected="$2"
    local destination="$3"
    shift 3
    local destination_dir
    local tmp_file
    local -a curl_options=("$@")

    [[ "$url" == https://* ]] || return 2
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || return 2
    [ -n "$destination" ] || return 2

    destination_dir=$(dirname -- "$destination") || return 1
    mkdir -p -- "$destination_dir" || return 1
    tmp_file=$(mktemp "${destination}.tmp.XXXXXX") || return 1

    if ! curl "${curl_options[@]}" --fail --silent --show-error --location \
        --connect-timeout 10 --max-time 60 \
        --proto '=https' --proto-redir '=https' \
        --output "$tmp_file" "$url"; then
        rm -f -- "$tmp_file"
        return 1
    fi

    if ! ipquality_verify_sha256 "$tmp_file" "$expected"; then
        rm -f -- "$tmp_file"
        return 1
    fi

    if ! chmod 700 "$tmp_file" || ! mv -f -- "$tmp_file" "$destination"; then
        rm -f -- "$tmp_file"
        return 1
    fi
}

ipquality_fetch_install_verified() {
    local fetcher="$1"
    local url="$2"
    local expected="$3"
    local destination="$4"
    local destination_dir tmp_dir tmp_file

    [[ "$url" == https://* ]] || return 2
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || return 2
    declare -F "$fetcher" >/dev/null 2>&1 || return 2
    [ -n "$destination" ] || return 2

    destination_dir=$(dirname -- "$destination") || return 1
    mkdir -p -- "$destination_dir" || return 1
    tmp_dir=$(umask 077; mktemp -d -- "${destination_dir}/.ipquality-update.XXXXXX") || return 1
    chmod 700 -- "$tmp_dir" || { rm -rf -- "$tmp_dir"; return 1; }
    tmp_file="${tmp_dir}/ip_probe.sh"

    # The fetcher only writes inside this private directory, on the same filesystem as destination.
    if ! (umask 077; "$fetcher" "$url" "$tmp_file"); then
        rm -rf -- "$tmp_dir"
        return 1
    fi
    if ! ipquality_verify_sha256 "$tmp_file" "$expected"; then
        rm -rf -- "$tmp_dir"
        return 1
    fi
    if ! chmod 700 -- "$tmp_file" || ! mv -f -- "$tmp_file" "$destination"; then
        rm -rf -- "$tmp_dir"
        return 1
    fi

    rm -rf -- "$tmp_dir"
    return 0
}

ipquality_ensure_script() {
    local destination="$1"
    if (($# > 1)); then
        shift
    fi
    local -a curl_options=("$@")

    [ -n "$destination" ] || return 2
    if [ -f "$destination" ] && [ ! -L "$destination" ] && \
        ipquality_verify_sha256 "$destination" "$IPQUALITY_SHA256"; then
        return 0
    fi

    ipquality_download_verified_file \
        "$IPQUALITY_URL" "$IPQUALITY_SHA256" "$destination" "${curl_options[@]}"
}

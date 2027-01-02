#!/bin/sh
# Lightweight keys-only script for OpenWrt / busybox / other limited environments.
# curl -fsSL https://raw.githubusercontent.com/megapro17/s/refs/heads/master/2.sh | sh
# Updates ~/.ssh/authorized_keys from https://github.com/megapro17.keys.
set -eu
umask 077

keys_url='https://github.com/megapro17.keys'

if command -v curl >/dev/null 2>&1; then
    keys=$(curl -fsSL --connect-timeout 10 --max-time 30 "$keys_url") || {
        echo "Failed to download keys" >&2
        exit 1
    }
elif command -v wget >/dev/null 2>&1; then
    keys=$(wget -q -O - -T 30 "$keys_url") || {
        echo "Failed to download keys" >&2
        exit 1
    }
elif command -v uclient-fetch >/dev/null 2>&1; then
    keys=$(uclient-fetch -q -T 30 -O - "$keys_url") || {
        echo "Failed to download keys" >&2
        exit 1
    }
else
    echo "Need curl, wget or uclient-fetch" >&2
    exit 1
fi

keys=$(printf '%s\n' "$keys" | tr -d '\r' | grep -E '^(ssh-|ecdsa-|sk-)' || true)
if [ -z "$keys" ]; then
    echo "Empty key list" >&2
    exit 1
fi

home_dir="${HOME:-/root}"
ssh_dir="$home_dir/.ssh"
auth_file="$ssh_dir/authorized_keys"

ensure_mode() {
    path=$1
    want=$2
    [ -e "$path" ] || return 0
    mode=$(stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path" 2>/dev/null || true)
    if [ -n "$mode" ] && [ "$mode" != "$want" ]; then
        chmod "$want" "$path"
    fi
}

if [ ! -d "$ssh_dir" ]; then
    mkdir -p "$ssh_dir"
fi
ensure_mode "$ssh_dir" 700

current=''
if [ -f "$auth_file" ]; then
    current=$(cat "$auth_file")
fi

if [ "$current" = "$keys" ]; then
    echo "Keys up to date: $auth_file"
else
    printf '%s\n' "$keys" > "$auth_file"
    echo "Keys updated: $auth_file"
fi
ensure_mode "$auth_file" 600

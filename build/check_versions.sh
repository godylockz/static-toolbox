#!/usr/bin/env bash
set -euo pipefail

ROOT_DIRECTORY=$(cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=build/versions.env
source "${ROOT_DIRECTORY}/build/versions.env"
# shellcheck source=toolchain/versions.env
source "${ROOT_DIRECTORY}/toolchain/versions.env"

curl_page() {
    local attempt page
    for attempt in 1 2 3; do
        # Discard failed responses so partial bodies cannot affect version parsing.
        if page=$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --fail --location --silent --show-error --connect-timeout 10 --max-time 30 "$1"); then
            printf '%s\n' "$page"
            return
        fi
        if (( attempt < 3 )); then
            sleep "$attempt"
        fi
    done
    return 2
}

git_tags() {
    local attempt tags
    for attempt in 1 2 3; do
        if tags=$(GIT_TERMINAL_PROMPT=0 timeout --kill-after=5s 30s \
            git ls-remote --tags "$1" "$2"); then
            printf '%s\n' "$tags"
            return
        fi
        if (( attempt < 3 )); then
            sleep "$attempt"
        fi
    done
    return 2
}

version_from_text() {
    local matches
    if ! matches=$(grep -Eo "$2" <<<"$1"); then
        return 2
    fi
    sed -E "$3" <<<"$matches" | LC_ALL=C sort -Vu | tail -1
}

check_version() {
    local name=$1
    local pinned=$2
    local current=$3

    if [[ $pinned == "$current" ]]; then
        printf -- "- %s: \`%s\` (current)\n" "$name" "$pinned"
    else
        printf -- "- %s: pinned \`%s\`, current \`%s\`\n" "$name" "$pinned" "$current"
        stale=1
    fi
}

check_source() {
    local name=$1 pinned=$2 url=$3 pattern=$4 transform=$5
    local data current
    if [[ $# -eq 6 ]]; then
        if ! data=$(git_tags "$url" "$6"); then
            lookup_error "$name" "$pinned" "$url"
            return
        fi
    elif ! data=$(curl_page "$url"); then
        lookup_error "$name" "$pinned" "$url"
        return
    fi

    if current=$(version_from_text "$data" "$pattern" "$transform") && [[ -n $current ]]; then
        check_version "$name" "$pinned" "$current"
    else
        lookup_error "$name" "$pinned" "$url"
    fi
}

lookup_error() {
    printf -- "- %s: pinned \`%s\`, **lookup failed** (%s)\n" "$1" "$2" "$3"
    printf 'Unable to resolve the current %s version from %s.\n' "$1" "$3" >&2
    lookup_failed=1
}

stale=0
lookup_failed=0
printf '# Static source version check\n\n'
check_source Nmap "$NMAP_VERSION" https://nmap.org/dist/ \
    'nmap-[0-9]+([.][0-9]+)+[.]tar[.]bz2' 's/^nmap-//; s/[.]tar[.]bz2$//'
check_source tcpdump "$TCPDUMP_VERSION" https://www.tcpdump.org/release/ \
    'tcpdump-[0-9]+([.][0-9]+)+[.]tar[.]xz' 's/^tcpdump-//; s/[.]tar[.]xz$//'
check_source libpcap "$LIBPCAP_VERSION" https://www.tcpdump.org/release/ \
    'libpcap-[0-9]+([.][0-9]+)+[.]tar[.]xz' 's/^libpcap-//; s/[.]tar[.]xz$//'
check_source OpenSSH "$OPENSSH_VERSION" https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/ \
    'openssh-[0-9]+([.][0-9]+)+p[0-9]+[.]tar[.]gz' 's/^openssh-//; s/[.]tar[.]gz$//'
check_source OpenSSL "$OPENSSL_VERSION" https://github.com/openssl/openssl.git \
    'refs/tags/openssl-[0-9]+([.][0-9]+)+(\^\{\})?$' \
    's#^refs/tags/openssl-##; s/\^\{\}$//' 'refs/tags/openssl-*'
# zlib's four-component tags are development snapshots.
check_source zlib "$ZLIB_VERSION" https://github.com/madler/zlib.git \
    'refs/tags/v[0-9]+[.][0-9]+([.][0-9]+)?(\^\{\})?$' \
    's#^refs/tags/v##; s/\^\{\}$//' 'refs/tags/v*'
check_source socat "$SOCAT_VERSION" "$SOCAT_GIT_URL" \
    'refs/tags/tag-[0-9]+([.][0-9]+)+(\^\{\})?$' \
    's#^refs/tags/tag-##; s/\^\{\}$//' 'refs/tags/tag-*'
check_source GDB "$GDB_VERSION" https://ftp.gnu.org/gnu/gdb/ \
    'gdb-[0-9]+([.][0-9]+)+[.]tar[.]xz' 's/^gdb-//; s/[.]tar[.]xz$//'
check_source GMP "$GMP_VERSION" https://ftp.gnu.org/gnu/gmp/ \
    'gmp-[0-9]+([.][0-9]+)+[.]tar[.]xz' 's/^gmp-//; s/[.]tar[.]xz$//'
check_source MPFR "$MPFR_VERSION" https://www.mpfr.org/mpfr-current/ \
    'mpfr-[0-9]+([.][0-9]+)+[.]tar[.]xz' 's/^mpfr-//; s/[.]tar[.]xz$//'
check_source strace "$STRACE_VERSION" https://strace.io/files/ \
    'href="[0-9]+([.][0-9]+)+/' 's/^href="//; s#/$##'
check_source tcpreplay "$TCPREPLAY_VERSION" https://github.com/appneta/tcpreplay.git \
    'refs/tags/v[0-9]+([.][0-9]+)+(\^\{\})?$' \
    's#^refs/tags/v##; s/\^\{\}$//' 'refs/tags/v*'
check_source "musl cross-toolchain" "$TOOLCHAIN_RELEASE" https://github.com/cross-tools/musl-cross.git \
    'refs/tags/[0-9]+(\^\{\})?$' 's#^refs/tags/##; s/\^\{\}$//' 'refs/tags/[0-9]*'

if (( lookup_failed )); then
    exit 2
fi
exit "$stale"

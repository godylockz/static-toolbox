#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/project/build" "$test_dir/project/toolchain"
cp "$root/build/check_versions.sh" "$test_dir/project/build/"

# The fixture pins stay independent of both the checkout and the host.
cat >"$test_dir/project/build/versions.env" <<'EOF'
NMAP_VERSION=7.9
TCPDUMP_VERSION=4.9
LIBPCAP_VERSION=1.9
OPENSSH_VERSION=9.9p2
OPENSSL_VERSION=3.9.0
ZLIB_VERSION=1.9
SOCAT_VERSION=1.8.0.0
SOCAT_GIT_URL=https://repo.or.cz/socat.git
GDB_VERSION=15.9
GMP_VERSION=6.9
MPFR_VERSION=4.9
STRACE_VERSION=6.9
TCPREPLAY_VERSION=4.9
EOF
printf 'TOOLCHAIN_RELEASE=20260101\n' >"$test_dir/project/toolchain/versions.env"

cat >"$test_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_CURL_LOG"
url=${!#}
if [[ $url == https://nmap.org/dist/ ]]; then
    case "$MOCK_SCENARIO" in
        http-empty|mixed-error) printf '<html>Maintenance</html>\n'; exit 0 ;;
        http-failure) printf 'nmap-999.0.tar.bz2\n'; exit 22 ;;
        http-retry)
            count=$(grep -Fc "$url" "$MOCK_CURL_LOG")
            if (( count < 3 )); then
                printf 'nmap-999.0.tar.bz2\n'
                if (( count == 1 )); then exit 6; else exit 56; fi
            fi ;;
        stale) printf 'nmap-7.10.tar.bz2\n' ;;
    esac
fi
case "$url" in
    https://nmap.org/dist/)
        printf 'nmap-7.9.tar.bz2 nmap-7.8.tar.bz2 nmap-999.0-rc1.tar.bz2\n' ;;
    https://www.tcpdump.org/release/)
        printf 'tcpdump-4.9.tar.xz libpcap-1.9.tar.xz\n' ;;
    https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/)
        if [[ $MOCK_SCENARIO == stale || $MOCK_SCENARIO == mixed-error ]]; then
            printf 'openssh-9.9p10.tar.gz\n'
        fi
        printf 'openssh-9.9p2.tar.gz openssh-9.9p1.tar.gz\n' ;;
    https://ftp.gnu.org/gnu/gdb/) printf 'gdb-15.9.tar.xz\n' ;;
    https://ftp.gnu.org/gnu/gmp/) printf 'gmp-6.9.tar.xz\n' ;;
    https://www.mpfr.org/mpfr-current/) printf 'mpfr-4.9.tar.xz\n' ;;
    https://strace.io/files/)
        printf '<a href="6.9/">6.9</a> <a href="999.0rc1/">preview</a>\n' ;;
    *) printf 'Unexpected URL: %s\n' "$url" >&2; exit 99 ;;
esac
EOF

cat >"$test_dir/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == ls-remote && $2 == --tags && $GIT_TERMINAL_PROMPT == 0 ]]
url=$3
printf '%s\n' "$url" >>"$MOCK_GIT_LOG"
if [[ $url == https://github.com/openssl/openssl.git ]]; then
    case "$MOCK_SCENARIO" in
        git-empty) exit 0 ;;
        git-failure) printf 'bad\trefs/tags/openssl-999.0\n'; exit 128 ;;
        git-retry)
            count=$(grep -Fc "$url" "$MOCK_GIT_LOG")
            if (( count < 2 )); then exit 128; fi ;;
    esac
fi
case "$url" in
    https://github.com/openssl/openssl.git)
        printf 'abc\trefs/tags/openssl-3.9.0\n'
        printf 'abc\trefs/tags/openssl-3.9.0^{}\n'
        printf 'abc\trefs/tags/openssl-999.0-rc1\n' ;;
    https://repo.or.cz/socat.git)
        printf 'abc\trefs/tags/tag-1.8.0.0\nabc\trefs/tags/tag-999.0-beta1\n' ;;
    https://github.com/madler/zlib.git)
        printf 'abc\trefs/tags/v1.9\nabc\trefs/tags/v999.0.0.1\n' ;;
    https://github.com/appneta/tcpreplay.git)
        printf 'abc\trefs/tags/v4.9\nabc\trefs/tags/v999.0-rc1\n' ;;
    https://github.com/cross-tools/musl-cross.git)
        printf 'abc\trefs/tags/20260101\nabc\trefs/tags/20269999-rc1\n' ;;
    *) printf 'Unexpected repository: %s\n' "$url" >&2; exit 99 ;;
esac
EOF

printf '#!/usr/bin/env bash\nexit 0\n' >"$test_dir/bin/sleep"
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export MOCK_CURL_LOG="$test_dir/curl.log" MOCK_GIT_LOG="$test_dir/git.log"
tools=(Nmap tcpdump libpcap OpenSSH OpenSSL zlib socat GDB GMP MPFR strace tcpreplay 'musl cross-toolchain')

run_check() {
    export MOCK_SCENARIO=$1
    local expected_status=$2 status=0
    : >"$MOCK_CURL_LOG"
    : >"$MOCK_GIT_LOG"
    bash "$test_dir/project/build/check_versions.sh" \
        >"$test_dir/report" 2>"$test_dir/errors" || status=$?
    if [[ $status -ne $expected_status ]]; then
        cat "$test_dir/report" "$test_dir/errors" >&2
        printf '%s: expected exit %s, got %s\n' "$1" "$expected_status" "$status" >&2
        exit 1
    fi
    grep -Fq '# Static source version check' "$test_dir/report"
    local tool
    for tool in "${tools[@]}"; do
        grep -Fq -- "- ${tool}:" "$test_dir/report"
    done
}

run_check current 0
[[ ! -s "$test_dir/errors" ]]
[[ $(grep -Fc '(current)' "$test_dir/report") -eq ${#tools[@]} ]]
grep -Fq -- '--connect-timeout 10 --max-time 30' "$MOCK_CURL_LOG"

run_check stale 1
grep -Fq "current \`7.10\`" "$test_dir/report"
grep -Fq "current \`9.9p10\`" "$test_dir/report"
[[ ! -s "$test_dir/errors" ]]

for scenario in http-empty http-failure mixed-error; do
    run_check "$scenario" 2
    grep -Fq "Nmap: pinned \`7.9\`, **lookup failed**" "$test_dir/report"
    grep -Fq 'Unable to resolve the current Nmap version from https://nmap.org/dist/.' "$test_dir/errors"
    if [[ $scenario == http-failure ]]; then
        [[ $(grep -Fc 'https://nmap.org/dist/' "$MOCK_CURL_LOG") == 3 ]]
    fi
done
grep -Fq "current \`9.9p10\`" "$test_dir/report"

for scenario in git-empty git-failure; do
    run_check "$scenario" 2
    grep -Fq "OpenSSL: pinned \`3.9.0\`, **lookup failed**" "$test_dir/report"
    grep -Fq 'Unable to resolve the current OpenSSL version' "$test_dir/errors"
done
[[ $(grep -Fc 'https://github.com/openssl/openssl.git' "$MOCK_GIT_LOG") == 3 ]]

run_check git-retry 0
[[ $(grep -Fc 'https://github.com/openssl/openssl.git' "$MOCK_GIT_LOG") == 2 ]]
[[ ! -s "$test_dir/errors" ]]

run_check http-retry 0
[[ $(grep -Fc 'https://nmap.org/dist/' "$MOCK_CURL_LOG") == 3 ]]
[[ ! -s "$test_dir/errors" ]]

printf 'check_versions tests passed\n'

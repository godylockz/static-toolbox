#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir "$test_dir/bin"

cat >"$test_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_CURL_LOG"

while (( $# )); do
    if [[ $1 == --output ]]; then
        output=$2
        shift
    fi
    shift
done

count=$(cat "$MOCK_COUNT_FILE")
count=$((count + 1))
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
if [[ ${MOCK_CURL_FAIL:-0} == 1 ]] || (( count <= MOCK_FAIL_BEFORE )); then
    printf 'partial' >"$output"
    exit "$MOCK_CURL_STATUS"
fi
if (( count < MOCK_GOOD_AFTER )); then
    printf 'corrupt' >"$output"
else
    printf 'verified source' >"$output"
fi
EOF
chmod +x "$test_dir/bin/curl"
printf '#!/usr/bin/env bash\nexit 0\n' >"$test_dir/bin/sleep"
chmod +x "$test_dir/bin/sleep"

export PATH="$test_dir/bin:$PATH"
export MOCK_COUNT_FILE="$test_dir/count"
export MOCK_CURL_LOG="$test_dir/curl.log" MOCK_FAIL_BEFORE=0 MOCK_CURL_STATUS=22 MOCK_CURL_FAIL=0
source "$root/build/lib.sh"

expected=$(printf 'verified source' | sha256sum | cut -d ' ' -f 1)
destination="$test_dir/archive.tar.gz"
printf '0\n' >"$MOCK_COUNT_FILE"
export MOCK_GOOD_AFTER=2
download_file https://example.test/archive.tar.gz "$expected" "$destination"
[[ $(cat "$MOCK_COUNT_FILE") == 2 ]]
[[ $(cat "$destination") == 'verified source' ]]
[[ ! -e "${destination}.partial.$$" ]]
grep -Fq -- '--connect-timeout 15 --max-time 300' "$MOCK_CURL_LOG"
if grep -Fq -- '--retry' "$MOCK_CURL_LOG"; then
    printf 'nested curl retries unexpectedly enabled\n' >&2
    exit 1
fi

printf 'corrupt' >"$destination"
printf '0\n' >"$MOCK_COUNT_FILE"
export MOCK_GOOD_AFTER=1
download_file https://example.test/archive.tar.gz "$expected" "$destination"
[[ $(cat "$MOCK_COUNT_FILE") == 1 ]]
[[ $(cat "$destination") == 'verified source' ]]

download_file https://example.test/archive.tar.gz "$expected" "$destination"
[[ $(cat "$MOCK_COUNT_FILE") == 1 ]]

rm -- "$destination"
printf '0\n' >"$MOCK_COUNT_FILE"
export MOCK_GOOD_AFTER=4
if (download_file https://example.test/archive.tar.gz "$expected" "$destination") \
    >"$test_dir/checksum-failure.log" 2>&1; then
    printf 'persistent checksum mismatch unexpectedly passed\n' >&2
    exit 1
fi
grep -Fq 'checksum verification failed' "$test_dir/checksum-failure.log"
[[ $(cat "$MOCK_COUNT_FILE") == 3 ]]
[[ ! -e "$destination" ]]
[[ ! -e "${destination}.partial.$$" ]]

# Transient DNS, connection-reset and timeout errors each get the bounded loop.
export MOCK_CURL_FAIL=0 MOCK_GOOD_AFTER=1 MOCK_FAIL_BEFORE=2
for curl_status in 6 56 28; do
    printf '0\n' >"$MOCK_COUNT_FILE"
    export MOCK_CURL_STATUS=$curl_status
    download_file https://example.test/archive.tar.gz "$expected" "$destination"
    [[ $(cat "$MOCK_COUNT_FILE") == 3 ]]
    [[ $(cat "$destination") == 'verified source' ]]
    [[ ! -e "${destination}.partial.$$" ]]
    rm -- "$destination"
done

printf '0\n' >"$MOCK_COUNT_FILE"
export MOCK_CURL_FAIL=1
if (download_file https://example.test/archive.tar.gz "$expected" "$destination") \
    >"$test_dir/curl-failure.log" 2>&1; then
    printf 'failed curl unexpectedly passed\n' >&2
    exit 1
fi
grep -Fq 'download failed' "$test_dir/curl-failure.log"
[[ $(cat "$MOCK_COUNT_FILE") == 3 ]]
[[ ! -e "$destination" ]]
[[ ! -e "${destination}.partial.$$" ]]

printf 'download_file tests passed\n'

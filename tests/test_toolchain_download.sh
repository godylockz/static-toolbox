#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir "$test_dir/bin"

python3 - "$root/toolchain/Dockerfile" "$test_dir/download.sh" <<'PY'
from pathlib import Path
import sys

lines = Path(sys.argv[1]).read_text().splitlines()
start = next(i for i, line in enumerate(lines) if line.strip().startswith('archive='))
end = next(i for i in range(start, len(lines)) if lines[i].strip().startswith('mkdir -p /opt/x-tools'))
script = ' '.join(line.removesuffix(' \\').strip() for line in lines[start:end])
script = script.replace('archive=/tmp/toolchain.tar.xz', 'archive=$MOCK_OUTPUT')
Path(sys.argv[2]).write_text(script + '\n')
PY

cat >"$test_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_CURL_LOG"
while (( $# )); do
    if [[ $1 == --output ]]; then output=$2; shift; fi
    shift
done
count=$(wc -l <"$MOCK_CURL_LOG")
printf 'partial' >"$output"
case "$MOCK_MODE" in
    transport)
        if (( count == 1 )); then exit 6; fi
        if (( count == 2 )); then exit 28; fi ;;
    checksum) if (( count == 1 )); then exit 0; fi ;;
    failed) exit 56 ;;
    corrupt) exit 0 ;;
esac
printf 'verified toolchain' >"$output"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$test_dir/bin/sleep"
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export MOCK_OUTPUT="$test_dir/toolchain.tar.xz" MOCK_CURL_LOG="$test_dir/curl.log"
export TOOLCHAIN_RELEASE=20260101 TOOLCHAIN_TRIPLE=x86_64-unknown-linux-musl
export TOOLCHAIN_SHA256
TOOLCHAIN_SHA256=$(printf 'verified toolchain' | sha256sum | cut -d ' ' -f 1)

for mode in transport checksum; do
    export MOCK_MODE=$mode
    : >"$MOCK_CURL_LOG"
    bash -eu "$test_dir/download.sh" >"$test_dir/log" 2>&1
    [[ $(cat "$MOCK_OUTPUT") == 'verified toolchain' ]]
    expected=3
    if [[ $mode == checksum ]]; then expected=2; fi
    [[ $(wc -l <"$MOCK_CURL_LOG") == "$expected" ]]
    grep -Fq -- '--connect-timeout 15 --max-time 600' "$MOCK_CURL_LOG"
done

for mode in failed corrupt; do
    export MOCK_MODE=$mode
    : >"$MOCK_CURL_LOG"
    if bash -eu "$test_dir/download.sh" >"$test_dir/log" 2>&1; then
        printf 'Unverified toolchain download unexpectedly succeeded\n' >&2
        exit 1
    fi
    [[ $(wc -l <"$MOCK_CURL_LOG") == 3 ]]
    [[ ! -e "$MOCK_OUTPUT" ]]
    grep -Fq 'Verified toolchain download failed' "$test_dir/log"
done

python3 - "$root/toolchain/Dockerfile" "$test_dir/check-static.sh" <<'PY'
from pathlib import Path
import sys

lines = Path(sys.argv[1]).read_text().splitlines()
start = next(i for i, line in enumerate(lines) if line.strip().startswith('program_headers='))
end = next(i for i in range(start, len(lines)) if lines[i].strip().startswith('rm /tmp/toolchain-smoke'))
Path(sys.argv[2]).write_text(' '.join(line.removesuffix(' \\').strip() for line in lines[start:end]) + '\n')
PY
cat >"$test_dir/bin/readelf" <<'EOF'
#!/usr/bin/env bash
case "$MOCK_READELF_MODE" in
    static) printf 'LOAD\n' ;;
    dynamic) printf 'INTERP\n' ;;
    failed) exit 7 ;;
esac
EOF
chmod +x "$test_dir/bin/readelf"
export MOCK_READELF_MODE=static
bash -e "$test_dir/check-static.sh"
for mode in dynamic failed; do
    export MOCK_READELF_MODE=$mode
    if bash -e "$test_dir/check-static.sh"; then
        printf 'Invalid toolchain smoke binary unexpectedly passed\n' >&2
        exit 1
    fi
done

printf 'toolchain download tests passed\n'

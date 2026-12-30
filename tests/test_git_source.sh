#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/repository" "$test_dir/git-template"
export REAL_GIT REAL_TIMEOUT
REAL_GIT=$(command -v git)
REAL_TIMEOUT=$(command -v timeout)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_TEMPLATE_DIR="$test_dir/git-template"
export GIT_AUTHOR_NAME=Fixture GIT_COMMITTER_NAME=Fixture
export GIT_AUTHOR_EMAIL=fixture@example.test GIT_COMMITTER_EMAIL=fixture@example.test
"$REAL_GIT" init --quiet "$test_dir/repository"
printf 'verified checkout\n' >"$test_dir/repository/content"
"$REAL_GIT" -C "$test_dir/repository" add content
"$REAL_GIT" -C "$test_dir/repository" -c user.name=Fixture \
    -c user.email=fixture@example.test commit --quiet -m 'Fixture source'
commit=$("$REAL_GIT" -C "$test_dir/repository" rev-parse HEAD)

cat >"$test_dir/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
for argument in "$@"; do
    if [[ $argument == fetch ]]; then
        [[ $GIT_TERMINAL_PROMPT == 0 ]]
        printf '%s\n' "$*" >>"$MOCK_FETCH_LOG"
        count=$(cat "$MOCK_COUNT_FILE")
        count=$((count + 1))
        printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
        if (( count <= MOCK_FAIL_BEFORE )); then exit 128; fi
    fi
done
exec "$REAL_GIT" "$@"
EOF

cat >"$test_dir/bin/timeout" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_TIMEOUT_LOG"
if [[ $MOCK_FORCE_TIMEOUT == 1 ]]; then exit 124; fi
exec "$REAL_TIMEOUT" "$@"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$test_dir/bin/sleep"
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export MOCK_COUNT_FILE="$test_dir/count" MOCK_FETCH_LOG="$test_dir/fetch.log"
export MOCK_TIMEOUT_LOG="$test_dir/timeout.log" MOCK_FORCE_TIMEOUT=0 MOCK_FAIL_BEFORE=2
export BUILD_DIRECTORY="$test_dir/build" OUTPUT_DIRECTORY="$test_dir/output"
export SOURCE_DIRECTORY="$test_dir/sources" DOWNLOAD_DIRECTORY="$test_dir/downloads"
export DEPENDENCY_DIRECTORY="$test_dir/dependencies"
source "$root/build/lib.sh"
init_lib x86_64

printf '0\n' >"$MOCK_COUNT_FILE"
prepare_git_source retry "$test_dir/repository" "$commit" >"$test_dir/retry.log" 2>&1
[[ $(cat "$MOCK_COUNT_FILE") == 3 ]]
[[ $(cat "$SOURCE_DIRECTORY/retry/content") == 'verified checkout' ]]
[[ $("$REAL_GIT" -C "$SOURCE_DIRECTORY/retry" rev-parse HEAD) == "$commit" ]]
grep -Fq -- '--kill-after=5s 300s git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=30' "$MOCK_TIMEOUT_LOG"
prepare_git_source retry "$test_dir/repository" "$commit"
[[ $(cat "$MOCK_COUNT_FILE") == 3 ]]

printf '0\n' >"$MOCK_COUNT_FILE"
export MOCK_FAIL_BEFORE=3
if (prepare_git_source failed "$test_dir/repository" "$commit") >"$test_dir/failed.log" 2>&1; then
    printf 'persistent Git transport failure unexpectedly passed\n' >&2
    exit 1
fi
[[ $(cat "$MOCK_COUNT_FILE") == 3 ]]
grep -Fq 'source fetch failed for failed' "$test_dir/failed.log"
if "$REAL_GIT" -C "$SOURCE_DIRECTORY/failed" rev-parse --verify HEAD >/dev/null 2>&1; then
    printf 'failed fetch unexpectedly created a checkout\n' >&2
    exit 1
fi
export MOCK_FAIL_BEFORE=0
prepare_git_source failed "$test_dir/repository" "$commit"
[[ $(cat "$SOURCE_DIRECTORY/failed/content") == 'verified checkout' ]]

: >"$MOCK_TIMEOUT_LOG"
export MOCK_FORCE_TIMEOUT=1
if (prepare_git_source timed-out "$test_dir/repository" "$commit") >"$test_dir/timeout-failure.log" 2>&1; then
    printf 'Git deadline failure unexpectedly passed\n' >&2
    exit 1
fi
[[ $(wc -l <"$MOCK_TIMEOUT_LOG") == 3 ]]
grep -Fq 'source fetch failed for timed-out' "$test_dir/timeout-failure.log"

printf 'Git source tests passed\n'

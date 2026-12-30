#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir "$test_dir/bin"

python3 - "$root/.github/workflows/build-toolchain-images.yml" "$test_dir/publish.sh" <<'PY'
from pathlib import Path
import sys

text = Path(sys.argv[1]).read_text()
concurrency = text.split('\nconcurrency:\n', 1)[1].split('\njobs:', 1)[0]
settings = dict(line.strip().split(': ', 1) for line in concurrency.splitlines() if line.strip())
assert settings['queue'] == 'max'
assert settings['cancel-in-progress'] == 'false'
assert 'github.repository' in settings['group']
step = text.split('      - name: Publish image\n', 1)[1]
assert 'github.event.repository.default_branch' in step.split('        run: |', 1)[0]
lines = step.split('        run: |\n', 1)[1].splitlines()
script = '\n'.join(line[10:] for line in lines if line.startswith('          '))
Path(sys.argv[2]).write_text(script + '\n')
PY

cat >"$test_dir/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $GIT_TERMINAL_PROMPT == 0 ]]
printf '%s\n' "$*" >>"$MOCK_GIT_LOG"
count=$(wc -l <"$MOCK_GIT_LOG")
case "$MOCK_GIT_MODE" in
    failed) exit 128 ;;
    retry) if (( count < 2 )); then exit 128; fi ;;
    malformed) printf 'not-a-sha\trefs/heads/main\n'; exit 0 ;;
    wrong-ref) printf '%s\trefs/heads/other\n' "$MOCK_HEAD"; exit 0 ;;
    multiline) printf '%s\trefs/heads/main\n%s\trefs/heads/other\n' "$MOCK_HEAD" "$MOCK_HEAD"; exit 0 ;;
    trailing-data) printf '%s\trefs/heads/main\textra\n' "$MOCK_HEAD"; exit 0 ;;
esac
printf '%s\trefs/heads/main\n' "$MOCK_HEAD"
EOF

cat >"$test_dir/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_DOCKER_LOG"
case "$1" in
    login) cat >/dev/null ;;
    push) [[ $2 == "$IMAGE" ]] ;;
    image) printf '%s@sha256:%064d\n' "$IMAGE" 1 ;;
    *) exit 99 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$test_dir/bin/sleep"
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
export MOCK_GIT_LOG="$test_dir/git.log" MOCK_DOCKER_LOG="$test_dir/docker.log"
export GITHUB_STEP_SUMMARY="$test_dir/summary" DEFAULT_BRANCH=main
export IMAGE=ghcr.io/example/toolchain:fixture GHCR_TOKEN=fixture-token GITHUB_ACTOR=fixture
export MOCK_HEAD=1111111111111111111111111111111111111111
export GITHUB_SHA=$MOCK_HEAD MOCK_GIT_MODE=current

run_publish() {
    local expected_status=$1 status=0
    : >"$MOCK_GIT_LOG"
    : >"$MOCK_DOCKER_LOG"
    : >"$GITHUB_STEP_SUMMARY"
    bash -e "$test_dir/publish.sh" >"$test_dir/log" 2>&1 || status=$?
    if [[ $status != "$expected_status" ]]; then
        cat "$test_dir/log" >&2
        printf 'Unexpected publication exit: %s\n' "$status" >&2
        exit 1
    fi
}

for event in push workflow_dispatch; do
    export GITHUB_EVENT_NAME=$event GITHUB_REF=refs/heads/main
    run_publish 0
    grep -Fq "push $IMAGE" "$MOCK_DOCKER_LOG"
done

export GITHUB_EVENT_NAME=push GITHUB_REF=refs/tags/toolchain-fixture
run_publish 0
grep -Fq "push $IMAGE" "$MOCK_DOCKER_LOG"

for scenario in feature pull-request unrelated-tag; do
    case "$scenario" in
        feature) export GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF=refs/heads/feature ;;
        pull-request) export GITHUB_EVENT_NAME=pull_request GITHUB_REF=refs/heads/main ;;
        unrelated-tag) export GITHUB_EVENT_NAME=push GITHUB_REF=refs/tags/other ;;
    esac
    run_publish 0
    [[ ! -s "$MOCK_DOCKER_LOG" && ! -s "$MOCK_GIT_LOG" ]]
done

export GITHUB_EVENT_NAME=workflow_dispatch GITHUB_REF=refs/heads/main
export GITHUB_SHA=2222222222222222222222222222222222222222
run_publish 0
[[ ! -s "$MOCK_DOCKER_LOG" ]]
grep -Fq 'superseded commit' "$GITHUB_STEP_SUMMARY"

export GITHUB_SHA=$MOCK_HEAD MOCK_GIT_MODE=retry
run_publish 0
[[ $(wc -l <"$MOCK_GIT_LOG") == 2 ]]
grep -Fq "push $IMAGE" "$MOCK_DOCKER_LOG"

for mode in failed malformed wrong-ref multiline trailing-data; do
    export MOCK_GIT_MODE=$mode
    run_publish 1
    [[ $(wc -l <"$MOCK_GIT_LOG") == 3 ]]
    [[ ! -s "$MOCK_DOCKER_LOG" ]]
done

printf 'toolchain workflow tests passed\n'

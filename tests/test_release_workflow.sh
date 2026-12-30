#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/releases"
workflow="$root/.github/workflows/reusable-build-linux.yml"

awk '/^  release:$/ { in_release=1 } in_release { print }' "$workflow" >"$test_dir/job.yml"
grep -Fq "github.ref == format('refs/heads/{0}', github.event.repository.default_branch) &&" "$test_dir/job.yml"
grep -Fq "contains(fromJSON('[\"push\", \"schedule\", \"workflow_dispatch\"]'), github.event_name)" "$test_dir/job.yml"
grep -Fq "group: release-\${{ github.repository }}-\${{ inputs.tool }}-\${{ needs.metadata.outputs.version }}" "$test_dir/job.yml"
grep -Fq 'cancel-in-progress: false' "$test_dir/job.yml"
grep -Fq 'queue: max' "$test_dir/job.yml"

# Run the publication block itself with isolated Git and GitHub fixtures.
awk '
    /^      - name: Publish release$/ { in_step=1; next }
    in_step && /^        run: \|$/ { in_run=1; next }
    in_run && /^          / { sub(/^          /, ""); print; next }
    in_run && /^$/ { print; next }
    in_run { exit }
' "$workflow" >"$test_dir/publish.sh"
[[ -s "$test_dir/publish.sh" ]]
bash -n "$test_dir/publish.sh"

cat >"$test_dir/bin/git" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    ls-remote)
        [[ $GIT_TERMINAL_PROMPT == 0 && $2 == --exit-code && $3 == origin ]]
        [[ $4 == "refs/heads/$DEFAULT_BRANCH" ]]
        printf 'lookup\n' >>"$MOCK_GIT_LOG"
        count=$(wc -l <"$MOCK_GIT_LOG")
        if (( count < MOCK_GOOD_AFTER )); then exit 128; fi
        case "$MOCK_SCENARIO" in
            lookup-failure) exit 128 ;;
            malformed) printf 'not-a-sha\trefs/heads/%s\n' "$DEFAULT_BRANCH" ;;
            wrong-ref) printf '%s\trefs/heads/feature\n' "$MOCK_DEFAULT_SHA" ;;
            multiline)
                printf '%s\trefs/heads/%s\n' "$MOCK_DEFAULT_SHA" "$DEFAULT_BRANCH"
                printf '%s\trefs/heads/feature\n' "$MOCK_DEFAULT_SHA" ;;
            trailing-data) printf '%s\trefs/heads/%s\textra\n' "$MOCK_DEFAULT_SHA" "$DEFAULT_BRANCH" ;;
            *) printf '%s\trefs/heads/%s\n' "$MOCK_DEFAULT_SHA" "$DEFAULT_BRANCH" ;;
        esac
        ;;
    rev-parse)
        [[ $2 == --verify && $3 == --quiet && $4 == "refs/tags/$RELEASE_TAG" ]]
        [[ $MOCK_SCENARIO == existing-tag ]]
        ;;
    *) printf 'Unexpected git command: %s\n' "$*" >&2; exit 99 ;;
esac
EOF

cat >"$test_dir/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == release && $3 == "$RELEASE_TAG" ]]
printf '%s\n' "$*" >>"$MOCK_GH_LOG"
case "$2" in
    view) [[ $MOCK_SCENARIO == existing-release ]] ;;
    upload) [[ $MOCK_SCENARIO == existing-release && ${!#} == --clobber ]] ;;
    create)
        [[ $MOCK_SCENARIO == existing-tag || $MOCK_SCENARIO == new-release || $MOCK_SCENARIO == retry ]]
        ;;
    *) printf 'Unexpected gh command: %s\n' "$*" >&2; exit 99 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$test_dir/bin/sleep"
chmod +x "$test_dir/bin/"*

for arch in x86 x86_64 armhf aarch64; do
    printf 'fixture archive\n' >"$test_dir/releases/tcpdump-1.0-linux-$arch-static.tar.gz"
    printf 'fixture checksum\n' >"$test_dir/releases/tcpdump-1.0-linux-$arch-static.tar.gz.sha256"
done

export PATH="$test_dir/bin:$PATH"
export MOCK_GIT_LOG="$test_dir/git.log" MOCK_GH_LOG="$test_dir/gh.log"
export RELEASE_DIRECTORY="$test_dir/releases" RELEASE_TAG=tcpdump-v1.0
export RELEASE_TITLE='tcpdump v1.0 Linux static builds'
export DEFAULT_BRANCH=main GITHUB_REF=refs/heads/main GITHUB_EVENT_NAME=push
export GITHUB_SHA=1111111111111111111111111111111111111111
export MOCK_DEFAULT_SHA=$GITHUB_SHA MOCK_GOOD_AFTER=1

run_publish() {
    export MOCK_SCENARIO=$1
    local expected=$2 status=0
    : >"$MOCK_GH_LOG"
    : >"$MOCK_GIT_LOG"
    bash "$test_dir/publish.sh" >"$test_dir/result.log" 2>&1 || status=$?
    if [[ $status -ne $expected ]]; then
        cat "$test_dir/result.log" >&2
        printf '%s: expected exit %s, got %s\n' "$1" "$expected" "$status" >&2
        exit 1
    fi
}

for event in push schedule workflow_dispatch; do
    GITHUB_EVENT_NAME=$event
    run_publish new-release 0
    grep -Fq -- "--target $GITHUB_SHA" "$MOCK_GH_LOG"
done

GITHUB_EVENT_NAME=workflow_dispatch
for ref in refs/heads/feature refs/tags/v1.0 refs/pull/1/merge; do
    GITHUB_REF=$ref
    run_publish new-release 0
    [[ ! -s "$MOCK_GIT_LOG" && ! -s "$MOCK_GH_LOG" ]]
    grep -Fq 'Skipping publication outside the default branch.' "$test_dir/result.log"
done

GITHUB_REF=refs/heads/main
for event in pull_request pull_request_target workflow_run; do
    GITHUB_EVENT_NAME=$event
    run_publish new-release 0
    [[ ! -s "$MOCK_GIT_LOG" && ! -s "$MOCK_GH_LOG" ]]
done

GITHUB_EVENT_NAME=push
MOCK_DEFAULT_SHA=2222222222222222222222222222222222222222
run_publish new-release 0
[[ ! -s "$MOCK_GH_LOG" ]]
grep -Fq 'Skipping superseded commit' "$test_dir/result.log"
MOCK_DEFAULT_SHA=$GITHUB_SHA

run_publish existing-release 0
grep -Fq -- '--clobber' "$MOCK_GH_LOG"
run_publish existing-tag 0
grep -Fq -- '--verify-tag' "$MOCK_GH_LOG"

MOCK_GOOD_AFTER=2
run_publish retry 0
[[ $(wc -l <"$MOCK_GIT_LOG") == 2 ]]
MOCK_GOOD_AFTER=1
run_publish lookup-failure 1
[[ $(wc -l <"$MOCK_GIT_LOG") == 3 && ! -s "$MOCK_GH_LOG" ]]
for response in malformed wrong-ref multiline trailing-data; do
    run_publish "$response" 2
    [[ ! -s "$MOCK_GH_LOG" ]]
done

# Repositories with a renamed default branch still publish from that branch only.
DEFAULT_BRANCH=trunk GITHUB_REF=refs/heads/trunk
run_publish new-release 0
grep -Fq -- "--target $GITHUB_SHA" "$MOCK_GH_LOG"

printf 'release workflow tests passed\n'

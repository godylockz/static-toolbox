#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/project/build" "$test_dir/bin" "$test_dir/runner"

# Exercise the actual workflow block, including both pipeline exit statuses.
awk '
    /^      - name: Compare pinned and upstream versions$/ { in_step=1; next }
    in_step && /^        run: \|$/ { in_run=1; next }
    in_run && /^          / { sub(/^          /, ""); print; next }
    in_run { exit }
' "$root/.github/workflows/check-upstream-versions.yml" >"$test_dir/compare.sh"
[[ -s "$test_dir/compare.sh" ]]

cat >"$test_dir/project/build/check_versions.sh" <<'EOF'
#!/usr/bin/env bash
printf '# Fixture version report\n'
exit "$MOCK_CHECKER_STATUS"
EOF

cat >"$test_dir/bin/tee" <<'EOF'
#!/usr/bin/env bash
if [[ ${MOCK_TEE_FAIL:-0} == 1 ]]; then
    cat >/dev/null
    exit 1
fi
exec "$REAL_TEE" "$@"
EOF
chmod +x "$test_dir/bin/tee"
export REAL_TEE
REAL_TEE=$(command -v tee)
export PATH="$test_dir/bin:$PATH"
export RUNNER_TEMP="$test_dir/runner" GITHUB_OUTPUT="$test_dir/output"
cd "$test_dir/project"

for checker_status in 0 1 2 99; do
    export MOCK_CHECKER_STATUS=$checker_status
    : >"$GITHUB_OUTPUT"
    status=0
    bash -e "$test_dir/compare.sh" >"$test_dir/log" 2>&1 || status=$?
    case "$checker_status" in
        0) [[ $status == 0 && $(cat "$GITHUB_OUTPUT") == stale=false ]] ;;
        1) [[ $status == 0 && $(cat "$GITHUB_OUTPUT") == stale=true ]] ;;
        *) [[ $status == "$checker_status" && ! -s "$GITHUB_OUTPUT" ]] ;;
    esac
    grep -Fq '# Fixture version report' "$RUNNER_TEMP/version-report.md"
done

export MOCK_CHECKER_STATUS=0 MOCK_TEE_FAIL=1
: >"$GITHUB_OUTPUT"
status=0
bash -e "$test_dir/compare.sh" >"$test_dir/log" 2>&1 || status=$?
[[ $status == 1 && ! -s "$GITHUB_OUTPUT" ]]

printf 'version workflow tests passed\n'

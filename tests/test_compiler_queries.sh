#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir "$test_dir/bin"
export MOCK_STRIP_LOG="$test_dir/strip.log" MOCK_LINK_LOG="$test_dir/links.log"
export MOCK_ARCHIVE="$test_dir/libatomic.a" MOCK_TOOL="$test_dir/bin/target-strip"
export MOCK_COMPILER_STATUS=0 MOCK_MACHINE_STATUS=0 MOCK_TOOL_STATUS=0

cat >"$test_dir/bin/gcc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    -print-file-name=libatomic.a)
        printf '%s\n' "$MOCK_ARCHIVE"
        exit "$MOCK_COMPILER_STATUS"
        ;;
    -print-prog-name=strip)
        printf '%s\n' "$MOCK_TOOL"
        exit "$MOCK_COMPILER_STATUS"
        ;;
    -dumpmachine)
        printf '%s\n' "$TOOLCHAIN_TRIPLE"
        exit "$MOCK_MACHINE_STATUS"
        ;;
    -print-prog-name=*)
        printf '%s\n' "$MOCK_TOOL"
        exit "$MOCK_TOOL_STATUS"
        ;;
    *) exit 99 ;;
esac
EOF
cat >"$test_dir/bin/target-strip" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$MOCK_STRIP_LOG"
EOF
cat >"$test_dir/bin/ln" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MOCK_LINK_LOG"
EOF
chmod +x "$test_dir/bin/"*
export PATH="$test_dir/bin:$PATH"
source "$root/build/lib.sh"
printf 'fixture archive\n' >"$MOCK_ARCHIVE"
printf 'fixture program\n' >"$test_dir/program"

expect_failure() {
    if ("$@") >"$test_dir/failure-output" 2>"$test_dir/failure-error"; then
        printf 'Failed producer unexpectedly accepted: %s\n' "$*" >&2
        exit 1
    fi
}

[[ $(get_static_atomic_archive) == "$MOCK_ARCHIVE" ]]
strip_binary "$test_dir/program"
[[ $(cat "$MOCK_STRIP_LOG") == "$test_dir/program" ]]
: >"$MOCK_STRIP_LOG"

# Valid-looking output must not hide the producer's failure status.
MOCK_COMPILER_STATUS=37
expect_failure get_static_atomic_archive
[[ ! -s "$test_dir/failure-output" ]]
grep -Fq 'cannot resolve static libatomic archive' "$test_dir/failure-error"
expect_failure strip_binary "$test_dir/program"
[[ ! -s "$MOCK_STRIP_LOG" ]]
grep -Fq 'cannot resolve target strip tool' "$test_dir/failure-error"

MOCK_COMPILER_STATUS=0
MOCK_ARCHIVE="$test_dir/missing-libatomic.a"
expect_failure get_static_atomic_archive
grep -Fq 'static libatomic archive not found' "$test_dir/failure-error"
MOCK_TOOL="$test_dir/missing-strip"
expect_failure strip_binary "$test_dir/program"
[[ ! -s "$MOCK_STRIP_LOG" ]]
grep -Fq 'target strip tool is not executable' "$test_dir/failure-error"

# Exercise the real initializer without changing host compiler symlinks.
export ARCHITECTURE=x86_64 TOOLCHAIN_TRIPLE=x86_64-unknown-linux-musl
export TOOLCHAIN_ROOT="$test_dir/toolchain with spaces"
target_bin="$TOOLCHAIN_ROOT/$TOOLCHAIN_TRIPLE/bin"
mkdir -p "$target_bin"
cp "$test_dir/bin/gcc" "$target_bin/$TOOLCHAIN_TRIPLE-gcc"
cp "$test_dir/bin/gcc" "$target_bin/$TOOLCHAIN_TRIPLE-g++"
MOCK_TOOL="$test_dir/bin/target-strip"
sh "$root/build/configure_toolchain.sh"
grep -Fq -- "$target_bin/$TOOLCHAIN_TRIPLE-gcc /usr/local/bin/gcc" "$MOCK_LINK_LOG"

: >"$MOCK_LINK_LOG"
MOCK_MACHINE_STATUS=37
expect_failure sh "$root/build/configure_toolchain.sh"
[[ ! -s "$MOCK_LINK_LOG" ]]
grep -Fq 'Cannot query the target compiler machine' "$test_dir/failure-error"

MOCK_MACHINE_STATUS=0 MOCK_TOOL_STATUS=37
expect_failure sh "$root/build/configure_toolchain.sh"
grep -Fq 'Cannot resolve target tool: ar' "$test_dir/failure-error"
if grep -Fq -- "/usr/local/bin/$TOOLCHAIN_TRIPLE-ar" "$MOCK_LINK_LOG"; then
    printf 'A failed tool lookup installed a target tool link\n' >&2
    exit 1
fi

printf 'compiler query status tests passed\n'

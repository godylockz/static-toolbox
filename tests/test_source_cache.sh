#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/fixture"

cat >"$test_dir/bin/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
while (( $# )); do
    if [[ $1 == --output ]]; then
        cp -- "$MOCK_SOURCE_ARCHIVE" "$2"
        exit
    fi
    shift
done
exit 2
EOF

cat >"$test_dir/bin/make" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case " $* " in
    *' install '*|*' install_dev '*)
        prefix=$(cat .test-build-prefix)
        mkdir -p "$prefix/lib"
        cat .test-build-payload >"$prefix/lib/$MOCK_LIBRARY_ARCHIVE"
        printf '%s\n' "$prefix" >>"$MOCK_BUILD_LOG"
        ;;
esac
EOF

cat >"$test_dir/fixture/configure" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
for argument in "$@"; do
    case "$argument" in
        --prefix=*) printf '%s\n' "${argument#--prefix=}" >.test-build-prefix ;;
    esac
done
cat "$(dirname -- "$0")/payload" >.test-build-payload
EOF
cp "$test_dir/fixture/configure" "$test_dir/fixture/Configure"
chmod +x "$test_dir/bin/curl" "$test_dir/bin/make" \
    "$test_dir/fixture/configure" "$test_dir/fixture/Configure"
printf 'old source\n' >"$test_dir/fixture/payload"
touch "$test_dir/fixture/obsolete"
tar -czf "$test_dir/old.tar.gz" -C "$test_dir" fixture
old_sha=$(sha256sum "$test_dir/old.tar.gz" | cut -d ' ' -f 1)
printf 'new source\n' >"$test_dir/fixture/payload"
mv "$test_dir/fixture/obsolete" "$test_dir/fixture/added"
tar -czf "$test_dir/new.tar.gz" -C "$test_dir" fixture
new_sha=$(sha256sum "$test_dir/new.tar.gz" | cut -d ' ' -f 1)

export PATH="$test_dir/bin:$PATH"
export MOCK_SOURCE_ARCHIVE="$test_dir/old.tar.gz"
export MOCK_BUILD_LOG="$test_dir/build.log"
export BUILD_DIRECTORY="$test_dir/build"
export OUTPUT_DIRECTORY="$test_dir/output"
export DOWNLOAD_DIRECTORY="$test_dir/downloads"
export SOURCE_DIRECTORY="$test_dir/sources"
export DEPENDENCY_DIRECTORY="$test_dir/dependencies"
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1
source "$root/build/lib.sh"
init_lib x86_64

prepare_archive fixture https://example.test/source.tar.gz "$old_sha" source.tar.gz
[[ $(cat "$SOURCE_DIRECTORY/fixture/payload") == 'old source' ]]
printf 'local patch\n' >"$SOURCE_DIRECTORY/fixture/payload"
prepare_archive fixture https://example.test/source.tar.gz "$old_sha" source.tar.gz
[[ $(cat "$SOURCE_DIRECTORY/fixture/payload") == 'local patch' ]]

MOCK_SOURCE_ARCHIVE="$test_dir/new.tar.gz"
prepare_archive fixture https://example.test/source.tar.gz "$new_sha" source.tar.gz
[[ $(cat "$SOURCE_DIRECTORY/fixture/payload") == 'new source' ]]
[[ ! -e "$SOURCE_DIRECTORY/fixture/obsolete" ]]
[[ -f "$SOURCE_DIRECTORY/fixture/added" ]]

# An old empty marker and an interrupted extraction both need a fresh tree.
printf '' >"$SOURCE_DIRECTORY/fixture/.static-toolbox-extracted"
printf 'interrupted\n' >"$SOURCE_DIRECTORY/fixture/partial-file"
prepare_archive fixture https://example.test/source.tar.gz "$new_sha" source.tar.gz
[[ ! -e "$SOURCE_DIRECTORY/fixture/partial-file" ]]
mkdir "$SOURCE_DIRECTORY/incomplete"
touch "$SOURCE_DIRECTORY/incomplete/partial-file"
prepare_archive incomplete https://example.test/source.tar.gz "$new_sha" source.tar.gz
[[ ! -e "$SOURCE_DIRECTORY/incomplete/partial-file" ]]
[[ $(cat "$SOURCE_DIRECTORY/incomplete/payload") == 'new source' ]]

# A failed replacement must preserve the last complete source tree.
printf 'not an archive\n' >"$test_dir/bad.tar.gz"
bad_sha=$(sha256sum "$test_dir/bad.tar.gz" | cut -d ' ' -f 1)
MOCK_SOURCE_ARCHIVE="$test_dir/bad.tar.gz"
if (prepare_archive fixture https://example.test/source.tar.gz "$bad_sha" source.tar.gz) \
    >"$test_dir/extraction-failure.log" 2>&1; then
    printf 'invalid archive unexpectedly extracted\n' >&2
    exit 1
fi
grep -Fq 'archive extraction failed' "$test_dir/extraction-failure.log"
[[ $(cat "$SOURCE_DIRECTORY/fixture/payload") == 'new source' ]]

fixture_repo="$test_dir/repository"
git init --quiet "$fixture_repo"
printf 'first commit\n' >"$fixture_repo/content"
git -C "$fixture_repo" add content
git -C "$fixture_repo" -c user.name=Fixture -c user.email=fixture@example.test \
    commit --quiet -m 'First fixture'
first_commit=$(git -C "$fixture_repo" rev-parse HEAD)
printf 'second commit\n' >"$fixture_repo/content"
git -C "$fixture_repo" add content
git -C "$fixture_repo" -c user.name=Fixture -c user.email=fixture@example.test \
    commit --quiet -m 'Second fixture'
second_commit=$(git -C "$fixture_repo" rev-parse HEAD)

if (prepare_git_source git-fixture "$test_dir/missing-repository" "$first_commit") \
    >"$test_dir/fetch-failure.log" 2>&1; then
    printf 'missing Git repository unexpectedly fetched\n' >&2
    exit 1
fi
grep -Fq 'source fetch failed' "$test_dir/fetch-failure.log"
prepare_git_source git-fixture "$fixture_repo" "$first_commit"
[[ $(cat "$SOURCE_DIRECTORY/git-fixture/content") == 'first commit' ]]
prepare_git_source git-fixture "$fixture_repo" "$first_commit"
if (prepare_git_source git-fixture "$fixture_repo" "$second_commit") \
    >"$test_dir/commit-mismatch.log" 2>&1; then
    printf 'wrong cached commit unexpectedly accepted\n' >&2
    exit 1
fi
grep -Fq 'unexpected git-fixture commit' "$test_dir/commit-mismatch.log"
git init --quiet "$SOURCE_DIRECTORY/git-without-remote"
prepare_git_source git-without-remote "$fixture_repo" "$first_commit"
[[ $(cat "$SOURCE_DIRECTORY/git-without-remote/content") == 'first commit' ]]

# Exercise each library with the same version but changed source, then a new version.
touch "$MOCK_BUILD_LOG"
for library in openssl zlib libpcap gmp mpfr; do
    case "$library" in
        openssl) variable=OPENSSL; MOCK_LIBRARY_ARCHIVE=libssl.a ;;
        zlib) variable=ZLIB; MOCK_LIBRARY_ARCHIVE=libz.a ;;
        libpcap) variable=LIBPCAP; MOCK_LIBRARY_ARCHIVE=libpcap.a ;;
        gmp) variable=GMP; MOCK_LIBRARY_ARCHIVE=libgmp.a ;;
        mpfr) variable=MPFR; MOCK_LIBRARY_ARCHIVE=libmpfr.a ;;
    esac
    export MOCK_LIBRARY_ARCHIVE
    prefix_variable="${variable}_PREFIX"
    printf -v "${variable}_VERSION" '%s' 1.0
    printf -v "${variable}_SOURCE_URL" '%s' https://example.test/library.tar.gz
    printf -v "${variable}_SOURCE_SHA256" '%s' "$old_sha"
    MOCK_SOURCE_ARCHIVE="$test_dir/old.tar.gz"
    before=$(wc -l <"$MOCK_BUILD_LOG")
    "lib_build_${library}"
    first_prefix=${!prefix_variable}
    [[ $(cat "$first_prefix/lib/$MOCK_LIBRARY_ARCHIVE") == 'old source' ]]
    [[ $(wc -l <"$MOCK_BUILD_LOG") == "$((before + 1))" ]]

    printf -v "${variable}_SOURCE_SHA256" '%s' "$new_sha"
    MOCK_SOURCE_ARCHIVE="$test_dir/new.tar.gz"
    "lib_build_${library}"
    second_prefix=${!prefix_variable}
    [[ $second_prefix != "$first_prefix" ]]
    [[ $(cat "$second_prefix/lib/$MOCK_LIBRARY_ARCHIVE") == 'new source' ]]
    [[ $(wc -l <"$MOCK_BUILD_LOG") == "$((before + 2))" ]]
    "lib_build_${library}"
    [[ $(wc -l <"$MOCK_BUILD_LOG") == "$((before + 2))" ]]

    printf -v "${variable}_VERSION" '%s' 2.0
    "lib_build_${library}"
    [[ ${!prefix_variable} != "$second_prefix" ]]
    [[ $(cat "${!prefix_variable}/lib/$MOCK_LIBRARY_ARCHIVE") == 'new source' ]]
    [[ $(wc -l <"$MOCK_BUILD_LOG") == "$((before + 3))" ]]
    if [[ $library == gmp ]]; then
        first_gmp_prefix=$first_prefix
    fi
done

before=$(wc -l <"$MOCK_BUILD_LOG")
GMP_VERSION=1.0
GMP_SOURCE_SHA256=$old_sha
GMP_PREFIX=$first_gmp_prefix
previous_mpfr_prefix=$MPFR_PREFIX
lib_build_mpfr
[[ $MPFR_PREFIX != "$previous_mpfr_prefix" ]]
[[ $(wc -l <"$MOCK_BUILD_LOG") == "$((before + 1))" ]]

printf 'source cache tests passed\n'

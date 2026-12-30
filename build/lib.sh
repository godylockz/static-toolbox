#!/usr/bin/env bash

LIB_DIRECTORY=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=build/versions.env
source "${LIB_DIRECTORY}/versions.env"

BUILD_DIRECTORY=${BUILD_DIRECTORY:-/build}
OUTPUT_DIRECTORY=${OUTPUT_DIRECTORY:-/output}
DOWNLOAD_DIRECTORY=${DOWNLOAD_DIRECTORY:-${BUILD_DIRECTORY}/downloads}
SOURCE_DIRECTORY=${SOURCE_DIRECTORY:-${BUILD_DIRECTORY}/sources}
DEPENDENCY_DIRECTORY=${DEPENDENCY_DIRECTORY:-${BUILD_DIRECTORY}/dependencies}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '2')}

GCC_OPTS=${GCC_OPTS:--O2 -std=gnu17 -static -fPIC}
GXX_OPTS=${GXX_OPTS:--O2 -static -static-libstdc++ -fPIC}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

init_lib() {
    if [[ $# -ne 1 ]]; then
        die "init_lib requires an architecture"
    fi

    CURRENT_ARCH=$1
    case "$CURRENT_ARCH" in
        x86|x86_64|armhf|aarch64) ;;
        *) die "unsupported architecture: ${CURRENT_ARCH}" ;;
    esac

    mkdir -p "$BUILD_DIRECTORY" "$OUTPUT_DIRECTORY" "$DOWNLOAD_DIRECTORY" \
        "$SOURCE_DIRECTORY" "$DEPENDENCY_DIRECTORY"
    export CURRENT_ARCH
}

get_host_triple() {
    case "$CURRENT_ARCH" in
        x86) printf 'i686-unknown-linux-musl\n' ;;
        x86_64) printf 'x86_64-unknown-linux-musl\n' ;;
        armhf) printf 'arm-unknown-linux-musleabihf\n' ;;
        aarch64) printf 'aarch64-unknown-linux-musl\n' ;;
        *) die "unsupported architecture: ${CURRENT_ARCH:-unset}" ;;
    esac
}

get_build_triple() {
    printf 'x86_64-linux-gnu\n'
}

tool_version() {
    case "$1" in
        nmap) printf '%s\n' "$NMAP_VERSION" ;;
        tcpdump) printf '%s\n' "$TCPDUMP_VERSION" ;;
        openssh) printf '%s\n' "$OPENSSH_VERSION" ;;
        socat) printf '%s\n' "$SOCAT_VERSION" ;;
        gdb) printf '%s\n' "$GDB_VERSION" ;;
        strace) printf '%s\n' "$STRACE_VERSION" ;;
        tcpreplay) printf '%s\n' "$TCPREPLAY_VERSION" ;;
        *) die "unknown tool: $1" ;;
    esac
}

download_file() {
    if [[ $# -ne 3 ]]; then
        die "download_file requires URL, SHA-256, and destination"
    fi

    local url=$1
    local expected_sha256=$2
    local destination=$3
    local temporary_file="${destination}.partial.$$"
    local attempt failure

    mkdir -p "$(dirname -- "$destination")"
    if [[ -f "$destination" ]]; then
        if printf '%s  %s\n' "$expected_sha256" "$destination" | sha256sum --check --status; then
            return
        fi
        rm -f -- "$destination"
    fi

    for attempt in 1 2 3; do
        if curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --fail --location --show-error --silent --connect-timeout 15 --max-time 300 \
            --output "$temporary_file" "$url"; then
            if printf '%s  %s\n' "$expected_sha256" "$temporary_file" | sha256sum --check --status; then
                mv -- "$temporary_file" "$destination"
                return
            fi
            failure='checksum verification failed'
        else
            failure='download failed'
        fi
        rm -f -- "$temporary_file"
        if (( attempt < 3 )); then
            printf '%s for %s; retrying (%s/3)\n' "$failure" "$url" "$attempt" >&2
            sleep "$attempt"
        fi
    done
    die "${failure} for ${url}"
}

prepare_archive() {
    if [[ $# -ne 4 ]]; then
        die "prepare_archive requires name, URL, SHA-256, and archive suffix"
    fi

    local name=$1
    local url=$2
    local expected_sha256=$3
    local suffix=$4
    local archive="${DOWNLOAD_DIRECTORY}/${name}-${suffix}"
    local destination="${SOURCE_DIRECTORY}/${name}"
    local completion_marker="${destination}/.static-toolbox-extracted"

    if [[ -f "$completion_marker" ]] && \
        [[ $(cat "$completion_marker") == "$expected_sha256" ]]; then
        return
    fi

    download_file "$url" "$expected_sha256" "$archive"
    local extraction_directory
    extraction_directory=$(mktemp -d "${destination}.partial.XXXXXX")
    if ! tar --extract --file "$archive" --directory "$extraction_directory" \
        --strip-components=1; then
        rm -rf -- "$extraction_directory"
        die "archive extraction failed for ${name}"
    fi
    printf '%s\n' "$expected_sha256" >"${extraction_directory}/.static-toolbox-extracted"
    rm -rf -- "$destination"
    mv -- "$extraction_directory" "$destination"
}

prepare_git_source() {
    if [[ $# -ne 3 ]]; then
        die "prepare_git_source requires name, repository URL, and commit"
    fi

    local name=$1
    local repository_url=$2
    local expected_commit=$3
    local destination="${SOURCE_DIRECTORY}/${name}"

    local existing_commit
    if [[ -d "${destination}/.git" ]] && \
        existing_commit=$(git -C "$destination" rev-parse --verify HEAD 2>/dev/null); then
        [[ "$existing_commit" == "$expected_commit" ]] || \
            die "unexpected ${name} commit: ${existing_commit}"
        return
    fi

    mkdir -p "$destination"
    git -C "$destination" init --quiet
    if git -C "$destination" remote get-url origin >/dev/null 2>&1; then
        git -C "$destination" remote set-url origin "$repository_url"
    else
        git -C "$destination" remote add origin "$repository_url"
    fi
    local attempt fetched=0
    for attempt in 1 2 3; do
        if GIT_TERMINAL_PROMPT=0 timeout --kill-after=5s 300s \
            git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=30 -C "$destination" \
            fetch --quiet --depth=1 origin "$expected_commit"; then
            fetched=1
            break
        fi
        if (( attempt < 3 )); then
            printf 'source fetch failed for %s; retrying (%s/3)\n' "$name" "$attempt" >&2
            sleep "$attempt"
        fi
    done
    (( fetched )) || die "source fetch failed for ${name}"
    if ! git -C "$destination" checkout --quiet --detach FETCH_HEAD; then
        die "source checkout failed for ${name}"
    fi

    local actual_commit
    actual_commit=$(git -C "$destination" rev-parse HEAD)
    [[ "$actual_commit" == "$expected_commit" ]] || \
        die "commit verification failed for ${name}"
}

create_stage() {
    if [[ $# -ne 2 ]]; then
        die "create_stage requires tool and version"
    fi

    STAGE_DIRECTORY="${OUTPUT_DIRECTORY}/$1-$2-linux-${CURRENT_ARCH}"
    if [[ -e "$STAGE_DIRECTORY" ]]; then
        die "staging directory already exists: ${STAGE_DIRECTORY}"
    fi
    mkdir -p "${STAGE_DIRECTORY}/bin" "${STAGE_DIRECTORY}/LICENSES"
    cp "${LIB_DIRECTORY}/versions.env" "${STAGE_DIRECTORY}/SOURCE-MANIFEST.env"
    export STAGE_DIRECTORY
}

copy_license() {
    if [[ $# -ne 3 ]]; then
        die "copy_license requires source directory, source file, and output name"
    fi
    cp "$1/$2" "${STAGE_DIRECTORY}/LICENSES/$3"
}

strip_binary() {
    if [[ $# -ne 1 || ! -f $1 ]]; then
        die "cannot strip missing binary: ${1:-unset}"
    fi
    local strip_tool
    if ! strip_tool=$(gcc -print-prog-name=strip); then
        die 'cannot resolve target strip tool'
    fi
    [[ -x "$strip_tool" ]] || die "target strip tool is not executable: ${strip_tool}"
    "$strip_tool" "$1"
}

get_static_atomic_archive() {
    local atomic_archive
    if ! atomic_archive=$(gcc -print-file-name=libatomic.a); then
        die 'cannot resolve static libatomic archive'
    fi
    [[ -f "$atomic_archive" ]] || die "static libatomic archive not found: ${atomic_archive}"
    printf '%s\n' "$atomic_archive"
}

install_host_toolchain() {
    HOST_CC=/usr/bin/gcc
    HOST_CXX=/usr/bin/g++
    [[ -x "$HOST_CC" ]] || die "native build compiler is not installed: ${HOST_CC}"
    [[ -x "$HOST_CXX" ]] || die "native build compiler is not installed: ${HOST_CXX}"
    export HOST_CC HOST_CXX
}

dependency_build_key() {
    local compiler_info compiler_files recipe
    compiler_info=$(gcc -v 2>&1 && g++ -v 2>&1) || die 'cannot identify target compilers'
    compiler_files=$(sha256sum -- "$(command -v gcc)" "$(command -v g++)") || \
        die 'cannot fingerprint target compilers'
    recipe=$(sha256sum -- "${LIB_DIRECTORY}/lib.sh") || die 'cannot fingerprint library recipes'
    recipe=${recipe%% *}
    {
        printf '%s\0' "$CURRENT_ARCH" "${TOOLCHAIN_IMAGE:-}" "${TOOLCHAIN_TRIPLE:-}" \
            "${TOOLCHAIN_ROOT:-}" "$GCC_OPTS" "$GXX_OPTS" "$compiler_info" \
            "$compiler_files" "$recipe" "${CPPFLAGS:-}" "${LDFLAGS:-}" \
            "${LIBS:-}" "${AR:-}" "${RANLIB:-}" "${PKG_CONFIG_PATH:-}" \
            "${PKG_CONFIG_LIBDIR:-}" "${PKG_CONFIG_SYSROOT_DIR:-}" \
            "${CPATH:-}" "${C_INCLUDE_PATH:-}" "${CPLUS_INCLUDE_PATH:-}" \
            "${LIBRARY_PATH:-}" "${CONFIG_SITE:-}" "${CFLAGS:-}" "${CXXFLAGS:-}" "$@"
    } | sha256sum | cut -d ' ' -f 1
}

prepare_dependency_source() {
    local name=$1 url=$2 expected_sha256=$3 suffix=$4 key=$5
    # Keep the canonical tree for license callers, and build from a fresh keyed tree.
    prepare_archive "$name" "$url" "$expected_sha256" "$suffix"
    local source_root="${BUILD_DIRECTORY}/dependency-sources/${key}"
    mkdir -p "$source_root"
    SOURCE_DIRECTORY="$source_root" prepare_archive "$name" "$url" "$expected_sha256" "$suffix"
    DEPENDENCY_SOURCE_DIRECTORY="${source_root}/${name}"
}

lib_build_openssl() {
    local key
    key=$(dependency_build_key openssl "${OPENSSL_VERSION}" "${OPENSSL_SOURCE_SHA256}") || die 'cannot resolve OpenSSL build inputs'
    OPENSSL_PREFIX="${DEPENDENCY_DIRECTORY}/openssl-${OPENSSL_VERSION}-${CURRENT_ARCH}-${key}"
    if [[ -f "${OPENSSL_PREFIX}/lib/libssl.a" && -f "${OPENSSL_PREFIX}/.static-toolbox-built" ]] && \
        [[ $(cat "${OPENSSL_PREFIX}/.static-toolbox-built") == "$key" ]]; then
        export OPENSSL_PREFIX
        return
    fi

    prepare_dependency_source "openssl-${OPENSSL_VERSION}" "$OPENSSL_SOURCE_URL" \
        "$OPENSSL_SOURCE_SHA256" "openssl-${OPENSSL_VERSION}.tar.gz" "$key"
    local source_dir=$DEPENDENCY_SOURCE_DIRECTORY
    local openssl_target
    case "$CURRENT_ARCH" in
        x86) openssl_target=linux-generic32 ;;
        armhf) openssl_target=linux-armv4 ;;
        x86_64) openssl_target=linux-x86_64 ;;
        aarch64) openssl_target=linux-aarch64 ;;
    esac

    pushd "$source_dir" >/dev/null || return
    CC=gcc CFLAGS="$GCC_OPTS" ./Configure "$openssl_target" no-shared no-module no-tests \
        --prefix="$OPENSSL_PREFIX" --openssldir=/etc/ssl --libdir=lib || die 'OpenSSL configure failed'
    make -j"$JOBS" build_libs || die 'OpenSSL build failed'
    make install_dev || die 'OpenSSL installation failed'
    popd >/dev/null || return
    printf '%s\n' "$key" >"${OPENSSL_PREFIX}/.static-toolbox-built"
    export OPENSSL_PREFIX
}

lib_build_zlib() {
    local key
    key=$(dependency_build_key zlib "${ZLIB_VERSION}" "${ZLIB_SOURCE_SHA256}") || die 'cannot resolve zlib build inputs'
    ZLIB_PREFIX="${DEPENDENCY_DIRECTORY}/zlib-${ZLIB_VERSION}-${CURRENT_ARCH}-${key}"
    if [[ -f "${ZLIB_PREFIX}/lib/libz.a" && -f "${ZLIB_PREFIX}/.static-toolbox-built" ]] && \
        [[ $(cat "${ZLIB_PREFIX}/.static-toolbox-built") == "$key" ]]; then
        export ZLIB_PREFIX
        return
    fi

    prepare_dependency_source "zlib-${ZLIB_VERSION}" "$ZLIB_SOURCE_URL" \
        "$ZLIB_SOURCE_SHA256" "zlib-${ZLIB_VERSION}.tar.gz" "$key"
    local source_dir=$DEPENDENCY_SOURCE_DIRECTORY
    pushd "$source_dir" >/dev/null || return
    CC=gcc CFLAGS="$GCC_OPTS" ./configure --static --prefix="$ZLIB_PREFIX" || die 'zlib configure failed'
    make -j"$JOBS" || die 'zlib build failed'
    make install || die 'zlib installation failed'
    popd >/dev/null || return
    printf '%s\n' "$key" >"${ZLIB_PREFIX}/.static-toolbox-built"
    export ZLIB_PREFIX
}

lib_build_libpcap() {
    local key
    key=$(dependency_build_key libpcap "${LIBPCAP_VERSION}" "${LIBPCAP_SOURCE_SHA256}") || die 'cannot resolve libpcap build inputs'
    LIBPCAP_PREFIX="${DEPENDENCY_DIRECTORY}/libpcap-${LIBPCAP_VERSION}-${CURRENT_ARCH}-${key}"
    if [[ -f "${LIBPCAP_PREFIX}/lib/libpcap.a" && -f "${LIBPCAP_PREFIX}/.static-toolbox-built" ]] && \
        [[ $(cat "${LIBPCAP_PREFIX}/.static-toolbox-built") == "$key" ]]; then
        export LIBPCAP_PREFIX
        return
    fi

    prepare_dependency_source "libpcap-${LIBPCAP_VERSION}" "$LIBPCAP_SOURCE_URL" \
        "$LIBPCAP_SOURCE_SHA256" "libpcap-${LIBPCAP_VERSION}.tar.xz" "$key"
    local source_dir=$DEPENDENCY_SOURCE_DIRECTORY
    pushd "$source_dir" >/dev/null || return
    CC=gcc CFLAGS="$GCC_OPTS" LDFLAGS=-static ./configure \
        --build="$(get_build_triple)" \
        --host="$(get_host_triple)" \
        --prefix="$LIBPCAP_PREFIX" \
        --disable-shared \
        --disable-bluetooth \
        --disable-dbus \
        --disable-netmap \
        --disable-rdma \
        --disable-usb \
        --without-libnl || die 'libpcap configure failed'
    make -j"$JOBS" || die 'libpcap build failed'
    make install || die 'libpcap installation failed'
    popd >/dev/null || return
    printf '%s\n' "$key" >"${LIBPCAP_PREFIX}/.static-toolbox-built"
    export LIBPCAP_PREFIX
}

lib_build_gmp() {
    local key
    key=$(dependency_build_key gmp "${GMP_VERSION}" "${GMP_SOURCE_SHA256}") || die 'cannot resolve GMP build inputs'
    GMP_PREFIX="${DEPENDENCY_DIRECTORY}/gmp-${GMP_VERSION}-${CURRENT_ARCH}-${key}"
    if [[ -f "${GMP_PREFIX}/lib/libgmp.a" && -f "${GMP_PREFIX}/.static-toolbox-built" ]] && \
        [[ $(cat "${GMP_PREFIX}/.static-toolbox-built") == "$key" ]]; then
        export GMP_PREFIX
        return
    fi

    prepare_dependency_source "gmp-${GMP_VERSION}" "$GMP_SOURCE_URL" \
        "$GMP_SOURCE_SHA256" "gmp-${GMP_VERSION}.tar.xz" "$key"
    local source_dir=$DEPENDENCY_SOURCE_DIRECTORY
    local build_dir="${BUILD_DIRECTORY}/gmp-build-${key}"
    mkdir -p "$build_dir"
    pushd "$build_dir" >/dev/null || return
    CC=gcc CFLAGS="$GCC_OPTS" LDFLAGS=-static "$source_dir/configure" \
        --build="$(get_build_triple)" \
        --host="$(get_host_triple)" \
        --prefix="$GMP_PREFIX" \
        --disable-shared \
        --enable-static || die 'GMP configure failed'
    make -j"$JOBS" || die 'GMP build failed'
    make install || die 'GMP installation failed'
    popd >/dev/null || return
    printf '%s\n' "$key" >"${GMP_PREFIX}/.static-toolbox-built"
    export GMP_PREFIX
}

lib_build_mpfr() {
    [[ -n ${GMP_PREFIX:-} ]] || die "GMP must be built before MPFR"
    local key
    key=$(dependency_build_key mpfr "${MPFR_VERSION}" "${MPFR_SOURCE_SHA256}" \
        "$GMP_VERSION" "$GMP_SOURCE_SHA256" "$GMP_PREFIX") || die 'cannot resolve MPFR build inputs'
    MPFR_PREFIX="${DEPENDENCY_DIRECTORY}/mpfr-${MPFR_VERSION}-${CURRENT_ARCH}-${key}"
    if [[ -f "${MPFR_PREFIX}/lib/libmpfr.a" && -f "${MPFR_PREFIX}/.static-toolbox-built" ]] && \
        [[ $(cat "${MPFR_PREFIX}/.static-toolbox-built") == "$key" ]]; then
        export MPFR_PREFIX
        return
    fi

    prepare_dependency_source "mpfr-${MPFR_VERSION}" "$MPFR_SOURCE_URL" \
        "$MPFR_SOURCE_SHA256" "mpfr-${MPFR_VERSION}.tar.xz" "$key"
    local source_dir=$DEPENDENCY_SOURCE_DIRECTORY
    local build_dir="${BUILD_DIRECTORY}/mpfr-build-${key}"
    mkdir -p "$build_dir"
    pushd "$build_dir" >/dev/null || return
    CC=gcc CFLAGS="$GCC_OPTS" LDFLAGS=-static "$source_dir/configure" \
        --build="$(get_build_triple)" \
        --host="$(get_host_triple)" \
        --prefix="$MPFR_PREFIX" \
        --with-gmp="$GMP_PREFIX" \
        --disable-shared \
        --enable-static || die 'MPFR configure failed'
    make -j"$JOBS" || die 'MPFR build failed'
    make install || die 'MPFR installation failed'
    popd >/dev/null || return
    printf '%s\n' "$key" >"${MPFR_PREFIX}/.static-toolbox-built"
    export MPFR_PREFIX
}

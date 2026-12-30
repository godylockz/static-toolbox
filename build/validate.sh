#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 4 ]]; then
    printf 'Usage: %s <tool> <version> <arch> <stage-directory>\n' "$0" >&2
    exit 2
fi

tool=$1
version=$2
architecture=$3
stage_directory=$4

if [[ ! -d "$stage_directory" ]]; then
    printf 'Missing stage directory: %s\n' "$stage_directory" >&2
    exit 1
fi

case "$tool" in
    nmap) binaries=(nmap ncat nping) ;;
    tcpdump) binaries=(tcpdump) ;;
    openssh) binaries=(ssh sshd sshd-auth sshd-session scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan ssh-keysign ssh-pkcs11-helper ssh-sk-helper sftp-server) ;;
    socat) binaries=(socat) ;;
    gdb) binaries=(gdb gdbserver) ;;
    strace) binaries=(strace) ;;
    tcpreplay) binaries=(tcpreplay tcpreplay-edit tcprewrite tcpprep tcpcapinfo tcpbridge tcpliveplay) ;;
    *) printf 'Unknown tool: %s\n' "$tool" >&2; exit 2 ;;
esac

case "$architecture" in
    x86) architecture_pattern='Intel (80386|i386)'; runner=() ;;
    x86_64) architecture_pattern='x86-64'; runner=() ;;
    armhf) architecture_pattern='ARM,.*EABI5'; runner=(qemu-arm) ;;
    aarch64) architecture_pattern='ARM aarch64'; runner=(qemu-aarch64) ;;
    *) printf 'Unknown architecture: %s\n' "$architecture" >&2; exit 2 ;;
esac

run_target() {
    timeout --kill-after=2s 30s "${runner[@]}" "$@"
}

fixture_directory=$(mktemp -d)
capture_fixture="${fixture_directory}/input.pcap"
listener_pid=
cleanup() {
    if [[ -n $listener_pid ]]; then
        kill "$listener_pid" 2>/dev/null || true
        wait "$listener_pid" 2>/dev/null || true
    fi
    rm -rf -- "$fixture_directory"
}
trap cleanup EXIT
# Keep host OpenSSL provider configuration out of the smoke environment.
export OPENSSL_CONF=/dev/null LC_ALL=C

write_capture_fixture() {
    # One Ethernet/IPv4 ICMP echo packet with payload for both offline parsers.
    printf '\xd4\xc3\xb2\xa1\x02\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\xff\xff\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x42\x00\x00\x00\x42\x00\x00\x00\xff\xff\xff\xff\xff\xff\x00\x11\x22\x33\x44\x55\x08\x00\x45\x00\x00\x34\x00\x01\x00\x00\x40\x01\x7c\xc6\x7f\x00\x00\x01\x7f\x00\x00\x01\x08\x00\xf7\xfd\x00\x01\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00' >"$1"
}

for binary in "${binaries[@]}"; do
    binary_path="${stage_directory}/bin/${binary}"
    if [[ ! -x "$binary_path" ]]; then
        printf 'Missing executable: %s\n' "$binary_path" >&2
        exit 1
    fi

    file_output=$(file --brief "$binary_path")
    if [[ ! $file_output =~ $architecture_pattern ]]; then
        printf 'Wrong architecture for %s: %s\n' "$binary" "$file_output" >&2
        exit 1
    fi
    if [[ $file_output != *"statically linked"* && $file_output != *"static-pie linked"* ]]; then
        printf 'Binary is not static: %s: %s\n' "$binary" "$file_output" >&2
        exit 1
    fi
    if ! program_headers=$(readelf --program-headers "$binary_path"); then
        printf 'Cannot inspect program headers: %s\n' "$binary" >&2
        exit 1
    fi
    if grep -q 'INTERP' <<<"$program_headers"; then
        printf 'Binary has a dynamic interpreter: %s\n' "$binary" >&2
        exit 1
    fi
    if ! dynamic_section=$(readelf --dynamic "$binary_path" 2>/dev/null); then
        printf 'Cannot inspect dynamic section: %s\n' "$binary" >&2
        exit 1
    fi
    if grep -q 'NEEDED' <<<"$dynamic_section"; then
        printf 'Binary has a dynamic dependency: %s\n' "$binary" >&2
        exit 1
    fi
done

case "$tool" in
    nmap)
        export NMAPDIR="${stage_directory}/share/nmap"
        [[ -s "$NMAPDIR/nmap-services" && -s "$NMAPDIR/nmap-service-probes" ]]
        version_output=$(run_target "${stage_directory}/bin/nmap" --version)
        actual_version=$(sed -n 's/^Nmap version \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        version_output=$(run_target "${stage_directory}/bin/ncat" --version 2>&1)
        actual_version=$(sed -n 's/^Ncat: Version \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        version_output=$(run_target "${stage_directory}/bin/nping" --version)
        actual_version=$(sed -n 's/^Nping version \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        # Script loading exercises NSE and the static legacy provider without network traffic.
        cat >"${fixture_directory}/provider-smoke.nse" <<'EOF'
local openssl = require "openssl"
assert(#openssl.md4("fixture") == 16, "legacy provider smoke failed")
description = "Static OpenSSL provider smoke"
author = "static-toolbox"
license = "Same as Nmap--See https://nmap.org/book/man-legal.html"
categories = {"safe"}
prerule = function() return false end
action = function() return "provider smoke" end
EOF
        provider_output=$(OPENSSL_MODULES="${fixture_directory}/no-modules" \
            run_target "${stage_directory}/bin/nmap" --script-help "${fixture_directory}/provider-smoke.nse")
        grep -Fq 'Static OpenSSL provider smoke' <<<"$provider_output"
        if [[ ${#runner[@]} -eq 0 ]]; then
            : >"${fixture_directory}/listener-log"
            timeout --kill-after=2s 30s "${stage_directory}/bin/ncat" \
                --listen --keep-open --verbose --exec /bin/cat 127.0.0.1 0 \
                >"${fixture_directory}/listener-output" 2>"${fixture_directory}/listener-log" &
            listener_pid=$!
            port=
            for (( attempt=0; attempt<50; attempt++ )); do
                port=$(sed -nE 's/^Ncat: Listening on 127[.]0[.]0[.]1:([0-9]+)[.]?$/\1/p' \
                    "${fixture_directory}/listener-log")
                if [[ -n $port ]]; then break; fi
                if ! kill -0 "$listener_pid" 2>/dev/null; then
                    cat "${fixture_directory}/listener-log" >&2
                    exit 1
                fi
                sleep 0.1
            done
            if [[ ! $port =~ ^[0-9]+$ ]]; then
                cat "${fixture_directory}/listener-log" >&2
                printf 'Ncat listener did not report a bound port.\n' >&2
                exit 1
            fi
            scan_output=$(run_target "${stage_directory}/bin/nmap" \
                --unprivileged -n -Pn -sT -p "$port" 127.0.0.1 -oG -)
            grep -Fq "${port}/open/tcp/" <<<"$scan_output"
            printf 'Ncat smoke\n' >"${fixture_directory}/ncat-input"
            run_target "${stage_directory}/bin/ncat" --wait 5 --idle-timeout 5 127.0.0.1 "$port" \
                <"${fixture_directory}/ncat-input" >"${fixture_directory}/ncat-output"
            cmp "${fixture_directory}/ncat-input" "${fixture_directory}/ncat-output"
        fi
        ;;
    tcpdump)
        version_output=$(run_target "${stage_directory}/bin/tcpdump" --version 2>&1)
        actual_version=$(sed -n 's/^tcpdump version \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        write_capture_fixture "$capture_fixture"
        packet_output=$(run_target "${stage_directory}/bin/tcpdump" -n -r "$capture_fixture")
        grep -Fq 'ICMP echo request' <<<"$packet_output"
        ;;
    openssh)
        version_output=$(run_target "${stage_directory}/bin/ssh" -V 2>&1)
        actual_version=$(sed -n 's/^OpenSSH_\([^,[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        run_target "${stage_directory}/bin/ssh-keygen" -q -t ed25519 -N '' \
            -f "${fixture_directory}/host_key"
        mkdir -p /var/empty
        chmod 0755 /var/empty
        run_target "${stage_directory}/bin/sshd" -t \
            -f /dev/null \
            -h "${fixture_directory}/host_key" \
            -o "SshdAuthPath=${stage_directory}/bin/sshd-auth" \
            -o "SshdSessionPath=${stage_directory}/bin/sshd-session"
        ;;
    socat)
        version_output=$(run_target "${stage_directory}/bin/socat" -V 2>&1)
        actual_version=$(sed -n 's/^socat version \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        grep -Fq '#define WITH_OPENSSL 1' <<<"$version_output"
        printf 'socat smoke\n' >"${fixture_directory}/socat-input"
        run_target "${stage_directory}/bin/socat" -u STDIN STDOUT \
            <"${fixture_directory}/socat-input" >"${fixture_directory}/socat-output"
        cmp "${fixture_directory}/socat-input" "${fixture_directory}/socat-output"
        ;;
    gdb)
        version_output=$(run_target "${stage_directory}/bin/gdb" --version)
        actual_version=$(sed -n 's/^GNU gdb (GDB) \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        version_output=$(run_target "${stage_directory}/bin/gdbserver" --version)
        actual_version=$(sed -n 's/^GNU gdbserver (GDB) \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        expression_output=$(run_target "${stage_directory}/bin/gdb" -nx -nh -batch \
            -ex 'printf "%d\n", 6 * 7')
        [[ $expression_output == 42 ]]
        ;;
    strace)
        version_output=$(run_target "${stage_directory}/bin/strace" -V)
        actual_version=$(sed -n 's/^strace -- version \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        if [[ ${#runner[@]} -eq 0 ]]; then
            compiler_flags=()
            if [[ $architecture == x86 ]]; then compiler_flags=(-m32); fi
            printf 'int main(void) { return 0; }\n' | gcc "${compiler_flags[@]}" -static -x c - \
                -o "${fixture_directory}/trace-fixture"
            run_target "${stage_directory}/bin/strace" -o "${fixture_directory}/strace-log" \
                "${fixture_directory}/trace-fixture"
            grep -Fq 'exit_group(0)' "${fixture_directory}/strace-log"
        else
            printf 'Skipping strace ptrace smoke under user-mode QEMU; version check passed.\n'
        fi
        ;;
    tcpreplay)
        # tcpreplay initializes live-interface state before parsing --version and
        # exits 255 under user-mode QEMU. tcprewrite uses the same suite version
        # without requiring a live packet interface.
        version_output=$(run_target "${stage_directory}/bin/tcprewrite" --version 2>&1)
        actual_version=$(sed -n 's/^tcprewrite version: \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        version_output=$(run_target "${stage_directory}/bin/tcpcapinfo" --version 2>&1)
        actual_version=$(sed -n 's/^tcpcapinfo version: \([^[:space:]]*\).*/\1/p' <<<"$version_output")
        [[ $actual_version == "$version" ]]
        write_capture_fixture "$capture_fixture"
        run_target "${stage_directory}/bin/tcprewrite" --infile="$capture_fixture" \
            --outfile="${fixture_directory}/rewritten.pcap" \
            --srcipmap=127.0.0.1/32:192.0.2.1/32 --dstipmap=127.0.0.1/32:192.0.2.2/32 --fixcsum
        # Skip the pcap header, record header, Ethernet header, and IPv4 prefix.
        rewritten_addresses=$(od -An -tx1 -j66 -N8 "${fixture_directory}/rewritten.pcap" | tr -d ' \n')
        [[ $rewritten_addresses == c0000201c0000202 ]]
        run_target "${stage_directory}/bin/tcpcapinfo" "${fixture_directory}/rewritten.pcap" \
            >"${fixture_directory}/packet-info"
        grep -Eq '^1[[:space:]].*[[:space:]]OK$' "${fixture_directory}/packet-info"
        ;;
esac

printf 'Validated %s %s for %s\n' "$tool" "$version" "$architecture"

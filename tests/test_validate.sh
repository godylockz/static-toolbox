#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf -- "$test_dir"' EXIT
mkdir -p "$test_dir/bin" "$test_dir/tmp" "$test_dir/stages"
export TMPDIR="$test_dir/tmp"

cat >"$test_dir/bin/file" <<'EOF'
#!/usr/bin/env bash
if [[ $MOCK_MODE == wrong-architecture ]]; then printf 'ELF ARM, statically linked\n'; exit; fi
case "$MOCK_ARCH" in
    x86) machine='Intel 80386' ;;
    x86_64) machine=x86-64 ;;
    armhf) machine='ARM, EABI5' ;;
    aarch64) machine='ARM aarch64' ;;
esac
if [[ $MOCK_MODE == dynamic-link ]]; then
    printf 'ELF %s, dynamically linked\n' "$machine"
else
    printf 'ELF %s, statically linked\n' "$machine"
fi
EOF

cat >"$test_dir/bin/readelf" <<'EOF'
#!/usr/bin/env bash
case "$1:$MOCK_MODE" in
    --program-headers:program-failure|--dynamic:dynamic-failure) exit 7 ;;
    --program-headers:interpreter) printf 'INTERP\n' ;;
    --dynamic:dependency) printf 'NEEDED libfixture.so\n' ;;
esac
EOF

cat >"$test_dir/bin/timeout" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == --kill-after=2s && $2 == 30s ]]
shift 2
exec "$@"
EOF

cat >"$test_dir/bin/gcc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ " $* " == *' -static '* ]]
if [[ $MOCK_ARCH == x86 ]]; then [[ " $* " == *' -m32 '* ]]; fi
while (( $# )); do
    if [[ $1 == -o ]]; then output=$2; shift; fi
    shift
done
cat >/dev/null
printf '#!/usr/bin/env bash\nexit 0\n' >"$output"
chmod +x "$output"
EOF

cat >"$test_dir/bin/qemu-arm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'qemu\n' >>"$MOCK_RUNNER_LOG"
exec "$@"
EOF
cp "$test_dir/bin/qemu-arm" "$test_dir/bin/qemu-aarch64"

cat >"$test_dir/bin/mkdir" <<'EOF'
#!/usr/bin/env bash
if [[ $# == 2 && $1 == -p && $2 == /var/empty ]]; then exit 0; fi
exec "$REAL_MKDIR" "$@"
EOF
cat >"$test_dir/bin/chmod" <<'EOF'
#!/usr/bin/env bash
if [[ $# == 2 && $1 == 0755 && $2 == /var/empty ]]; then exit 0; fi
exec "$REAL_CHMOD" "$@"
EOF

cat >"$test_dir/target" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
program=${0##*/}
printf '%s %s\n' "$program" "$*" >>"$MOCK_COMMAND_LOG"
emit_version() {
    local banner=$1 reported=1.0 selected=0
    if [[ -z $MOCK_BAD_PROGRAM || $MOCK_BAD_PROGRAM == "$program" ]]; then
        selected=1
        case "$MOCK_MODE" in
            wrong-version|version-decoy|duplicate-version) reported=1.1 ;;
            prefix-version) reported=1.00 ;;
            suffix-version) reported=1.0extra ;;
        esac
    fi
    printf '%s\n' "${banner//@VERSION@/$reported}"
    if (( selected )) && [[ $MOCK_MODE == version-decoy ]]; then
        printf 'diagnostic: %s\n' "${banner//@VERSION@/1.0}"
    elif (( selected )) && [[ $MOCK_MODE == duplicate-version ]]; then
        printf '%s\n' "${banner//@VERSION@/1.0}"
    fi
}
case "$program" in
    nmap)
        if [[ $1 == --version ]]; then emit_version 'Nmap version @VERSION@ ( https://nmap.org )'; exit; fi
        if [[ $1 == --script-help ]]; then
            [[ ! -e $OPENSSL_MODULES && -s $2 ]]
            grep -Fq 'openssl.md4("fixture")' "$2"
            if [[ $MOCK_MODE == broken-provider ]]; then exit 1; fi
            printf 'Static OpenSSL provider smoke\n'
            exit
        fi
        [[ " $* " == *' -sT '* && " $* " == *' --unprivileged '* ]]
        if [[ $MOCK_MODE == broken-scan ]]; then printf 'Ports: 42000/closed/tcp/\n'; else printf 'Ports: 42000/open/tcp/\n'; fi
        ;;
    ncat)
        if [[ $1 == --version ]]; then emit_version 'Ncat: Version @VERSION@ ( https://nmap.org/ncat )'; exit; fi
        if [[ $1 == --listen ]]; then
            printf '%s\n' "$$" >"$MOCK_PID_FILE"
            if [[ $MOCK_MODE == broken-listener ]]; then exit 7; fi
            printf 'Ncat: Listening on 127.0.0.1:42000\n' >&2
            exec sleep 30
        fi
        if [[ $MOCK_MODE == broken-echo ]]; then printf 'broken\n'; else cat; fi
        ;;
    nping)
        [[ $1 == --version ]]
        printf '\n'
        emit_version 'Nping version @VERSION@ ( https://nmap.org/nping )'
        ;;
    gdbserver)
        [[ $1 == --version ]]
        emit_version 'GNU gdbserver (GDB) @VERSION@'
        ;;
    tcpdump)
        if [[ $1 == --version ]]; then emit_version 'tcpdump version @VERSION@'; exit; fi
        [[ $1 == -n && $2 == -r && -s $3 ]]
        if [[ $MOCK_MODE != broken-capture ]]; then printf 'IP fixture: ICMP echo request\n'; fi
        ;;
    ssh) [[ $1 == -V ]]; emit_version 'OpenSSH_@VERSION@, OpenSSL 4.1.1' ;;
    ssh-keygen)
        while (( $# )); do
            if [[ $1 == -f ]]; then touch "$2"; exit; fi
            shift
        done
        exit 99
        ;;
    sshd)
        while (( $# )); do
            if [[ $1 == -h ]]; then [[ -f $2 ]]; exit; fi
            shift
        done
        exit 99
        ;;
    socat)
        if [[ $1 == -V ]]; then
            printf 'socat by Fixture contributors\n'
            emit_version 'socat version @VERSION@ on fixture-date'
            printf '#define WITH_OPENSSL 1\n'
            exit
        fi
        [[ $* == '-u STDIN STDOUT' ]]
        if [[ $MOCK_MODE == broken-copy ]]; then printf 'broken\n'; else cat; fi
        ;;
    gdb)
        if [[ $1 == --version ]]; then emit_version 'GNU gdb (GDB) @VERSION@'; exit; fi
        [[ $1 == -nx && $2 == -nh && $3 == -batch && $4 == -ex ]]
        if [[ $MOCK_MODE == broken-expression ]]; then printf '41\n'; else printf '42\n'; fi
        ;;
    strace)
        if [[ $1 == -V ]]; then emit_version 'strace -- version @VERSION@'; exit; fi
        [[ $MOCK_ARCH == x86 || $MOCK_ARCH == x86_64 ]]
        [[ $1 == -o && -x $3 ]]
        "$3"
        if [[ $MOCK_MODE == broken-trace ]]; then printf 'exit_group(1)\n' >"$2"; else printf 'exit_group(0)\n' >"$2"; fi
        ;;
    tcprewrite)
        if [[ $1 == --version ]]; then emit_version 'tcprewrite version: @VERSION@ (build fixture)'; exit; fi
        for argument in "$@"; do
            case "$argument" in --infile=*) input=${argument#*=} ;; --outfile=*) output=${argument#*=} ;; esac
        done
        cp "$input" "$output"
        if [[ $MOCK_MODE != broken-rewrite ]]; then
            printf '\xc0\x00\x02\x01\xc0\x00\x02\x02' | dd of="$output" bs=1 seek=66 conv=notrunc status=none
        fi
        ;;
    tcpcapinfo)
        if [[ $1 == --version ]]; then emit_version 'tcpcapinfo version: @VERSION@ (build fixture)'; exit; fi
        [[ -s $1 ]]
        if [[ $MOCK_MODE == broken-pcap ]]; then printf 'bad capture\n'; else printf '1\t66\t66\t0.0\tfixture\tOK\n'; fi
        ;;
    *) printf 'Unexpected program invocation: %s\n' "$program" >&2; exit 99 ;;
esac
EOF
chmod +x "$test_dir/bin/"* "$test_dir/target"
export REAL_MKDIR REAL_CHMOD
REAL_MKDIR=$(command -v mkdir)
REAL_CHMOD=$(command -v chmod)
export PATH="$test_dir/bin:$PATH"
export MOCK_COMMAND_LOG="$test_dir/commands" MOCK_RUNNER_LOG="$test_dir/runner" MOCK_PID_FILE="$test_dir/listener-pid"
run_count=0

run_validate() {
    local tool=$1 expected=$2 status=0 binary
    run_count=$((run_count + 1))
    local stage="$test_dir/stages/$run_count"
    mkdir -p "$stage/bin" "$stage/share/nmap"
    case "$tool" in
        nmap) binaries=(nmap ncat nping) ;;
        tcpdump) binaries=(tcpdump) ;;
        openssh) binaries=(ssh sshd sshd-auth sshd-session scp sftp ssh-add ssh-agent ssh-keygen ssh-keyscan ssh-keysign ssh-pkcs11-helper ssh-sk-helper sftp-server) ;;
        socat) binaries=(socat) ;;
        gdb) binaries=(gdb gdbserver) ;;
        strace) binaries=(strace) ;;
        tcpreplay) binaries=(tcpreplay tcpreplay-edit tcprewrite tcpprep tcpcapinfo tcpbridge tcpliveplay) ;;
    esac
    for binary in "${binaries[@]}"; do cp "$test_dir/target" "$stage/bin/$binary"; done
    if [[ $MOCK_MODE != missing-data ]]; then
        printf 'fixture services\n' >"$stage/share/nmap/nmap-services"
        printf 'fixture probes\n' >"$stage/share/nmap/nmap-service-probes"
    fi
    : >"$MOCK_COMMAND_LOG"
    : >"$MOCK_RUNNER_LOG"
    : >"$MOCK_PID_FILE"
    bash "$root/build/validate.sh" "$tool" 1.0 "$MOCK_ARCH" "$stage" >"$test_dir/result.log" 2>&1 || status=$?
    if [[ $status != "$expected" ]]; then
        cat "$test_dir/result.log" >&2
        printf '%s/%s/%s: expected exit %s, got %s\n' "$tool" "$MOCK_ARCH" "$MOCK_MODE" "$expected" "$status" >&2
        exit 1
    fi
    [[ -z $(ls -A "$TMPDIR") ]]
    if [[ -s $MOCK_PID_FILE ]] && kill -0 "$(cat "$MOCK_PID_FILE")" 2>/dev/null; then
        printf 'Ncat smoke listener was not cleaned up\n' >&2
        exit 1
    fi
}

export MOCK_MODE=current MOCK_BAD_PROGRAM=
for architecture in x86 x86_64 armhf aarch64; do
    export MOCK_ARCH=$architecture
    for tool in nmap tcpdump openssh socat gdb strace tcpreplay; do run_validate "$tool" 0; done
    if [[ $architecture == armhf || $architecture == aarch64 ]]; then
        [[ -s "$MOCK_RUNNER_LOG" ]]
        run_validate strace 0
        grep -Fq 'Skipping strace ptrace smoke under user-mode QEMU' "$test_dir/result.log"
    fi
done

export MOCK_ARCH=x86_64
for mode in program-failure dynamic-failure interpreter dependency wrong-architecture dynamic-link; do
    export MOCK_MODE=$mode
    run_validate socat 1
    [[ ! -s $MOCK_COMMAND_LOG ]]
done
for pair in 'nmap missing-data' 'nmap broken-provider' 'nmap broken-listener' 'nmap broken-scan' 'nmap broken-echo' 'tcpdump broken-capture' 'socat broken-copy' 'gdb broken-expression' 'strace broken-trace' 'tcpreplay broken-rewrite' 'tcpreplay broken-pcap'; do
    read -r tool MOCK_MODE <<<"$pair"
    export MOCK_MODE
    run_validate "$tool" 1
done

for mode in prefix-version suffix-version wrong-version version-decoy duplicate-version; do
    export MOCK_MODE=$mode MOCK_BAD_PROGRAM=
    for tool in nmap tcpdump openssh socat gdb strace tcpreplay; do run_validate "$tool" 1; done
    for pair in 'nmap ncat' 'nmap nping' 'gdb gdbserver' 'tcpreplay tcpcapinfo'; do
        read -r tool MOCK_BAD_PROGRAM <<<"$pair"
        export MOCK_BAD_PROGRAM
        run_validate "$tool" 1
    done
done
export MOCK_BAD_PROGRAM=

printf 'binary validation tests passed\n'

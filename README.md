# static-toolbox

`static-toolbox` publishes current, portable Linux binaries for incident response,
security testing, and deployment to minimal hosts where the normal package manager
or runtime libraries are unavailable. A good release is reproducible from pinned
sources, statically linked with musl, validated on every supported architecture, and
downloadable with a matching SHA-256 file.

## Published toolset

| Tool | Version | Included programs |
| --- | --- | --- |
| Nmap | 7.993 | `nmap`, `ncat`, `nping`, and Nmap data files |
| tcpdump | 4.99.7 | `tcpdump` with libpcap 1.11.1 |
| OpenSSH | 10.7p2 | Client, server, required helpers, key, agent, SCP, and SFTP programs |
| socat | 1.8.1.3 | `socat` with OpenSSL support |
| GDB | 18.1 | `gdb` and `gdbserver` |
| strace | 7.4 | `strace` |
| tcpreplay | 4.6.4 | Replay, rewrite, preparation, bridge, and inspection programs |

Linux releases are built for `x86`, `x86_64`, `armhf`, and `aarch64`. Each release
contains one tar archive and checksum per architecture. Download release artifacts
from the [GitHub releases page](https://github.com/godylockz/static-toolbox/releases).

## CI and release checks

The Linux workflows run when their build inputs change, can be started manually,
and run weekly to detect build-environment regressions. The shared workflow:

1. builds in a repository-owned Debian 13 container pinned by image digest, with
   a checksum-pinned GCC 16.2.0 and musl 1.2.6 cross-toolchain;
2. downloads source archives pinned by version and SHA-256, or checks out an exact
   source commit;
3. checks every executable's architecture and rejects ELF interpreters or dynamic
   dependencies;
4. runs bounded version and functional smoke tests, including localhost Nmap/Ncat
   traffic, packet parsing and rewriting, socat I/O, GDB expressions, native strace
   tracing, and OpenSSH key/configuration checks;
5. creates deterministic `tar.gz` artifacts, verifies their checksums, and publishes
   all four architectures as a GitHub release.

The workflow run artifacts expire after 30 days. Releases are the durable download
location.

Linux release publication is limited to the current default-branch commit.
Publication jobs queue per tool and version; an older build cannot overwrite a
newer default-branch build. A default-branch change, including a documentation
change, requires a fresh publication run. Pull requests and manual feature-branch
runs still build and validate their artifacts, but do not publish releases.

ARM runtime checks use QEMU. Native Nmap/Ncat network checks and strace tracing
run on x86 and x86_64; ARM strace is limited to its version check because user-mode
QEMU does not support the required ptrace operations. Smoke tests use controlled
locale and TLS configuration. OpenSSL providers are built into the portable
libraries so the tools can load them without build-machine module paths.

Toolchain image builds run compiler smoke tests and a vulnerability scan before
publication. Image workflows queue without canceling active jobs. Only the current
default-branch commit can publish, from the default branch or a `toolchain-*` tag.

The daily upstream version check fails when a stable release differs from its
source pin. Lookup failures are reported separately for each source, and the
remaining sources are still checked. Run `bash build/check_versions.sh` locally:
exit status 0 means all pins match, 1 means version drift, and 2 means a lookup
failed. HTTP and Git lookups have deadlines and retries. The same workflow runs
the offline regression tests in `tests/` before checking upstream releases.

Version checks use upstream GitHub tags where available. Nmap uses stable release
headings in its official GitHub changelog because its tags can lag releases. GDB
uses the GNU toolchain maintainers' `gnutools/binutils-gdb` mirror. tcpdump and
libpcap archives come from a pinned commit of the maintainers' GitHub website
repository; strace uses its uploaded GitHub release archive. These downloads keep
the existing source checksums.

The remaining upstream access is intentional:

| Projects | Remaining access | Reason |
| --- | --- | --- |
| Nmap, OpenSSH, GDB | Release archives | GitHub has no uploaded distribution archives matching the pinned sources. |
| GMP, MPFR | Version checks and release archives | Available GitHub mirrors lack current, authoritative release tags and archives. |
| socat | Version tags and pinned Git checkout | Upstream identifies repo.or.cz as its repository; no endorsed GitHub mirror is available. |
| Npcap SDK | Windows SDK archive | Windows builds require the official SDK's packaged headers and import libraries. |

GitHub-generated source snapshots are not substituted for distribution archives:
they differ in content or archive bytes and can omit generated build files.

## Static Linux scope

These are musl-linked Linux executables, not OCI container images. Static linkage
removes the target host's libc and shared-library dependency, but it does not remove
kernel, privilege, device, or configuration requirements. Packet capture and raw
network operations still need the appropriate capabilities. `sshd` still needs host
keys, configuration, users, and privilege-separation directories. Nmap uses its
bundled data directory through `run-nmap.sh`.

OpenSSH splits authentication and session handling into separate executables.
Use the included `run-sshd.sh` to resolve those helpers from the extracted archive,
or install them at the paths configured in `sshd_config` with `SshdAuthPath` and
`SshdSessionPath`.

Optional integrations that reduce portability are disabled:

- GDB is built without Python, Guile, TUI, debuginfod, source-highlight, and LZMA.
- socat is built without readline.
- OpenSSH is built without PAM, SELinux, Kerberos, and libedit.
- tcpreplay uses libpcap injection without optional libdnet, AF_XDP, or io_uring
  backends.

The separate Visual Studio Nmap workflow builds a portable Windows x86 ZIP with
`nmap.exe`, `ncat.exe`, `nping.exe`, runtime DLLs, and Nmap data files. It does not
build Zenmap or an installer. It uses the pinned official Nmap and OpenSSL source
archives and a checksum-pinned Npcap SDK. Install the Microsoft Visual C++ x86
Redistributable if needed, and install Npcap separately for raw-packet and capture
operations. The Npcap driver and installer are not bundled.

The Windows workflow checks executable versions, localhost Nmap and Nping TCP
connections, Ncat echo traffic, NSE data loading, and OpenSSL providers before and
after ZIP extraction. Runtime probes have process deadlines. The package includes
Ncat's certificate bundle; its ZIP and SHA-256 file are available as workflow
artifacts. Windows builds are not covered by the Linux static-link guarantees above.

## Local build

The CI container is the reference build environment. For example, an x86_64
tcpdump build can be reproduced from the repository root with:

```sh
docker run --rm \
  -e ARCHITECTURE=x86_64 \
  -e GITHUB_WORKSPACE=/workspace \
  -e TOOLCHAIN_IMAGE=ghcr.io/godylockz/static-toolbox-toolchain:x86_64-20261001@sha256:37289863ab21cd6f7e3715eab9295604e1f6cca22ee02089024e5af2a5e60df2 \
  -e TOOLCHAIN_TRIPLE=x86_64-unknown-linux-musl \
  -v "$PWD:/workspace:ro" \
  -v "$PWD/out/build:/build" \
  -v "$PWD/out/release:/output" \
  -v "$PWD/out/packages:/packaged" \
  -w /workspace \
  ghcr.io/godylockz/static-toolbox-toolchain:x86_64-20261001@sha256:37289863ab21cd6f7e3715eab9295604e1f6cca22ee02089024e5af2a5e60df2 \
  sh -lc 'sh build/01_init.sh && bash build/targets/build_tcpdump.sh x86_64'
```

Run the matching `build/validate.sh` and `build/package.sh` commands after the build,
as shown in `.github/workflows/reusable-build-linux.yml`.

Dependency caches include source pins, toolchain image, compiler identity, build
flags, and recipe content. Changed inputs select isolated build trees and cached
installations are reused only after installation completes. Source downloads and
Git fetches have request deadlines and bounded retries; downloaded archives must
pass their pinned checksum before extraction.

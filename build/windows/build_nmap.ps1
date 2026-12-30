[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$WorkDirectory,
    [Parameter(Mandatory)][string]$PackageDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-StrictMode -Version Latest
. "$PSScriptRoot/common.ps1"
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$pins = Read-SourcePins -Paths "$root/build/versions.env", "$PSScriptRoot/versions.env"
if ($pins.NMAP_VERSION -notmatch '^[0-9]+(\.[0-9]+)+$') { throw 'Invalid Nmap version.' }
if (Test-Path -LiteralPath $WorkDirectory) { throw "Build directory already exists: $WorkDirectory" }
New-Item -ItemType Directory -Path $WorkDirectory, $PackageDirectory -Force | Out-Null

$vswhere = "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe"
$vsPath = & $vswhere -latest -version '[17.0,18.0)' -products '*' `
    -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -ne 0 -or -not $vsPath) { throw 'Visual Studio 2022 C++ tools are missing.' }
Import-Module "$vsPath/Common7/Tools/Microsoft.VisualStudio.DevShell.dll"
Enter-VsDevShell -VsInstallPath $vsPath -SkipAutomaticLocation -DevCmdArguments '-arch=x86 -host_arch=x64'

$nmapArchive = Join-Path $WorkDirectory 'nmap.tar.bz2'
$opensslArchive = Join-Path $WorkDirectory 'openssl.tar.gz'
$npcapArchive = Join-Path $WorkDirectory 'npcap-sdk.zip'
Get-VerifiedArchive -Uri $pins.NMAP_SOURCE_URL -Sha256 $pins.NMAP_SOURCE_SHA256 -Destination $nmapArchive
Get-VerifiedArchive -Uri $pins.OPENSSL_SOURCE_URL -Sha256 $pins.OPENSSL_SOURCE_SHA256 -Destination $opensslArchive
Get-VerifiedArchive -Uri $pins.NPCAP_SDK_SOURCE_URL -Sha256 $pins.NPCAP_SDK_SOURCE_SHA256 -Destination $npcapArchive
Invoke-CheckedNative tar.exe @('-xjf', $nmapArchive, '-C', $WorkDirectory)
Invoke-CheckedNative tar.exe @('-xzf', $opensslArchive, '-C', $WorkDirectory)
$nmap = Join-Path $WorkDirectory 'nmap'
Rename-Item -LiteralPath "$WorkDirectory/nmap-$($pins.NMAP_VERSION)" -NewName 'nmap'
$aux = Join-Path $WorkDirectory 'nmap-mswin32-aux'
New-Item -ItemType Directory -Path $aux | Out-Null
Expand-Archive -LiteralPath $npcapArchive -DestinationPath "$aux/Npcap"

$openssl = Join-Path $WorkDirectory "openssl-$($pins.OPENSSL_VERSION)"
Push-Location $openssl
try {
    Invoke-CheckedNative perl @('Configure', 'VC-WIN32', 'no-asm', 'no-module', 'no-tests',
        "--prefix=$aux/OpenSSL", "--openssldir=$aux/OpenSSL/ssl", '--libdir=lib')
    Invoke-CheckedNative nmake @('/nologo', 'build_libs')
    Invoke-CheckedNative nmake @('/nologo', 'install_sw')
} finally { Pop-Location }

# The distribution targets VS2019; select the installed VS2022 toolset consistently.
foreach ($project in Get-ChildItem -LiteralPath $nmap -Filter '*.vcxproj' -Recurse) {
    $content = [IO.File]::ReadAllText($project.FullName)
    $content = $content.Replace('<PlatformToolset>v142</PlatformToolset>', '<PlatformToolset>v143</PlatformToolset>')
    [IO.File]::WriteAllText($project.FullName, $content)
}
Invoke-CheckedNative cmake @('-S', "$nmap/libpcre", '-B', "$nmap/mswin32/build-pcre2",
    '-A', 'Win32', '-G', 'Visual Studio 17 2022')
Invoke-CheckedNative cmake @('-S', "$nmap/libdnet-stripped", '-B', "$nmap/mswin32/build-libdnet",
    '-A', 'Win32', '-G', 'Visual Studio 17 2022', "-DPacket_ROOT=$aux/Npcap")
Push-Location "$nmap/mswin32"
try {
    Invoke-CheckedNative msbuild @('nmap.sln', '/nologo', '/m:2', '/t:Build',
        '/p:Configuration=Release', '/p:Platform=Win32', '/p:PlatformToolset=v143')
} finally { Pop-Location }

$name = "nmap-$($pins.NMAP_VERSION)-windows-x86"
$stage = Join-Path $WorkDirectory $name
New-Item -ItemType Directory -Path $stage, "$stage/LICENSES" | Out-Null
foreach ($program in @{
    'nmap' = 'mswin32'; 'ncat' = 'ncat'; 'nping' = 'nping'
}.GetEnumerator()) {
    Copy-Item -LiteralPath "$nmap/$($program.Value)/Release/$($program.Key).exe" -Destination $stage
}
foreach ($dll in Get-ChildItem -LiteralPath "$aux/OpenSSL/bin" -Filter '*.dll') {
    Copy-Item -LiteralPath $dll.FullName -Destination $stage
}
Copy-Item -LiteralPath "$nmap/libssh2/win32/Release_dll/libssh2.dll" -Destination $stage
Copy-Item -LiteralPath "$nmap/libz/contrib/vstudio/vc16/x86/ZlibDllReleaseWithoutAsm/zlibwapi.dll" -Destination $stage
foreach ($data in 'nmap-mac-prefixes', 'nmap-os-db', 'nmap-protocols', 'nmap-rpc',
    'nmap-service-probes', 'nmap-services', 'nse_main.lua', 'scripts', 'nselib') {
    Copy-Item -LiteralPath "$nmap/$data" -Destination $stage -Recurse
}
Copy-Item -LiteralPath "$nmap/docs/nmap.xsl", "$nmap/docs/nmap.dtd" -Destination $stage
foreach ($license in @{
    'LICENSE' = 'Nmap-LICENSE'; 'ncat/LICENSE' = 'Ncat-LICENSE'; 'nping/LICENSE' = 'Nping-LICENSE';
    'libpcre/LICENCE.md' = 'PCRE2-LICENCE.md';
    'libssh2/COPYING' = 'libssh2-COPYING'; 'libz/LICENSE' = 'zlib-LICENSE';
    'liblinear/COPYRIGHT' = 'liblinear-COPYRIGHT'; 'libdnet-stripped/LICENSE' = 'libdnet-LICENSE';
    'liblua/lua.h' = 'Lua-header-and-license.h'
}.GetEnumerator()) {
    Copy-Item -LiteralPath "$nmap/$($license.Key)" -Destination "$stage/LICENSES/$($license.Value)"
}
Copy-Item -LiteralPath "$openssl/LICENSE.txt" -Destination "$stage/LICENSES/OpenSSL-LICENSE.txt"
$providerSource = Join-Path $WorkDirectory 'provider-smoke.c'
$providerProgram = Join-Path $WorkDirectory 'provider-smoke.exe'
@'
#include <openssl/provider.h>
int main(void) {
    OSSL_PROVIDER *normal = OSSL_PROVIDER_load(NULL, "default");
    OSSL_PROVIDER *legacy = OSSL_PROVIDER_load(NULL, "legacy");
    int failed = normal == NULL || legacy == NULL;
    OSSL_PROVIDER_unload(legacy);
    OSSL_PROVIDER_unload(normal);
    return failed;
}
'@ | Set-Content -LiteralPath $providerSource -Encoding ascii
Invoke-CheckedNative cl.exe @('/nologo', '/MD', $providerSource, "/I$aux/OpenSSL/include",
    '/link', "/LIBPATH:$aux/OpenSSL/lib", 'libcrypto.lib', "/OUT:$providerProgram")
# Validate the staged DLLs after removing the build-time installation path.
Rename-Item -LiteralPath "$aux/OpenSSL" -NewName 'OpenSSL-build-only'
Get-Content -LiteralPath "$root/build/versions.env", "$PSScriptRoot/versions.env" |
    Set-Content -LiteralPath "$stage/SOURCE-MANIFEST.env" -Encoding utf8
@"
Nmap $($pins.NMAP_VERSION), Windows x86, built with Visual Studio 2022.
Install the Microsoft Visual C++ Redistributable for x86 if it is not present.
Install Npcap separately for packet capture and raw packet operations.
The Npcap driver and installer are not bundled.
"@ | Set-Content -LiteralPath "$stage/README.txt" -Encoding utf8

function Test-NmapPackage {
    param([string]$Directory)
    $previousPath = $env:PATH
    try {
        $env:PATH = "$Directory;$previousPath"
        Invoke-CheckedNative $providerProgram
    } finally { $env:PATH = $previousPath }
    foreach ($program in 'nmap', 'ncat', 'nping') {
        $output = & "$Directory/$program.exe" --version 2>&1
        if ($LASTEXITCODE -ne 0 -or ($output -join "`n") -notmatch [regex]::Escape($pins.NMAP_VERSION)) {
            throw "Version smoke test failed for $program."
        }
        Write-Output $output
    }
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
        $port = $listener.LocalEndpoint.Port
        $scan = & "$Directory/nmap.exe" --datadir $Directory --unprivileged -sT -Pn -n -p $port --open 127.0.0.1 2>&1
        if ($LASTEXITCODE -ne 0 -or ($scan -join "`n") -notmatch "$port/tcp\s+open") {
            throw 'Localhost TCP scan smoke test failed.'
        }
        Write-Output $scan
    } finally { $listener.Stop() }
    Invoke-CheckedNative "$Directory/nmap.exe" @('--datadir', $Directory, '--script-help', 'http-title')
}
Test-NmapPackage $stage
$archive = Join-Path $PackageDirectory "$name.zip"
Compress-Archive -LiteralPath $stage -DestinationPath $archive
$hash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
"$hash  $name.zip" | Set-Content -LiteralPath "$archive.sha256" -Encoding ascii
$extracted = Join-Path $WorkDirectory 'package-validation'
Expand-Archive -LiteralPath $archive -DestinationPath $extracted
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) {
    throw 'Packaged archive checksum mismatch.'
}
Test-NmapPackage "$extracted/$name"
if ($env:GITHUB_OUTPUT) {
    "ARTIFACT_NAME=$name" >> $env:GITHUB_OUTPUT
    "ARTIFACT_PATH=$PackageDirectory" >> $env:GITHUB_OUTPUT
}

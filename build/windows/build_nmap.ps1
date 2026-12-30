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
Write-Output 'Initializing the Visual Studio 2022 x86 environment.'
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = $env:ComSpec
foreach ($argument in '/d', '/c', 'call', "$PSScriptRoot/vs_environment.cmd", $vsPath) {
    $start.ArgumentList.Add($argument)
}
$start.WorkingDirectory = $WorkDirectory
$start.UseShellExecute = $false
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$start.Environment['VSCMD_SKIP_SENDTELEMETRY'] = '1'
$process = [Diagnostics.Process]::Start($start)
$environmentOutput = $process.StandardOutput.ReadToEndAsync()
$environmentErrors = $process.StandardError.ReadToEndAsync()
try {
    if (-not $process.WaitForExit(120000)) {
        $process.Kill($true)
        throw 'Visual Studio environment setup timed out after 120 seconds.'
    }
    if ($process.ExitCode -ne 0) { throw "Visual Studio environment setup failed ($($process.ExitCode))." }
    $drain = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($environmentOutput, $environmentErrors))
    if (-not $drain.Wait(5000)) { throw 'Visual Studio environment output did not close after process exit.' }
    # Capture the environment privately; inherited values may contain credentials.
    foreach ($line in $environmentOutput.GetAwaiter().GetResult() -split "`r?`n") {
        $separator = $line.IndexOf('=')
        if ($separator -gt 0) {
            [Environment]::SetEnvironmentVariable($line.Substring(0, $separator), $line.Substring($separator + 1))
        }
    }
    $null = $environmentErrors.GetAwaiter().GetResult()
} finally { $process.Dispose() }

$nmapArchive = Join-Path $WorkDirectory 'nmap.tar.bz2'
$opensslArchive = Join-Path $WorkDirectory 'openssl.tar.gz'
$npcapArchive = Join-Path $WorkDirectory 'npcap-sdk.zip'
$curl = Join-Path $env:SystemRoot 'System32/curl.exe'
$cmake = (Get-Command cmake.exe -CommandType Application | Select-Object -First 1).Source
Write-Output "Default curl in the developer PATH: $((Get-Command curl.exe -CommandType Application).Source)"
Write-Output "Using Windows system curl: $curl"
Write-Output "Using CMake for archive extraction: $cmake"
Write-Output 'Downloading and verifying the pinned source archives.'
Get-VerifiedArchive -Uri $pins.NMAP_SOURCE_URL -Sha256 $pins.NMAP_SOURCE_SHA256 -Destination $nmapArchive -CurlCommand $curl
Get-VerifiedArchive -Uri $pins.OPENSSL_SOURCE_URL -Sha256 $pins.OPENSSL_SOURCE_SHA256 -Destination $opensslArchive -CurlCommand $curl
Get-VerifiedArchive -Uri $pins.NPCAP_SDK_SOURCE_URL -Sha256 $pins.NPCAP_SDK_SOURCE_SHA256 -Destination $npcapArchive -CurlCommand $curl
Push-Location $WorkDirectory
try {
    Write-Output 'Extracting the pinned Nmap archive with CMake.'
    Invoke-CheckedProcess $cmake @('-E', 'tar', 'xf', $nmapArchive) -TimeoutSeconds 300 | Write-Output
    Write-Output 'Extracting the pinned OpenSSL archive with CMake.'
    Invoke-CheckedProcess $cmake @('-E', 'tar', 'xf', $opensslArchive) -TimeoutSeconds 300 | Write-Output
} finally { Pop-Location }
$nmap = Join-Path $WorkDirectory 'nmap'
Rename-Item -LiteralPath "$WorkDirectory/nmap-$($pins.NMAP_VERSION)" -NewName 'nmap'
$aux = Join-Path $WorkDirectory 'nmap-mswin32-aux'
New-Item -ItemType Directory -Path $aux | Out-Null
Expand-Archive -LiteralPath $npcapArchive -DestinationPath "$aux/Npcap"

$openssl = Join-Path $WorkDirectory "openssl-$($pins.OPENSSL_VERSION)"
Write-Output 'Building OpenSSL for Windows x86.'
Push-Location $openssl
try {
    Invoke-CheckedNative perl @('Configure', 'VC-WIN32', 'no-asm', 'no-module', 'no-tests',
        "--prefix=$aux/OpenSSL", "--openssldir=$aux/OpenSSL/ssl", '--libdir=lib')
    Invoke-CheckedNative nmake @('/nologo', 'build_libs')
    # install_dev also installs runtime DLLs without building the unused OpenSSL CLI.
    Invoke-CheckedNative nmake @('/nologo', 'install_dev')
} finally { Pop-Location }

# The distribution targets VS2019; select the installed VS2022 toolset consistently.
Write-Output 'Configuring the Nmap dependency projects for Visual Studio 2022.'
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
Write-Output 'Building Nmap, Ncat, and Nping.'
try {
    Invoke-CheckedNative msbuild @('nmap.sln', '/nologo', '/m:2', '/t:Build',
        '/p:Configuration=Release', '/p:Platform=Win32', '/p:PlatformToolset=v143')
} finally { Pop-Location }

$name = "nmap-$($pins.NMAP_VERSION)-windows-x86"
Write-Output 'Staging Windows programs, runtime DLLs, data, and licenses.'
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
Copy-Item -LiteralPath "$nmap/ncat/Release/ca-bundle.crt" -Destination $stage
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
    $certificateBundle = Join-Path $Directory 'ca-bundle.crt'
    if (-not (Test-Path -LiteralPath $certificateBundle -PathType Leaf) -or
        (Get-Item -LiteralPath $certificateBundle).Length -eq 0 -or
        -not (Select-String -LiteralPath $certificateBundle -SimpleMatch '-----BEGIN CERTIFICATE-----' -Quiet)) {
        throw 'The default Ncat certificate bundle is missing or empty.'
    }
    $expectedPrograms = 'ncat.exe', 'nmap.exe', 'nping.exe'
    $programs = @(Get-ChildItem -LiteralPath $Directory -Filter '*.exe' -Recurse | ForEach-Object Name | Sort-Object)
    if (Compare-Object $expectedPrograms $programs) { throw 'Unexpected executables in the Windows package.' }
    $services = @(Get-Service -Name npcap, npf -ErrorAction SilentlyContinue)
    $serviceNames = @($services | ForEach-Object Name)
    Write-Output "Npcap/WinPcap services on the runner: $($serviceNames -join ', ')"
    foreach ($location in 'System32', 'SysWOW64') {
        foreach ($subdirectory in '', 'Npcap') {
            $captureDll = Join-Path $env:SystemRoot "$location/$subdirectory/wpcap.dll"
            Write-Output "Capture DLL present at ${captureDll}: $(Test-Path -LiteralPath $captureDll)"
        }
    }
    $previousPath = $env:PATH
    $previousConfig = $env:OPENSSL_CONF
    $previousModules = $env:OPENSSL_MODULES
    try {
        $env:PATH = "$Directory;$previousPath"
        $env:OPENSSL_CONF = 'NUL'
        $env:OPENSSL_MODULES = Join-Path $WorkDirectory 'provider-modules-unavailable'
        Invoke-CheckedProcess $providerProgram | Write-Output
    } finally {
        $env:PATH = $previousPath
        $env:OPENSSL_CONF = $previousConfig
        $env:OPENSSL_MODULES = $previousModules
    }
    foreach ($program in 'nmap', 'ncat', 'nping') {
        Invoke-CheckedProcess dumpbin.exe @('/nologo', '/dependents', "$Directory/$program.exe") | Write-Output
        $output = Invoke-CheckedProcess "$Directory/$program.exe" @('--version')
        Assert-NmapProgramVersion -Program $program -Expected $pins.NMAP_VERSION -Output $output
        Write-Output $output
    }
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
        $port = $listener.LocalEndpoint.Port
        $scan = Invoke-CheckedProcess "$Directory/nmap.exe" @('--datadir', $Directory, '--unprivileged',
            '-sT', '-Pn', '-n', '-p', "$port", '--open', '127.0.0.1')
        if ($scan -notmatch "$port/tcp\s+open") {
            throw 'Localhost TCP scan smoke test failed.'
        }
        Write-Output $scan
        $probe = Invoke-CheckedProcess "$Directory/nping.exe" @('--unprivileged', '--tcp-connect',
            '--count', '1', '-p', "$port", '127.0.0.1')
        if ($probe -notmatch 'Successful connections:\s+1\b') { throw 'Nping TCP-connect smoke test failed.' }
        Write-Output $probe
    } finally { $listener.Stop() }
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try {
        $port = $listener.LocalEndpoint.Port
        $accept = $listener.AcceptTcpClientAsync()
        $message = "ncat-loopback-echo`n"
        $echo = Invoke-CheckedProcess "$Directory/ncat.exe" @('--wait', '5s', '--idle-timeout', '5s',
            '127.0.0.1', "$port") -InputText $message -OnStarted {
            if (-not $accept.Wait(5000)) { throw 'Ncat did not connect to the echo server.' }
            $client = $accept.GetAwaiter().GetResult()
            try {
                $stream = $client.GetStream()
                $buffer = [byte[]]::new([Text.Encoding]::UTF8.GetByteCount($message))
                $received = 0
                $deadline = [Diagnostics.Stopwatch]::StartNew()
                while ($received -lt $buffer.Length) {
                    $read = $stream.ReadAsync($buffer, $received, $buffer.Length - $received)
                    $remaining = [Math]::Max(1, 5000 - $deadline.ElapsedMilliseconds)
                    if (-not $read.Wait([int]$remaining)) { throw 'Ncat echo input timed out.' }
                    $count = $read.GetAwaiter().GetResult()
                    if ($count -eq 0) { throw 'Ncat closed before sending the echo input.' }
                    $received += $count
                }
                if ([Text.Encoding]::UTF8.GetString($buffer) -ne $message) { throw 'Ncat sent unexpected echo input.' }
                $stream.Write($buffer, 0, $buffer.Length)
            } finally { $client.Dispose() }
        }
        if ($echo -ne $message) { throw 'Ncat localhost echo smoke test failed.' }
        Write-Output 'Ncat localhost echo smoke test passed.'
    } finally { $listener.Stop() }
    Invoke-CheckedProcess "$Directory/nmap.exe" @('--datadir', $Directory, '--script-help', 'http-title') | Write-Output
}
Test-NmapPackage $stage
Write-Output 'Packaging the validated Windows programs.'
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
Write-Output 'Windows build, runtime smoke tests, and extracted-package validation passed.'
if ($env:GITHUB_OUTPUT) {
    "ARTIFACT_NAME=$name" >> $env:GITHUB_OUTPUT
    "ARTIFACT_PATH=$PackageDirectory" >> $env:GITHUB_OUTPUT
}

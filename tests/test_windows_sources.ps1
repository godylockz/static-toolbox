$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-StrictMode -Version Latest
. "$PSScriptRoot/../build/windows/common.ps1"
$testDirectory = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testDirectory | Out-Null
try {
    $pinsPath = Join-Path $testDirectory 'pins.env'
    'VERSION=1.2.3', 'SOURCE_URL=https://example.test/source.zip' | Set-Content $pinsPath
    $pins = Read-SourcePins -Paths $pinsPath
    if ($pins.VERSION -ne '1.2.3') { throw 'Source pin parsing failed.' }
    'VERSION=1', 'VERSION=2' | Set-Content $pinsPath
    $rejected = $false
    try { Read-SourcePins -Paths $pinsPath | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'Duplicate pins were accepted.' }
    'VERSION=1; Write-Output injected' | Set-Content $pinsPath
    $rejected = $false
    try { Read-SourcePins -Paths $pinsPath | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'Shell-like pin data was accepted.' }

    $script:attempts = 0
    $script:goodAfter = 2
    $script:transportFailure = $false
    function curl.exe {
        $script:attempts++
        $index = [Array]::IndexOf($args, '--output')
        $path = $args[$index + 1]
        if ($script:transportFailure) {
            [IO.File]::WriteAllText($path, 'partial')
            $global:LASTEXITCODE = 56
        } elseif ($script:attempts -lt $script:goodAfter) {
            [IO.File]::WriteAllText($path, 'corrupt')
            $global:LASTEXITCODE = 0
        } else {
            [IO.File]::WriteAllText($path, 'verified source')
            $global:LASTEXITCODE = 0
        }
    }
    function Start-Sleep { param([int]$Seconds) }
    $expectedPath = Join-Path $testDirectory 'expected'
    [IO.File]::WriteAllText($expectedPath, 'verified source')
    $sha = (Get-FileHash $expectedPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $destination = Join-Path $testDirectory 'source.zip'
    Get-VerifiedArchive -Uri https://example.test/source.zip -Sha256 $sha -Destination $destination
    if ($script:attempts -ne 2 -or [IO.File]::ReadAllText($destination) -ne 'verified source') {
        throw 'Checksum retry failed.'
    }
    Get-VerifiedArchive -Uri https://example.test/source.zip -Sha256 $sha -Destination $destination
    if ($script:attempts -ne 2) { throw 'Verified source cache was not reused.' }
    Remove-Item -LiteralPath $destination
    $script:attempts = 0
    $script:transportFailure = $true
    $rejected = $false
    try { Get-VerifiedArchive -Uri https://example.test/source.zip -Sha256 $sha -Destination $destination } catch { $rejected = $true }
    if (-not $rejected -or $script:attempts -ne 3 -or (Test-Path $destination)) {
        throw 'Transport retry or failure handling failed.'
    }
    if (Get-ChildItem -LiteralPath $testDirectory -Filter '*.partial') { throw 'Partial download was retained.' }
    $rejected = $false
    try { Get-VerifiedArchive -Uri http://example.test/source.zip -Sha256 $sha -Destination $destination } catch { $rejected = $true }
    if (-not $rejected) { throw 'Insecure source URL was accepted.' }
    function failing-native { $global:LASTEXITCODE = 7 }
    $rejected = $false
    try { Invoke-CheckedNative failing-native } catch { $rejected = $true }
    if (-not $rejected) { throw 'Native command failure was ignored.' }

    $fixture = Join-Path $testDirectory 'process.ps1'
    @'
param([string]$Text, [int]$ExitCode = 0, [switch]$Wait, [switch]$ReadInput, [switch]$ReadEnvironment,
    [switch]$ReadWorkingDirectory)
if ($Wait) { [Console]::Out.Write('started'); Start-Sleep -Seconds 30 }
if ($ReadInput) { $Text = [Console]::In.ReadToEnd() }
if ($ReadEnvironment) { $Text = "$env:OPENSSL_CONF|$env:OPENSSL_MODULES" }
if ($ReadWorkingDirectory) { $Text = [Environment]::CurrentDirectory }
[Console]::Out.Write($Text)
[Console]::Error.Write('stderr')
exit $ExitCode
'@ | Set-Content -LiteralPath $fixture
    $pwsh = (Get-Process -Id $PID).Path
    $argument = 'spaces "quotes" & dollar$ ; literal'
    $nativeOutput = Invoke-CheckedNative $pwsh @('-NonInteractive', '-NoProfile', '-File', $fixture, '-Text', $argument) 2>&1
    if (($nativeOutput -join "`n").IndexOf($argument, [StringComparison]::Ordinal) -lt 0) {
        throw 'Native command array arguments were not preserved.'
    }
    $output = Invoke-CheckedProcess $pwsh @('-NoLogo', '-NoProfile', '-File', $fixture, '-Text', $argument)
    if ($output -ne "${argument}stderr") { throw 'Process output or argument preservation failed.' }
    $output = Invoke-CheckedProcess $pwsh @('-NoLogo', '-NoProfile', '-File', $fixture, '-ReadInput') -InputText $argument
    if ($output -ne "${argument}stderr") { throw 'Process input forwarding failed.' }
    $workingDirectory = Join-Path $testDirectory 'working directory with spaces'
    New-Item -ItemType Directory -Path $workingDirectory | Out-Null
    Push-Location $workingDirectory
    try {
        $output = Invoke-CheckedProcess $pwsh @('-NoLogo', '-NoProfile', '-File', $fixture, '-ReadWorkingDirectory')
        if ($output -ne "${workingDirectory}stderr") { throw 'Process working directory was not preserved.' }
    } finally { Pop-Location }
    $previousConfig = $env:OPENSSL_CONF
    $previousModules = $env:OPENSSL_MODULES
    try {
        $env:OPENSSL_CONF = Join-Path $testDirectory 'controlled config'
        $env:OPENSSL_MODULES = Join-Path $testDirectory 'missing modules'
        $output = Invoke-CheckedProcess $pwsh @('-NoLogo', '-NoProfile', '-File', $fixture, '-ReadEnvironment')
        if ($output -ne "$env:OPENSSL_CONF|${env:OPENSSL_MODULES}stderr") { throw 'Process environment forwarding failed.' }
    } finally {
        $env:OPENSSL_CONF = $previousConfig
        $env:OPENSSL_MODULES = $previousModules
    }
    $rejected = $false
    $failureLog = Join-Path $testDirectory 'failure.log'
    try {
        Invoke-CheckedProcess $pwsh @('-NoLogo', '-NoProfile', '-File', $fixture, '-Text', 'controlled failure',
            '-ExitCode', '7') 6> $failureLog | Out-Null
    } catch { $rejected = $_.Exception.Message -match 'exit code 7' }
    if (-not $rejected -or [IO.File]::ReadAllText($failureLog) -notmatch 'controlled failurestderr') {
        throw 'Process exit failure or diagnostic capture failed.'
    }
    $rejected = $false
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    $timeoutLog = Join-Path $testDirectory 'timeout.log'
    try {
        Invoke-CheckedProcess $pwsh @('-NoLogo', '-NoProfile', '-File', $fixture, '-Wait') -TimeoutSeconds 1 6> $timeoutLog | Out-Null
    } catch { $rejected = $_.Exception.Message -match 'timed out after 1 seconds' }
    if (-not $rejected -or $elapsed.Elapsed.TotalSeconds -gt 10 -or [IO.File]::ReadAllText($timeoutLog) -notmatch 'started') {
        throw 'Process timeout or partial diagnostic capture failed.'
    }
    foreach ($program in 'nmap', 'ncat', 'nping') {
        $labels = @{ nmap = 'Nmap version'; ncat = 'Ncat: Version'; nping = 'Nping version' }
        Assert-NmapProgramVersion -Program $program -Expected '7.993' -Output "$($labels[$program]) 7.993 ( https://example.test )"
        foreach ($wrong in '7.9930', '17.993', '7.993-beta') {
            $rejected = $false
            try {
                Assert-NmapProgramVersion -Program $program -Expected '7.993' -Output "$($labels[$program]) $wrong ( https://example.test )"
            } catch { $rejected = $true }
            if (-not $rejected) { throw "Incorrect version $wrong was accepted for $program." }
        }
        $otherLabel = if ($program -eq 'nmap') { 'Ncat: Version' } else { 'Nmap version' }
        foreach ($wrong in "$otherLabel 7.993", 'Different program version 7.993', 'Compiled with: dependency-7.993') {
            $rejected = $false
            try { Assert-NmapProgramVersion -Program $program -Expected '7.993' -Output $wrong } catch { $rejected = $true }
            if (-not $rejected) { throw "An incorrect version banner was accepted for $program." }
        }
    }
    $global:LASTEXITCODE = 0
    Write-Output 'Windows source validation tests passed'
} finally {
    Remove-Item -LiteralPath $testDirectory -Recurse -Force
}

Set-StrictMode -Version Latest

function Read-SourcePins {
    param([Parameter(Mandatory)][string[]]$Paths)

    $pins = @{}
    foreach ($path in $Paths) {
        foreach ($line in Get-Content -LiteralPath $path) {
            if ($line -match '^\s*(#|$)') { continue }
            if ($line -notmatch '^([A-Z][A-Z0-9_]*)=(\S+)$') {
                throw "Invalid source pin in ${path}: $line"
            }
            $name = $Matches[1]
            if ($pins.ContainsKey($name)) { throw "Duplicate source pin: $name" }
            $pins[$name] = $Matches[2]
        }
    }
    return $pins
}

function Invoke-CheckedNative {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$Arguments = @()
    )

    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command failed with exit code $LASTEXITCODE." }
}

function Invoke-CheckedProcess {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string[]]$Arguments = @(),
        [ValidateRange(1, 300)][int]$TimeoutSeconds = 30,
        [string]$InputText,
        [scriptblock]$OnStarted
    )

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Command
    $start.WorkingDirectory = (Get-Location).ProviderPath
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.RedirectStandardInput = $PSBoundParameters.ContainsKey('InputText')
    $process = [Diagnostics.Process]::Start($start)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ($start.RedirectStandardInput) {
            $process.StandardInput.Write($InputText)
            $process.StandardInput.Close()
        }
        if ($OnStarted) { & $OnStarted }
        $remaining = [Math]::Max(1, $TimeoutSeconds * 1000 - $elapsed.ElapsedMilliseconds)
        $timedOut = -not $process.WaitForExit([int]$remaining)
        if ($timedOut) {
            $process.Kill($true)
            if (-not $process.WaitForExit(5000)) { throw "$(Split-Path -Leaf $Command) did not exit after termination." }
        }
        $drain = [Threading.Tasks.Task]::WhenAll([Threading.Tasks.Task[]]@($stdout, $stderr))
        if (-not $drain.Wait(5000)) { throw "$(Split-Path -Leaf $Command) output did not close after process exit." }
        $output = $stdout.GetAwaiter().GetResult() + $stderr.GetAwaiter().GetResult()
        if ($timedOut -or $process.ExitCode -ne 0) {
            if ($output) { Write-Host $output }
            if ($timedOut) { throw "$(Split-Path -Leaf $Command) timed out after $TimeoutSeconds seconds." }
            throw "$(Split-Path -Leaf $Command) failed with exit code $($process.ExitCode)."
        }
        return $output
    } finally {
        if (-not $process.HasExited) { $process.Kill($true) }
        $process.Dispose()
    }
}

function Assert-NmapProgramVersion {
    param(
        [Parameter(Mandatory)][ValidateSet('nmap', 'ncat', 'nping')][string]$Program,
        [Parameter(Mandatory)][string]$Expected,
        [Parameter(Mandatory)][string]$Output
    )

    $labels = @{ nmap = 'Nmap version'; ncat = 'Ncat: Version'; nping = 'Nping version' }
    $banner = [regex]::Match($Output, '(?im)^\s*' + [regex]::Escape($labels[$Program]) + '\s+(\S+)(?:\s|$)')
    if (-not $banner.Success -or $banner.Groups[1].Value -cne $Expected) {
        throw "Version smoke test failed for $Program (expected $Expected)."
    }
}

function Get-VerifiedArchive {
    param(
        [Parameter(Mandatory)][uri]$Uri,
        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$Sha256,
        [Parameter(Mandatory)][string]$Destination,
        [string]$CurlCommand = 'curl.exe'
    )

    if ($Uri.Scheme -ne 'https') { throw "Source URL must use HTTPS: $Uri" }
    if ((Test-Path -LiteralPath $Destination -PathType Leaf) -and
        (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -eq $Sha256) {
        return
    }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
    Write-Host "Downloading $(Split-Path -Leaf $Destination)."
    $partial = "${Destination}.${PID}.partial"
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            & $CurlCommand --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location `
                --silent --show-error --connect-timeout 15 --max-time 300 `
                --output $partial $Uri.AbsoluteUri
            if ($LASTEXITCODE -eq 0 -and
                (Test-Path -LiteralPath $partial -PathType Leaf) -and
                (Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash -eq $Sha256) {
                Move-Item -LiteralPath $partial -Destination $Destination -Force
                Write-Host "Verified $(Split-Path -Leaf $Destination)."
                return
            }
            Write-Warning "Source download or checksum validation failed for $Uri (attempt $attempt/3)."
        } finally {
            if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
    }
    throw "Unable to download verified source: $Uri"
}

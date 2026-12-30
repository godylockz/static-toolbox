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

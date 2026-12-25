param(
    [string]$Only = ""
)

$ErrorActionPreference = "Stop"
$testRoot = Split-Path -Parent $PSScriptRoot
$repoRoot = Split-Path -Parent $testRoot
Set-Location -LiteralPath $repoRoot

$results = New-Object System.Collections.ArrayList

function Invoke-Suite([string]$Name, [scriptblock]$Body) {
    Write-Host ""
    Write-Host ("=== " + $Name + " ===") -ForegroundColor Cyan
    $code = 1
    try {
        & $Body
        $code = $LASTEXITCODE
    } catch {
        Write-Host ("suite error: " + $_.Exception.Message) -ForegroundColor Red
        $code = 1
    }
    if ($null -eq $code) { $code = 0 }
    [void]$results.Add([pscustomobject]@{ Name = $Name; Code = [int]$code })
}

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if ($nodeCmd) {
    $jsFiles = @(Get-ChildItem -LiteralPath (Join-Path $testRoot "js") -File -Filter "*.test.mjs" | Sort-Object Name | ForEach-Object { $_.FullName })
    if ($jsFiles.Count -gt 0 -and (-not $Only -or "node" -like ("*" + $Only + "*"))) {
        Invoke-Suite "node tests" {
            & node --test @jsFiles
        }
    }
} else {
    Write-Host "node not found; skipping JS tests" -ForegroundColor Yellow
}

$psHost = "powershell.exe"
if (-not (Get-Command powershell.exe -ErrorAction SilentlyContinue)) {
    $psHost = (Get-Process -Id $PID).Path
}
$suites = @(
    "Test-Core.ps1",
    "Test-Arman.ps1",
    "Test-Watch.ps1",
    "Test-VpnOn.ps1",
    "Test-Capture.ps1"
)
foreach ($suite in $suites) {
    if ($Only -and ($suite -notlike ("*" + $Only + "*"))) { continue }
    $path = Join-Path $PSScriptRoot $suite
    if (-not (Test-Path -LiteralPath $path)) { continue }
    Invoke-Suite $suite {
        & $psHost -NoProfile -ExecutionPolicy Bypass -File $path
    }
}

$failed = @($results | Where-Object { $_.Code -ne 0 })
Write-Host ""
Write-Host ("=== summary: " + ($results.Count - $failed.Count) + "/" + $results.Count + " suites passed ===") -ForegroundColor Cyan
foreach ($result in $results) {
    $label = if ($result.Code -eq 0) { "PASS" } else { "FAIL" }
    Write-Host ("  [" + $label + "] " + $result.Name + " (exit " + $result.Code + ")")
}
if ($failed.Count -gt 0) { exit 1 }
exit 0

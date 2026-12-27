#requires -version 5.1

[CmdletBinding()]
param(
    [switch]$NoPath
)

$ErrorActionPreference = "Stop"

$root = $PSScriptRoot
$bin = Join-Path $root "bin"
$entry = Join-Path $bin "opencode-unlimited.cmd"
$ps1 = Join-Path $bin "opencode-unlimited.ps1"

function Ok($t) { Write-Host "  [+] $t" -ForegroundColor Green }
function Bad($t) { Write-Host "  [x] $t" -ForegroundColor Red; exit 1 }
function Info($t) { Write-Host "      $t" -ForegroundColor DarkGray }

Write-Host "==> opencode-unlimited install"

$required = @(
    $entry,
    $ps1,
    (Join-Path $root "lib\log-watch.js")
)
foreach ($file in $required) {
    if (-not (Test-Path $file)) { Bad "missing build artifact: $file" }
}
Ok "build artifacts present"

$node = Get-Command node -ErrorAction SilentlyContinue
if ($node) { Ok "node $((& $node.Source --version).Trim())" } else { Info "node not found: the log watcher needs Node 22 or newer" }

if (-not $NoPath) {
    $userPath = [Environment]::GetEnvironmentVariable("PATH", "User")
    if ($null -eq $userPath) { $userPath = "" }
    if ($userPath -notlike "*$bin*") {
        $newPath = if ($userPath.Trim()) { $userPath.TrimEnd(";") + ";" + $bin } else { $bin }
        [Environment]::SetEnvironmentVariable("PATH", $newPath, "User")
        Ok "added to user PATH: $bin"
        Info "open a new terminal to pick it up"
    } else {
        Info "already on user PATH: $bin"
    }
    $currentPath = $env:PATH
    if ($null -eq $currentPath) { $currentPath = "" }
    $env:PATH = $currentPath.TrimEnd(";") + ";" + $bin
}

$shell = Get-Command powershell -ErrorAction SilentlyContinue
if (-not $shell) { $shell = Get-Command pwsh -ErrorAction SilentlyContinue }
if ($shell) {
    & $shell.Source -NoLogo -NoProfile -ExecutionPolicy Bypass -File $ps1 install
}

Write-Host ""
Write-Host "  next:" -ForegroundColor Cyan
Info "opencode-unlimited vpn on       turn Arman TUN on, refresh OpenCode, start watcher"
Info "opencode-unlimited vpn status   Arman state, exit ip, ping order, next pick"
Info "opencode-unlimited vpn next     switch to the next Arman exit and restart OpenCode"
Info "opencode-unlimited vpn list     Arman locations fastest first"
Info "opencode-unlimited help         all commands"
Write-Host ""
Ok "installed"

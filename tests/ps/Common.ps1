$ErrorActionPreference = "Stop"

$script:TestsDir = Split-Path -Parent $PSScriptRoot
$script:RepoRoot = Split-Path -Parent $script:TestsDir
$script:MainScript = Join-Path $script:RepoRoot "bin\opencode-unlimited.ps1"
$script:CaptureScript = Join-Path $script:RepoRoot "bin\limit-capture.ps1"
$script:PluginSource = Join-Path $script:RepoRoot "plugins\unlimited-shield.js"
$script:TestCount = 0
$script:TestFailed = 0
$script:TestFailures = @()

function Write-TestSuite([string]$Name) {
    Write-Host ""
    Write-Host ("== " + $Name + " ==") -ForegroundColor Cyan
}

function Run-Test([string]$Name, [scriptblock]$Body) {
    $script:TestCount += 1
    $ErrorActionPreference = "Stop"
    try {
        & $Body
        Write-Host ("  [PASS] " + $Name) -ForegroundColor Green
    } catch {
        $script:TestFailed += 1
        $message = [string]$_.Exception.Message
        $script:TestFailures += ($Name + " :: " + $message)
        Write-Host ("  [FAIL] " + $Name + " :: " + $message) -ForegroundColor Red
        if ($_.ScriptStackTrace) {
            Write-Host ("         " + (($_.ScriptStackTrace -split "`r?`n") -join " | ")) -ForegroundColor DarkGray
        }
    }
}

function Assert-True($Condition, [string]$Message = "expected true") {
    if (-not $Condition) { throw $Message }
}

function Assert-False($Condition, [string]$Message = "expected false") {
    if ($Condition) { throw $Message }
}

function Assert-Equal($Actual, $Expected, [string]$Message = "") {
    if ($Actual -ne $Expected) {
        throw ("expected [{0}] got [{1}] {2}" -f $Expected, $Actual, $Message)
    }
}

function Assert-NotEqual($Actual, $Unexpected, [string]$Message = "") {
    if ($Actual -eq $Unexpected) {
        throw ("value should not equal [{0}] {1}" -f $Unexpected, $Message)
    }
}

function Assert-Null($Value, [string]$Message = "expected null") {
    if ($null -ne $Value) { throw ($Message + " (got: " + [string]$Value + ")") }
}

function Assert-NotNull($Value, [string]$Message = "expected non-null") {
    if ($null -eq $Value) { throw $Message }
}

function Assert-Contains([string]$Text, [string]$Needle, [string]$Message = "") {
    if ($null -eq $Text -or $Text.IndexOf($Needle, [System.StringComparison]::Ordinal) -lt 0) {
        throw ("expected text to contain [{0}] {1} (text: {2})" -f $Needle, $Message, $Text)
    }
}

function Assert-NotContains([string]$Text, [string]$Needle, [string]$Message = "") {
    if ($null -ne $Text -and $Text.IndexOf($Needle, [System.StringComparison]::Ordinal) -ge 0) {
        throw ("expected text NOT to contain [{0}] {1}" -f $Needle, $Message)
    }
}

function Assert-Match([string]$Text, [string]$Pattern, [string]$Message = "") {
    if ($null -eq $Text -or $Text -notmatch $Pattern) {
        throw ("expected text to match [{0}] {1} (text: {2})" -f $Pattern, $Message, $Text)
    }
}

function Assert-FileExists([string]$Path, [string]$Message = "") {
    if (-not (Test-Path -LiteralPath $Path)) { throw ("expected file to exist: " + $Path + " " + $Message) }
}

function Assert-PathMissing([string]$Path, [string]$Message = "") {
    if (Test-Path -LiteralPath $Path) { throw ("expected path to be absent: " + $Path + " " + $Message) }
}

function Assert-ArrayEqual($Actual, $Expected, [string]$Message = "") {
    $a = @($Actual | ForEach-Object { [string]$_ }) -join "|"
    $e = @($Expected | ForEach-Object { [string]$_ }) -join "|"
    if ($a -ne $e) { throw ("expected array [{0}] got [{1}] {2}" -f $e, $a, $Message) }
}

if (-not ("OcuLongPath" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class OcuLongPath {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint GetLongPathName(string shortPath, StringBuilder longPath, uint capacity);
    public static string Resolve(string path) {
        if (string.IsNullOrEmpty(path)) { return path; }
        StringBuilder buffer = new StringBuilder(1024);
        uint needed = GetLongPathName(path, buffer, (uint)buffer.Capacity);
        if (needed == 0) { return path; }
        if (needed > buffer.Capacity) {
            buffer = new StringBuilder((int)needed);
            needed = GetLongPathName(path, buffer, (uint)buffer.Capacity);
            if (needed == 0) { return path; }
        }
        return buffer.ToString();
    }
}
"@
}

function Get-LongPath([string]$Path) {
    if (-not $Path) { return $Path }
    try { return [OcuLongPath]::Resolve($Path) } catch { return $Path }
}

function New-TempDir([string]$Prefix = "test") {
    $path = Join-Path $env:TEMP ("ocu-" + $Prefix + "-" + [guid]::NewGuid().ToString("N").Substring(0, 10))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    # Expanded TEMP can be an 8.3 short path on CI runners; production resolves the
    # real profile path, so normalize once here to keep assertions comparable.
    return (Get-LongPath $path)
}

function Remove-TempDirSafe([string]$Path) {
    if (-not $Path) { return }
    for ($i = 0; $i -lt 5; $i++) {
        if (-not (Test-Path -LiteralPath $Path)) { return }
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            return
        } catch {
            Start-Sleep -Milliseconds 120
        }
    }
    Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
}

function Write-JsonFile([string]$Path, $Value) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, (($Value | ConvertTo-Json -Depth 12) + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path)
    if (-not $raw.Trim()) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Wait-Until([scriptblock]$Condition, [int]$TimeoutSec = 15, [int]$IntervalMs = 150) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $ok = $false
        try { $ok = [bool](& $Condition) } catch { $ok = $false }
        if ($ok) { return $true }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds $IntervalMs
    } while ($true)
    return $false
}

function Get-TimelineEvents([string]$Path) {
    $items = @()
    if (-not (Test-Path -LiteralPath $Path)) { return $items }
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $trim = $line.Trim()
        if (-not $trim) { continue }
        try { $items += ($trim | ConvertFrom-Json) } catch { }
    }
    return $items
}

function Get-TimelineKinds([string]$Path) {
    return @(Get-TimelineEvents $Path | ForEach-Object { [string]$_.kind })
}

function Find-TimelineEvents([string]$Path, [string]$Kind) {
    return @(Get-TimelineEvents $Path | Where-Object { [string]$_.kind -eq $Kind })
}

function Capture-Output([scriptblock]$Body) {
    # -Width keeps Out-String from wrapping long paths in narrow non-interactive hosts (CI runners).
    return (& $Body 6>&1 | Out-String -Width 4096)
}

function Complete-TestRun {
    Write-Host ""
    if ($script:TestFailed -gt 0) {
        Write-Host ("FAILED: " + $script:TestFailed + " of " + $script:TestCount + " tests") -ForegroundColor Red
        foreach ($failure in $script:TestFailures) { Write-Host ("  - " + $failure) -ForegroundColor Red }
        exit 1
    }
    Write-Host ("OK: " + $script:TestCount + " tests passed") -ForegroundColor Green
    exit 0
}

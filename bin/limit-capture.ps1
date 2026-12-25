#requires -version 5.1
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action = "arm",

    [string]$Interface = "",
    [string]$Filter = "",
    [int]$PostSec = 90,
    [int]$PreFileKb = 1024,
    [int]$RingFiles = 20,
    [int]$RingSeconds = 30,
    [int]$SnapLen = 512,

    [string]$ConfigDir = "",
    [string]$DumpcapPath = "",
    [switch]$Help
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

if ($Help) { $Action = "help" }
if (-not $Action) { $Action = "arm" }
$Action = $Action.ToLowerInvariant()

if ($PostSec -lt 5) { $PostSec = 5 }
if ($PostSec -gt 600) { $PostSec = 600 }
if ($PreFileKb -lt 128) { $PreFileKb = 128 }
if ($PreFileKb -gt 16384) { $PreFileKb = 16384 }
if ($RingFiles -lt 4) { $RingFiles = 4 }
if ($RingFiles -gt 100) { $RingFiles = 100 }
if ($RingSeconds -lt 10) { $RingSeconds = 10 }
if ($RingSeconds -gt 300) { $RingSeconds = 300 }
if ($SnapLen -lt 128) { $SnapLen = 128 }
if ($SnapLen -gt 2048) { $SnapLen = 2048 }

if (-not $ConfigDir) {
    if ($env:OPENCODE_UNLIMITED_CONFIG_DIR) {
        $ConfigDir = [System.IO.Path]::GetFullPath([string]$env:OPENCODE_UNLIMITED_CONFIG_DIR)
    } else {
        $userHome = [Environment]::GetFolderPath("UserProfile")
        if (-not $userHome) { $userHome = $env:USERPROFILE }
        $ConfigDir = Join-Path $userHome ".config\opencode"
    }
}

$CaptureDir = Join-Path $ConfigDir "limit-captures"
$RingDir = Join-Path $CaptureDir "ring"
$PidFile = Join-Path $ConfigDir "unlimited-capture.pid"
$StateFile = Join-Path $ConfigDir "unlimited-capture.json"
$LogFile = Join-Path $ConfigDir "unlimited-capture.log"
$ErrFile = Join-Path $ConfigDir "unlimited-capture.err"
$TimelineFile = Join-Path $ConfigDir "unlimited-timeline.jsonl"
$TimelinePrevFile = $TimelineFile + ".prev"
$TimelineMaxBytes = 4 * 1024 * 1024
$WatcherPidFile = Join-Path $ConfigDir "unlimited-watch.pid"
$TimelineMutexName = "Local\OpenCodeUnlimitedTimeline"

function Write-Step([string]$Text) { Write-Host $Text }
function Write-Ok([string]$Text) { Write-Host ("  [+] " + $Text) -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host ("  [!] " + $Text) -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host ("  [x] " + $Text) -ForegroundColor Red }
function Write-Info([string]$Text) { Write-Host ("      " + $Text) -ForegroundColor DarkGray }

function Write-TextFile([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-TextFile([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return "" }
    try { return [System.IO.File]::ReadAllText($Path) } catch { return "" }
}

function ConvertTo-TimelineData($Data) {
    if ($null -eq $Data) { return $null }
    if ($Data -is [string]) { return $Data }
    if ($Data -is [System.Collections.IDictionary]) {
        $copy = [ordered]@{}
        foreach ($key in $Data.Keys) { $copy[[string]$key] = $Data[$key] }
        return $copy
    }
    return $Data
}

function Write-Timeline([string]$Kind, $Data = $null) {
    if ($env:OPENCODE_UNLIMITED_TIMELINE -eq "0") { return }
    try {
        $entry = [ordered]@{
            at   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
            kind = $Kind
            pid  = $PID
        }
        $payload = ConvertTo-TimelineData $Data
        if ($null -ne $payload) { $entry.data = $payload }
        $line = ($entry | ConvertTo-Json -Depth 8 -Compress) + "`n"
        $dir = Split-Path -Parent $TimelineFile
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $mutex = $null
        $locked = $false
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            try {
                $mutex = New-Object System.Threading.Mutex($false, $TimelineMutexName)
                try { $locked = $mutex.WaitOne(500) }
                catch [System.Threading.AbandonedMutexException] { $locked = $true }
                catch { $locked = $false }
            } catch { $locked = $false }
        }
        try {
            if ((Test-Path -LiteralPath $TimelineFile) -and ((Get-Item -LiteralPath $TimelineFile).Length -ge $TimelineMaxBytes)) {
                Move-Item -LiteralPath $TimelineFile -Destination $TimelinePrevFile -Force -ErrorAction SilentlyContinue
            }
            for ($try = 0; $try -lt 3; $try++) {
                try {
                    [System.IO.File]::AppendAllText($TimelineFile, $line, $utf8)
                    break
                } catch {
                    if ($try -ge 2) { throw }
                    Start-Sleep -Milliseconds 40
                }
            }
        } finally {
            if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch { } }
            if ($mutex) { try { $mutex.Dispose() } catch { } }
        }
    } catch { }
}

function ConvertTo-ArgString([string[]]$Arguments) {
    $parts = @()
    foreach ($arg in $Arguments) {
        $s = [string]$arg
        if ($s -eq "") { $parts += '""'; continue }
        if ($s -notmatch '[\s"]') { $parts += $s; continue }
        $escaped = [regex]::Replace($s, '(\\*)"', '$1$1\"')
        $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
        $parts += ('"' + $escaped + '"')
    }
    return ($parts -join " ")
}

function Stop-ProcessTree([int]$TargetPid) {
    if ($TargetPid -le 0) { return }
    try {
        $proc = Get-Process -Id $TargetPid -ErrorAction SilentlyContinue
        if (-not $proc) { return }
        $kill = Join-Path $env:SystemRoot "System32\taskkill.exe"
        if (Test-Path -LiteralPath $kill) {
            $old = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try { & $kill /PID $TargetPid /T /F 2>$null | Out-Null } catch { }
            finally { $ErrorActionPreference = $old }
        }
        if (Get-Process -Id $TargetPid -ErrorAction SilentlyContinue) {
            Stop-Process -Id $TargetPid -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Start-DetachedProcess([string]$FilePath, [string]$ArgumentString) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $ArgumentString
    $psi.UseShellExecute = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    return [System.Diagnostics.Process]::Start($psi)
}

function Get-DumpcapPath([string]$Override) {
    $candidates = New-Object System.Collections.ArrayList
    if ($Override) {
        if (Test-Path -LiteralPath $Override) {
            [void]$candidates.Add((Resolve-Path -LiteralPath $Override).ProviderPath)
        } else {
            $oc = Get-Command $Override -ErrorAction SilentlyContinue
            if ($oc -and $oc.Source) { [void]$candidates.Add($oc.Source) }
        }
    }
    if ($env:OPENCODE_UNLIMITED_DUMPCAP) { [void]$candidates.Add($env:OPENCODE_UNLIMITED_DUMPCAP) }
    $cmd = Get-Command "dumpcap.exe" -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { [void]$candidates.Add($cmd.Source) }
    if ($env:ProgramFiles) { [void]$candidates.Add((Join-Path $env:ProgramFiles "Wireshark\dumpcap.exe")) }
    if (${env:ProgramFiles(x86)}) { [void]$candidates.Add((Join-Path ${env:ProgramFiles(x86)} "Wireshark\dumpcap.exe")) }
    if ($env:LOCALAPPDATA) { [void]$candidates.Add((Join-Path $env:LOCALAPPDATA "Programs\Wireshark\dumpcap.exe")) }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return (Resolve-Path -LiteralPath $candidate).ProviderPath
        }
    }
    return $null
}

function Get-MergecapPath([string]$Dumpcap) {
    if ($env:OPENCODE_UNLIMITED_MERGECAP) {
        $override = [string]$env:OPENCODE_UNLIMITED_MERGECAP
        if ($override -and (Test-Path -LiteralPath $override)) {
            return (Resolve-Path -LiteralPath $override).ProviderPath
        }
        $oc = Get-Command $override -ErrorAction SilentlyContinue
        if ($oc -and $oc.Source) { return $oc.Source }
    }
    if (-not $Dumpcap) { return $null }
    $dir = Split-Path -Parent $Dumpcap
    if (-not $dir) { return $null }
    $sibling = Join-Path $dir "mergecap.exe"
    if (Test-Path -LiteralPath $sibling) { return $sibling }
    return $null
}

function Invoke-DumpcapList([string]$Dumpcap) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $lines = @()
    $code = 1
    try {
        $raw = & $Dumpcap -D 2>&1
        $code = $LASTEXITCODE
        foreach ($item in @($raw)) {
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $text = [string]$item.Exception.Message
            } else {
                $text = [string]$item
            }
            if ($text) { $lines += $text }
        }
    } catch {
        $lines += [string]$_.Exception.Message
    } finally {
        $ErrorActionPreference = $old
    }
    if ($code -ne 0) {
        return [pscustomobject]@{ Ok = $false; ExitCode = $code; Error = ($lines -join " "); Interfaces = @(); Raw = @($lines) }
    }
    $list = @()
    foreach ($line in $lines) {
        $m = [regex]::Match($line, '^\s*(\d+)\.\s+(\S+)\s+\((.*)\)\s*$')
        if ($m.Success) {
            $list += [pscustomobject][ordered]@{
                Index  = [int]$m.Groups[1].Value
                Device = [string]$m.Groups[2].Value
                Name   = [string]$m.Groups[3].Value
            }
        }
    }
    return [pscustomobject]@{ Ok = $true; ExitCode = 0; Error = ""; Interfaces = @($list); Raw = @($lines) }
}

function Get-NpcapHint([string]$Dumpcap, [string]$ErrorText) {
    $summary = "Npcap is missing or not usable by dumpcap"
    $hint = "Install Npcap once as administrator"
    try {
        $dir = Split-Path -Parent $Dumpcap
        $installer = @(Get-ChildItem -LiteralPath $dir -Filter "npcap-*.exe" -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
        if ($installer.Count -gt 0) { $hint += " (bundled installer: " + $installer[0].FullName + ")" }
    } catch { }
    $hint += "; uncheck 'Restrict Npcap driver's access to Administrators only' so this non-admin agent can capture"
    if ($ErrorText) { $hint += ". dumpcap said: " + ($ErrorText -replace "\s+", " ").Trim() }
    return [pscustomobject]@{ Summary = $summary; Hint = $hint }
}

function Get-ActiveAdapterNames {
    if ($env:OPENCODE_UNLIMITED_CAPTURE_ACTIVE_ADAPTERS) {
        return @($env:OPENCODE_UNLIMITED_CAPTURE_ACTIVE_ADAPTERS -split '\s*;\s*' | Where-Object { $_ })
    }
    $names = @()
    try {
        $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq "Up" })
        foreach ($adapter in $adapters) {
            if ($adapter.Name) { $names += [string]$adapter.Name }
            if ($adapter.InterfaceDescription) { $names += [string]$adapter.InterfaceDescription }
        }
    } catch { }
    return @($names)
}

function Test-NameListed([string[]]$Names, [string]$Name) {
    foreach ($item in $Names) {
        if ($item -and $Name -and $item -ieq $Name) { return $true }
    }
    return $false
}

function Select-CaptureInterface($Interfaces, [string]$Preferred) {
    $list = @($Interfaces)
    if ($list.Count -eq 0) { return $null }
    if ($Preferred -and $Preferred.Trim()) {
        $pref = $Preferred.Trim()
        $num = 0
        if ([int]::TryParse($pref, [ref]$num)) {
            foreach ($iface in $list) {
                if ([int]$iface.Index -eq $num) { return $iface }
            }
        }
        foreach ($iface in $list) {
            if ($iface.Name -ieq $pref -or $iface.Device -ieq $pref) { return $iface }
        }
        foreach ($iface in $list) {
            if ($iface.Name -like ("*" + $pref + "*") -or $iface.Device -like ("*" + $pref + "*")) { return $iface }
        }
        return $null
    }
    $active = @(Get-ActiveAdapterNames)
    foreach ($iface in $list) {
        if ($iface.Name -match '(?i)arman' -or $iface.Device -match '(?i)arman') {
            if ($active.Count -eq 0 -or (Test-NameListed $active $iface.Name)) { return $iface }
        }
    }
    try {
        $routes = @(Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction SilentlyContinue | Sort-Object @{ Expression = { [int]$_.RouteMetric + [int]$_.InterfaceMetric } })
        foreach ($route in $routes) {
            $adapter = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction SilentlyContinue
            if (-not $adapter -or $adapter.Status -ne "Up") { continue }
            foreach ($iface in $list) {
                if ($iface.Name -ieq $adapter.Name -or $iface.Name -ieq $adapter.InterfaceDescription) { return $iface }
            }
            foreach ($iface in $list) {
                if (($iface.Name -and $adapter.Name -and $adapter.Name -like ("*" + $iface.Name + "*")) -or
                    ($iface.Name -and $adapter.Name -and $iface.Name -like ("*" + $adapter.Name + "*"))) { return $iface }
            }
        }
    } catch { }
    $candidates = @()
    foreach ($iface in $list) {
        if ($iface.Name -match '(?i)loopback') { continue }
        if (Test-NameListed $active $iface.Name) { $candidates += $iface }
    }
    if ($candidates.Count -eq 1) { return $candidates[0] }
    return $null
}

function Resolve-CaptureFilter([string]$Custom) {
    if ($Custom -and $Custom.Trim()) { return $Custom.Trim() }
    $clauses = New-Object System.Collections.ArrayList
    foreach ($hostName in @("opencode.ai", "models.opencode.ai")) {
        try {
            $addrs = [System.Net.Dns]::GetHostAddresses($hostName)
            foreach ($addr in @($addrs)) {
                $ip = [string]$addr.IPAddressToString
                if (-not $ip -or $ip.Contains("%")) { continue }
                $clause = if ($ip.Contains(":")) { "ip6 host " + $ip } else { "ip host " + $ip }
                if (-not $clauses.Contains($clause)) { [void]$clauses.Add($clause) }
            }
        } catch { }
    }
    if ($clauses.Count -eq 0) {
        return "tcp port 443 and (host opencode.ai or host models.opencode.ai)"
    }
    return "tcp port 443 and (" + (@($clauses) -join " or ") + ")"
}

function Read-CaptureState {
    if (-not (Test-Path -LiteralPath $StateFile)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($StateFile)
        if (-not $text.Trim()) { return $null }
        return ($text | ConvertFrom-Json)
    } catch { return $null }
}

function Get-CaptureAgentProcess($State) {
    $agentPid = 0
    if ($State -and $State.agentPid) {
        try { $agentPid = [int]$State.agentPid } catch { $agentPid = 0 }
    }
    if ($agentPid -le 0) {
        $raw = (Read-TextFile $PidFile).Trim()
        if ($raw -match '^\d+') { $agentPid = [int]$Matches[0] }
    }
    if ($agentPid -le 0) { return $null }
    try {
        $proc = Get-CimInstance Win32_Process -Filter ("ProcessId = " + $agentPid) -ErrorAction SilentlyContinue
        if ($proc -and $proc.CommandLine -and $proc.CommandLine -match 'limit-capture\.ps1') { return $proc }
    } catch { }
    return $null
}

function Get-DumpcapProcess($State) {
    if (-not $State -or -not $State.dumpcapPid) { return $null }
    $dumpPid = 0
    try { $dumpPid = [int]$State.dumpcapPid } catch { $dumpPid = 0 }
    if ($dumpPid -le 0) { return $null }
    try {
        $proc = Get-CimInstance Win32_Process -Filter ("ProcessId = " + $dumpPid) -ErrorAction SilentlyContinue
        if ($proc -and ($proc.Name -match '(?i)dumpcap' -or ($proc.CommandLine -and $proc.CommandLine -match 'ocu-ring'))) { return $proc }
    } catch { }
    return $null
}

function Clear-StaleCaptureState {
    $state = Read-CaptureState
    $changed = $false
    $staleDumpPid = 0
    if ($state -and $state.dumpcapPid) {
        try { $staleDumpPid = [int]$state.dumpcapPid } catch { $staleDumpPid = 0 }
    }
    if ($staleDumpPid -gt 0) {
        $dp = Get-DumpcapProcess $state
        if ($dp) {
            Stop-ProcessTree -TargetPid $staleDumpPid
            $changed = $true
        }
    }
    if (Test-Path -LiteralPath $StateFile) { Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue; $changed = $true }
    if (Test-Path -LiteralPath $PidFile) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue; $changed = $true }
    if (Test-Path -LiteralPath $RingDir) { Remove-Item -LiteralPath $RingDir -Recurse -Force -ErrorAction SilentlyContinue; $changed = $true }
    $workDir = Join-Path $CaptureDir "work"
    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue; $changed = $true }
    if ($changed) {
        Write-Timeline "capture.stale_cleanup" ([ordered]@{ staleDumpcapPid = $staleDumpPid })
    }
}

function Find-LimitTrigger([string]$Path, [ref]$Offset, [DateTime]$ArmAt) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $start = [long]$Offset.Value
    try { $length = [long](Get-Item -LiteralPath $Path).Length } catch { return $null }
    if ($length -lt $start) { $start = [long]0 }
    if ($length -le $start) { $Offset.Value = $start; return $null }
    $count = [int]($length - $start)
    if ($count -le 0) { $Offset.Value = $start; return $null }
    if ($count -gt (4 * 1024 * 1024)) { $count = 4 * 1024 * 1024 }
    $buf = New-Object byte[] $count
    $read = 0
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        [void]$fs.Seek($start, [System.IO.SeekOrigin]::Begin)
        while ($read -lt $count) {
            $n = $fs.Read($buf, $read, $count - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    } catch {
        return $null
    } finally {
        if ($fs) { try { $fs.Dispose() } catch { } }
    }
    if ($read -le 0) { $Offset.Value = $start; return $null }
    $lastNl = -1
    for ($i = $read - 1; $i -ge 0; $i--) {
        if ($buf[$i] -eq 10) { $lastNl = $i; break }
    }
    if ($lastNl -lt 0) { return $null }
    $Offset.Value = $start + $lastNl + 1
    $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $lastNl)
    foreach ($line in ($text -split "`n")) {
        $trim = $line.Trim()
        if (-not $trim) { continue }
        $ev = $null
        try { $ev = $trim | ConvertFrom-Json } catch { continue }
        if (-not $ev -or -not $ev.kind) { continue }
        if ([string]$ev.kind -ne "limit.detected") { continue }
        $when = [DateTime]::MinValue
        $parsed = [DateTimeOffset]::MinValue
        if ($ev.at -and [DateTimeOffset]::TryParse([string]$ev.at, [ref]$parsed)) {
            $when = $parsed.UtcDateTime
        } else {
            $when = Get-Date
        }
        if ($when -lt $ArmAt.AddSeconds(-1)) { continue }
        return $ev
    }
    return $null
}

function Save-CaptureIncident($Trigger, [DateTime]$TriggeredAt, [DateTime]$ArmAt, $InterfaceInfo, [string]$FilterText, [string]$Dumpcap, [int]$DumpExitCode, [bool]$DumpExitedEarly, [string]$DumpErrPath, [string]$WorkDir = "", [int]$Restarts = 0) {
    $baseName = "incident-" + $TriggeredAt.ToUniversalTime().ToString("yyyyMMdd-HHmmss")
    $incidentDir = Join-Path $CaptureDir $baseName
    $suffix = 1
    while (Test-Path -LiteralPath $incidentDir) {
        $suffix += 1
        $incidentDir = Join-Path $CaptureDir ($baseName + "-" + [string]$suffix)
    }
    New-Item -ItemType Directory -Path $incidentDir -Force | Out-Null
    $partsDir = Join-Path $incidentDir "parts"
    New-Item -ItemType Directory -Path $partsDir -Force | Out-Null
    $collected = @()
    foreach ($dir in @($WorkDir, $RingDir)) {
        if ($dir -and (Test-Path -LiteralPath $dir)) {
            $collected += @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter "*.pcapng" -ErrorAction SilentlyContinue)
        }
    }
    $sourceFiles = @($collected | Sort-Object @{ Expression = { $_.LastWriteTimeUtc } }, @{ Expression = { $_.FullName } })
    $copied = @()
    $partIndex = 0
    foreach ($file in $sourceFiles) {
        $partIndex += 1
        $dest = Join-Path $partsDir (("{0:d3}-{1}" -f $partIndex, $file.Name))
        try {
            $in = [System.IO.File]::Open($file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            try {
                $out = [System.IO.File]::Open($dest, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try { $in.CopyTo($out) } finally { $out.Dispose() }
            } finally { $in.Dispose() }
            if ((Get-Item -LiteralPath $dest).Length -gt 0) { $copied += $dest }
        } catch {
            try {
                Copy-Item -LiteralPath $file.FullName -Destination $dest -Force -ErrorAction Stop
                if ((Get-Item -LiteralPath $dest).Length -gt 0) { $copied += $dest }
            } catch { }
        }
    }
    $packetsPath = ""
    $mergeStatus = "no_packets"
    $mergeError = ""
    $savedFiles = @()
    if ($copied.Count -eq 1) {
        $candidate = Join-Path $incidentDir "packets.pcapng"
        try {
            Move-Item -LiteralPath $copied[0] -Destination $candidate -Force -ErrorAction Stop
            $packetsPath = $candidate
            $savedFiles = @($candidate)
            if (Test-Path -LiteralPath $partsDir) { Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue }
            $mergeStatus = "single"
        } catch {
            $savedFiles = @($copied)
            $mergeStatus = "single_kept_parts"
        }
    } elseif ($copied.Count -gt 1) {
        $mergecap = Get-MergecapPath $Dumpcap
        if ($mergecap) {
            $candidate = Join-Path $incidentDir "packets.pcapng"
            $mergeOk = $false
            $old = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                $mergeOut = & $mergecap -w $candidate @($copied) 2>&1
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $candidate) -and (Get-Item -LiteralPath $candidate).Length -gt 0) {
                    $mergeOk = $true
                } else {
                    $mergeError = (@($mergeOut) | ForEach-Object { [string]$_ }) -join " "
                }
            } catch {
                $mergeError = [string]$_.Exception.Message
            } finally {
                $ErrorActionPreference = $old
            }
            if ($mergeOk) {
                $packetsPath = $candidate
                $savedFiles = @($candidate)
                if (Test-Path -LiteralPath $partsDir) { Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue }
                $mergeStatus = "merged"
            } else {
                $mergeStatus = "merge_failed_parts_kept"
                $savedFiles = @($copied)
                if (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue }
            }
        } else {
            $mergeStatus = "mergecap_not_found_parts_kept"
            $savedFiles = @($copied)
        }
    }
    if (Test-Path -LiteralPath $partsDir) {
        $left = @(Get-ChildItem -LiteralPath $partsDir -Force -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) { Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $totalBytes = [long]0
    $relFiles = @()
    foreach ($f in @($savedFiles)) {
        try { $totalBytes += [long](Get-Item -LiteralPath $f).Length } catch { }
        if ($f.Length -gt $incidentDir.Length) {
            $relFiles += $f.Substring($incidentDir.Length).TrimStart("\")
        } else {
            $relFiles += [System.IO.Path]::GetFileName($f)
        }
    }
    $trigData = if ($Trigger) { $Trigger.data } else { $null }
    $meta = [ordered]@{
        schema           = 1
        createdAt        = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        armAt            = $ArmAt.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        triggerAt        = $TriggeredAt.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        interface        = [ordered]@{ index = [int]$InterfaceInfo.Index; name = [string]$InterfaceInfo.Name; device = [string]$InterfaceInfo.Device }
        filter           = $FilterText
        snapLen          = $SnapLen
        postSec          = $PostSec
        dumpcap          = $Dumpcap
        dumpcapExitCode  = $DumpExitCode
        dumpcapExitedEarly = $DumpExitedEarly
        dumpcapError     = (Read-TextFile $DumpErrPath).Trim()
        restarts         = $Restarts
        sourceFiles      = @($sourceFiles | ForEach-Object { [string]$_.Name })
        mergeStatus      = $mergeStatus
        mergeError       = $mergeError
        packets          = if ($packetsPath) { "packets.pcapng" } else { "" }
        files            = @($relFiles)
        bytes            = $totalBytes
        timeline         = $TimelineFile
        triggerEvent     = [ordered]@{ at = [string]$Trigger.at; kind = [string]$Trigger.kind; data = $trigData }
        note             = "TLS payload stays encrypted; this capture records connection metadata and timing."
    }
    $metaPath = Join-Path $incidentDir "incident.json"
    Write-TextFile $metaPath (($meta | ConvertTo-Json -Depth 10) + "`n")
    $fileCount = @($savedFiles).Count
    Write-Timeline "capture.saved" ([ordered]@{
        path             = $incidentDir
        files            = @($savedFiles | ForEach-Object { [string]$_ })
        fileCount        = $fileCount
        bytes            = $totalBytes
        mergeStatus      = $mergeStatus
        restarts         = $Restarts
        triggerRun       = if ($trigData -and $trigData.run) { [string]$trigData.run } else { "" }
        triggerReason    = if ($trigData -and $trigData.reason) { [string]$trigData.reason } else { "" }
        dumpcapExitedEarly = $DumpExitedEarly
        dumpcapExitCode  = $DumpExitCode
    })
    Write-Step "==> capture saved"
    Write-Info ("folder   : " + $incidentDir)
    if ($packetsPath) {
        Write-Info ("packets  : " + $packetsPath + " (" + $totalBytes + " bytes, " + $mergeStatus + ")")
    } else {
        Write-Info ("packets  : none (" + $mergeStatus + ", files=" + $fileCount + ")")
    }
    Write-Info ("metadata : " + $metaPath)
    return [pscustomobject]@{ Ok = $true; Path = $incidentDir; Packets = $packetsPath; Files = @($savedFiles); Bytes = $totalBytes; MergeStatus = $mergeStatus }
}

function Start-CaptureDumpcap([string]$DumpcapPath, $Iface, [string]$FilterText, [string]$ErrPath, [string]$OutPath, [string]$Pattern) {
    $dumpArgs = @(
        "-i", [string]$Iface.Index,
        "-q",
        "-F", "pcapng",
        "-s", [string]$SnapLen,
        "-f", $FilterText,
        "-b", ("filesize:" + [string]$PreFileKb),
        "-b", ("duration:" + [string]$RingSeconds),
        "-b", ("files:" + [string]$RingFiles),
        "-w", $Pattern
    )
    # Launch through cmd.exe with its own file redirection so the Process object keeps a
    # real handle and we can read ExitCode after the process exits (Start-Process -PassThru
    # with -Redirect* returns an object whose ExitCode is always empty on Windows PowerShell 5.1).
    $exe = (ConvertTo-ArgString @($DumpcapPath))
    $inner = $exe + " " + (ConvertTo-ArgString $dumpArgs) + " > " + (ConvertTo-ArgString @($OutPath)) + " 2> " + (ConvertTo-ArgString @($ErrPath))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Join-Path $env:SystemRoot "System32\cmd.exe")
    $psi.Arguments = "/d /s /c `"" + $inner + "`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $dir = Split-Path -Parent $DumpcapPath
    if ($dir) { $psi.WorkingDirectory = $dir }
    return [System.Diagnostics.Process]::Start($psi)
}

function Get-DumpcapFailureText([string]$ErrPath, [string]$OutPath) {
    return ((Read-TextFile $ErrPath) + " " + (Read-TextFile $OutPath)).Trim()
}

function Test-TransientDumpcapFailure([string]$ErrorText, [int]$ExitCode) {
    if ($ExitCode -eq 0) { return $true }
    if (-not $ErrorText) { return $false }
    return ($ErrorText -match '(?i)no longer attached|not attached|disappeared|been removed|does not exist|no such device|failed to set hardware filter|network adapter|interface.*(?:removed|unavailable|not found)')
}

function Write-CaptureAgentState([string]$Status, [string]$Dumpcap, [int]$DumpcapPid, $Iface, [string]$FilterText, [DateTime]$ArmAt, [string]$Pattern) {
    $state = [ordered]@{
        status          = $Status
        agentPid        = $PID
        dumpcapPid      = $DumpcapPid
        dumpcapPath     = $Dumpcap
        interfaceIndex  = [int]$Iface.Index
        interfaceName   = [string]$Iface.Name
        interfaceDevice = [string]$Iface.Device
        filter          = $FilterText
        armAt           = $ArmAt.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        postSec         = $PostSec
        preFileKb       = $PreFileKb
        ringFiles       = $RingFiles
        ringSeconds     = $RingSeconds
        snapLen         = $SnapLen
        ringDir         = $RingDir
        ringPattern     = $Pattern
        configDir       = $ConfigDir
    }
    Write-TextFile $StateFile (($state | ConvertTo-Json -Depth 5) + "`n")
}

function Invoke-CaptureAgent {
    $dumpcap = Get-DumpcapPath $DumpcapPath
    if (-not $dumpcap) {
        Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "dumpcap_not_found" })
        Write-Bad "dumpcap.exe not found"
        return $false
    }
    $listInfo = Invoke-DumpcapList $dumpcap
    if (-not $listInfo.Ok) {
        Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "npcap_unavailable"; dumpcap = $dumpcap; exitCode = $listInfo.ExitCode; error = $listInfo.Error })
        Write-Bad ("dumpcap cannot list interfaces: " + $listInfo.Error)
        return $false
    }
    $iface = Select-CaptureInterface $listInfo.Interfaces $Interface
    if (-not $iface) {
        Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "interface_not_found"; interface = $Interface })
        Write-Bad ("capture interface not found: " + $Interface)
        return $false
    }
    $preferredName = [string]$iface.Name
    $customFilter = [bool]($Filter -and $Filter.Trim())
    if ($customFilter) { $effectiveFilter = $Filter.Trim() } else { $effectiveFilter = Resolve-CaptureFilter "" }
    $armAt = (Get-Date).ToUniversalTime()
    $workDir = Join-Path $CaptureDir "work"
    $ringPattern = Join-Path $RingDir "ocu-ring.pcapng"
    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $RingDir) { Remove-Item -LiteralPath $RingDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $RingDir -Force | Out-Null
    $dumpOut = Join-Path $RingDir "dumpcap.out"
    $dumpErr = Join-Path $RingDir "dumpcap.err"
    $dumpProc = $null
    $stateWritten = $false
    $saved = $false
    $offset = [long]0
    if (Test-Path -LiteralPath $TimelineFile) {
        try { $offset = [long](Get-Item -LiteralPath $TimelineFile).Length } catch { $offset = 0 }
    }
    $triggered = $false
    $trigger = $null
    $triggeredAt = $null
    $deadline = $null
    $restartCount = 0
    $fatalCount = 0
    try {
        $dumpProc = Start-CaptureDumpcap $dumpcap $iface $effectiveFilter $dumpErr $dumpOut $ringPattern
        Start-Sleep -Milliseconds 800
        $dumpProc.Refresh()
        if ($dumpProc.HasExited) {
            $errText = Get-DumpcapFailureText $dumpErr $dumpOut
            Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "dumpcap_exited"; exitCode = [int]$dumpProc.ExitCode; error = $errText; interface = [string]$iface.Name; filter = $effectiveFilter })
            Write-Bad ("dumpcap stopped at start (exit " + [string]$dumpProc.ExitCode + "): " + $errText)
            return $false
        }
        Write-CaptureAgentState "armed" $dumpcap ([int]$dumpProc.Id) $iface $effectiveFilter $armAt $ringPattern
        Write-TextFile $PidFile ([string]$PID)
        $stateWritten = $true
        Write-Step "==> limit capture armed"
        Write-Info ("dumpcap  : " + $dumpcap + " (pid " + $dumpProc.Id + ")")
        Write-Info ("interface: " + $iface.Index + " " + $iface.Name)
        Write-Info ("filter   : " + $effectiveFilter)
        Write-Info ("ring     : " + $RingFiles + " files, " + $RingSeconds + "s / " + $PreFileKb + " KB each")
        Write-Info ("post     : " + $PostSec + "s after the next limit.detected event")
        Write-Timeline "capture.armed" ([ordered]@{
            agentPid        = $PID
            dumpcapPid      = [int]$dumpProc.Id
            interface       = [string]$iface.Name
            interfaceIndex  = [int]$iface.Index
            interfaceDevice = [string]$iface.Device
            filter          = $effectiveFilter
            postSec         = $PostSec
            preFileKb       = $PreFileKb
            ringFiles       = $RingFiles
            ringSeconds     = $RingSeconds
            snapLen         = $SnapLen
        })
        while ($true) {
            $now = Get-Date
            if (-not $triggered) {
                $trigger = Find-LimitTrigger $TimelineFile ([ref]$offset) $armAt
                if ($trigger) {
                    $triggered = $true
                    $triggeredAt = $now
                    $deadline = $triggeredAt.AddSeconds($PostSec)
                    $trigData = if ($trigger.data) { $trigger.data } else { $null }
                    $trigRun = if ($trigData -and $trigData.run) { [string]$trigData.run } else { "" }
                    $trigMsg = if ($trigData -and $trigData.message) { [string]$trigData.message } else { "" }
                    $trigReason = if ($trigData -and $trigData.reason) { [string]$trigData.reason } else { "" }
                    $pidForTrigger = 0
                    if ($dumpProc) {
                        try { $dumpProc.Refresh(); if (-not $dumpProc.HasExited) { $pidForTrigger = [int]$dumpProc.Id } } catch { }
                    }
                    Write-Timeline "capture.trigger" ([ordered]@{
                        run       = $trigRun
                        message   = $trigMsg
                        reason    = $trigReason
                        logAt     = if ($trigData -and $trigData.at) { [string]$trigData.at } else { "" }
                        eventAt   = [string]$trigger.at
                        armedSec  = [int]($triggeredAt.ToUniversalTime() - $armAt).TotalSeconds
                        dumpcapPid = $pidForTrigger
                    })
                    Write-CaptureAgentState "post" $dumpcap $pidForTrigger $iface $effectiveFilter $armAt $ringPattern
                    Write-Step ("==> free limit seen; keeping capture for " + $PostSec + "s")
                    Write-Info ("trigger  : run=" + $trigRun + "  reason=" + $trigReason)
                }
            }
            $alive = $false
            if ($dumpProc) {
                try { $dumpProc.Refresh(); $alive = -not $dumpProc.HasExited } catch { $alive = $false }
            }
            if (-not $alive) {
                if ($dumpProc) {
                    $exitCode = 0
                    try { $dumpProc.Refresh(); if ($dumpProc.HasExited) { $exitCode = [int]$dumpProc.ExitCode } } catch { }
                    $errText = Get-DumpcapFailureText $dumpErr $dumpOut
                    if ($triggered -and (Test-Path -LiteralPath $RingDir)) {
                        $pcapFiles = @(Get-ChildItem -LiteralPath $RingDir -File -Filter "*.pcapng" -ErrorAction SilentlyContinue)
                        if ($pcapFiles.Count -gt 0) {
                            $segIndex = @(Get-ChildItem -LiteralPath $workDir -Directory -ErrorAction SilentlyContinue).Count
                            $segDir = Join-Path $workDir ("seg-" + $segIndex.ToString("00"))
                            New-Item -ItemType Directory -Path $segDir -Force | Out-Null
                            foreach ($pf in $pcapFiles) {
                                try { Move-Item -LiteralPath $pf.FullName -Destination (Join-Path $segDir $pf.Name) -Force -ErrorAction Stop } catch { }
                            }
                        }
                    }
                    $transient = Test-TransientDumpcapFailure $errText $exitCode
                    if (-not $transient) {
                        $fatalCount += 1
                        $shortErr = ($errText -replace "\s+", " ").Trim()
                        if ($shortErr.Length -gt 400) { $shortErr = $shortErr.Substring(0, 400) }
                        Write-Timeline "capture.dumpcap_error" ([ordered]@{ exitCode = $exitCode; error = $shortErr; fatalCount = $fatalCount; triggered = $triggered })
                        if ($fatalCount -ge 3) {
                            Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "dumpcap_exited"; exitCode = $exitCode; error = $shortErr; restarts = $restartCount })
                            Write-Bad ("dumpcap failed repeatedly (exit " + $exitCode + "): " + $shortErr)
                            return $false
                        }
                    } else {
                        $fatalCount = 0
                    }
                    $dumpProc = $null
                }
                if ($triggered -and (Get-Date) -ge $deadline) { break }
                Start-Sleep -Milliseconds 700
                if ($triggered -and (Get-Date) -ge $deadline) { break }
                $newIface = $null
                $listNow = Invoke-DumpcapList $dumpcap
                if ($listNow.Ok) {
                    $newIface = Select-CaptureInterface $listNow.Interfaces $preferredName
                    if (-not $newIface) { $newIface = Select-CaptureInterface $listNow.Interfaces "" }
                }
                if (-not $newIface) { continue }
                if ($triggered -and (Get-Date) -ge $deadline) { break }
                $iface = $newIface
                if (-not $customFilter) {
                    try {
                        $refreshed = Resolve-CaptureFilter ""
                        if ($refreshed -and $refreshed.Trim()) { $effectiveFilter = $refreshed.Trim() }
                    } catch { }
                }
                if (Test-Path -LiteralPath $RingDir) { Remove-Item -LiteralPath $RingDir -Recurse -Force -ErrorAction SilentlyContinue }
                New-Item -ItemType Directory -Path $RingDir -Force | Out-Null
                $dumpOut = Join-Path $RingDir "dumpcap.out"
                $dumpErr = Join-Path $RingDir "dumpcap.err"
                $restartCount += 1
                try {
                    $dumpProc = Start-CaptureDumpcap $dumpcap $iface $effectiveFilter $dumpErr $dumpOut $ringPattern
                } catch {
                    $dumpProc = $null
                    continue
                }
                Start-Sleep -Milliseconds 800
                try { $dumpProc.Refresh() } catch { }
                if ($dumpProc.HasExited) {
                    $exitCode = 0
                    try { $exitCode = [int]$dumpProc.ExitCode } catch { }
                    $errText = Get-DumpcapFailureText $dumpErr $dumpOut
                    if (-not (Test-TransientDumpcapFailure $errText $exitCode)) { $fatalCount += 1 } else { $fatalCount = 0 }
                    if ($fatalCount -ge 3) {
                        $shortErr = ($errText -replace "\s+", " ").Trim()
                        if ($shortErr.Length -gt 400) { $shortErr = $shortErr.Substring(0, 400) }
                        Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "dumpcap_exited"; exitCode = $exitCode; error = $shortErr; restarts = $restartCount })
                        Write-Bad ("dumpcap failed repeatedly (exit " + $exitCode + "): " + $shortErr)
                        return $false
                    }
                    $dumpProc = $null
                    continue
                }
                $fatalCount = 0
                $newPid = [int]$dumpProc.Id
                Write-CaptureAgentState $(if ($triggered) { "post" } else { "armed" }) $dumpcap $newPid $iface $effectiveFilter $armAt $ringPattern
                Write-Timeline "capture.restart" ([ordered]@{
                    restartCount   = $restartCount
                    triggered      = $triggered
                    interface      = [string]$iface.Name
                    interfaceIndex = [int]$iface.Index
                    dumpcapPid     = $newPid
                    filter         = $effectiveFilter
                    reason         = "adapter_or_dumpcap_restarted"
                })
                Write-Step ("==> capture resumed on " + $iface.Name + " (restart " + $restartCount + ", dumpcap pid " + $newPid + ")")
                continue
            }
            if ($triggered) {
                if ((Get-Date) -ge $deadline) { break }
                $left = ($deadline - (Get-Date)).TotalMilliseconds
                $wait = if ($left -lt 500) { [int]$left } else { 500 }
                if ($wait -lt 1) { $wait = 1 }
                Start-Sleep -Milliseconds $wait
            } else {
                Start-Sleep -Milliseconds 300
            }
        }
        $dumpExitedEarly = $false
        $dumpExitCode = 0
        if ($dumpProc) {
            try {
                $dumpProc.Refresh()
                if ($dumpProc.HasExited) { $dumpExitedEarly = $true; $dumpExitCode = [int]$dumpProc.ExitCode }
            } catch { }
            if (-not $dumpExitedEarly) { Stop-ProcessTree -TargetPid ([int]$dumpProc.Id) }
            Start-Sleep -Milliseconds 400
            if (-not $dumpExitedEarly) {
                try { $dumpProc.Refresh(); if ($dumpProc.HasExited) { $dumpExitCode = [int]$dumpProc.ExitCode } } catch { }
            }
        }
        $outcome = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggeredAt -ArmAt $armAt -InterfaceInfo $iface -FilterText $effectiveFilter -Dumpcap $dumpcap -DumpExitCode $dumpExitCode -DumpExitedEarly $dumpExitedEarly -DumpErrPath $dumpErr -WorkDir $workDir -Restarts $restartCount
        if ($outcome -and $outcome.Ok) {
            $saved = $true
            return $true
        }
        return $false
    } catch {
        Write-Timeline "capture.agent_failed" ([ordered]@{ reason = "exception"; error = [string]$_.Exception.Message })
        Write-Bad ("capture agent failed: " + $_.Exception.Message)
        return $false
    } finally {
        if ($dumpProc) {
            try { $dumpProc.Refresh(); if (-not $dumpProc.HasExited) { Stop-ProcessTree -TargetPid ([int]$dumpProc.Id) } } catch { }
        }
        if ($stateWritten) {
            try {
                $curPid = (Read-TextFile $PidFile).Trim()
                if ($curPid -eq [string]$PID) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue }
            } catch { }
            try {
                $curState = Read-CaptureState
                if ($curState -and [int]$curState.agentPid -eq $PID) { Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue }
            } catch { }
        }
        foreach ($dir in @($RingDir, $workDir)) {
            if ($dir -and (Test-Path -LiteralPath $dir)) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

function Show-CaptureStatus {
    Write-Step "==> limit capture"
    $dumpcap = Get-DumpcapPath $DumpcapPath
    if (-not $dumpcap) {
        Write-Warn2 "dumpcap  : not found (install Wireshark for Windows)"
    } else {
        Write-Info ("dumpcap  : " + $dumpcap)
        $listInfo = Invoke-DumpcapList $dumpcap
        if ($listInfo.Ok) {
            Write-Ok ("Npcap    : ready (" + @($listInfo.Interfaces).Count + " capture interfaces)")
            $iface = Select-CaptureInterface $listInfo.Interfaces $Interface
            if ($iface) { Write-Info ("auto if  : " + $iface.Index + " " + $iface.Name) }
        } else {
            $hint = Get-NpcapHint $dumpcap $listInfo.Error
            Write-Warn2 ("Npcap    : " + $hint.Summary)
            Write-Info $hint.Hint
        }
    }
    $state = Read-CaptureState
    $agent = Get-CaptureAgentProcess $state
    if ($agent) {
        Write-Ok ("armed    : yes (agent pid " + [int]$agent.ProcessId + ", dumpcap pid " + [string]$state.dumpcapPid + ")")
        Write-Info ("interface: " + [string]$state.interfaceIndex + " " + [string]$state.interfaceName)
        Write-Info ("filter   : " + [string]$state.filter)
        Write-Info ("armed at : " + [string]$state.armAt)
        $dumpProc = Get-DumpcapProcess $state
        if ($dumpProc) { Write-Ok ("capturing: yes (dumpcap pid " + [int]$state.dumpcapPid + ")") }
        else { Write-Warn2 ("capturing: dumpcap pid " + [string]$state.dumpcapPid + " is not running") }
        $ringCount = 0
        $ringBytes = [long]0
        if (Test-Path -LiteralPath $RingDir) {
            $files = @(Get-ChildItem -LiteralPath $RingDir -File -Filter "*.pcapng" -ErrorAction SilentlyContinue)
            $ringCount = $files.Count
            foreach ($file in $files) { $ringBytes += [long]$file.Length }
        }
        Write-Info ("ring     : " + $ringCount + " files, " + $ringBytes + " bytes")
        Write-Info ("post     : " + [string]$state.postSec + "s after the next limit.detected event")
    } else {
        Write-Info "armed    : no"
        if ($state -or (Test-Path -LiteralPath $PidFile)) {
            Write-Warn2 "stale capture state found; run capture stop (or arm again) to clean it"
        }
    }
    $watcherPid = 0
    $wp = (Read-TextFile $WatcherPidFile).Trim()
    if ($wp -match '^\d+') { $watcherPid = [int]$Matches[0] }
    $watcherAlive = $false
    if ($watcherPid -gt 0) {
        try {
            $w = Get-CimInstance Win32_Process -Filter ("ProcessId = " + $watcherPid) -ErrorAction SilentlyContinue
            if ($w -and $w.CommandLine -and $w.CommandLine -match 'opencode-unlimited\.ps1"?\s+watch') { $watcherAlive = $true }
        } catch { }
    }
    if ($watcherAlive) { Write-Info ("watcher  : running (pid " + $watcherPid + ")") }
    else { Write-Warn2 "watcher  : not running (limit.detected events need: opencode-unlimited vpn on)" }
    $incidents = @(Get-ChildItem -LiteralPath $CaptureDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "incident-*" } | Sort-Object Name -Descending)
    if ($incidents.Count -gt 0) {
        Write-Info ("saved    : " + $incidents.Count + " incident capture(s), latest " + $incidents[0].FullName)
    } else {
        Write-Info "saved    : none yet"
    }
    Write-Info ("folder   : " + $CaptureDir)
}

function Show-CaptureList {
    Write-Step "==> saved limit captures"
    $items = @(Get-ChildItem -LiteralPath $CaptureDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "incident-*" } | Sort-Object Name -Descending)
    if ($items.Count -eq 0) {
        Write-Info ("no incidents yet in " + $CaptureDir)
        return
    }
    foreach ($dir in $items) {
        $meta = $null
        $metaPath = Join-Path $dir.FullName "incident.json"
        if (Test-Path -LiteralPath $metaPath) {
            try { $meta = [System.IO.File]::ReadAllText($metaPath) | ConvertFrom-Json } catch { $meta = $null }
        }
        $size = [long]0
        $packetsPath = Join-Path $dir.FullName "packets.pcapng"
        if (Test-Path -LiteralPath $packetsPath) {
            $size = [long](Get-Item -LiteralPath $packetsPath).Length
        } else {
            foreach ($file in @(Get-ChildItem -LiteralPath $dir.FullName -Recurse -File -Filter "*.pcapng" -ErrorAction SilentlyContinue)) {
                $size += [long]$file.Length
            }
        }
        $run = "?"
        if ($meta -and $meta.triggerEvent -and $meta.triggerEvent.data -and $meta.triggerEvent.data.run) {
            $run = [string]$meta.triggerEvent.data.run
        }
        $state = if ($meta) { [string]$meta.mergeStatus } else { "no metadata" }
        Write-Host ("  " + $dir.Name + "  run=" + $run + "  " + $size + " bytes  " + $state)
        Write-Info $dir.FullName
    }
}

function Stop-CaptureArm {
    Write-Step "==> limit capture stop"
    $state = Read-CaptureState
    $agent = Get-CaptureAgentProcess $state
    $dumpPid = 0
    if ($state -and $state.dumpcapPid) {
        try { $dumpPid = [int]$state.dumpcapPid } catch { $dumpPid = 0 }
    }
    $stopped = $false
    if ($agent) {
        $agentPid = [int]$agent.ProcessId
        Stop-ProcessTree -TargetPid $agentPid
        $stopped = $true
        Write-Timeline "capture.stop" ([ordered]@{ agentPid = $agentPid; dumpcapPid = $dumpPid; reason = "user_stop" })
    }
    if ($dumpPid -gt 0) {
        $dp = Get-DumpcapProcess $state
        if ($dp) {
            Stop-ProcessTree -TargetPid $dumpPid
            $stopped = $true
        }
    }
    Start-Sleep -Milliseconds 300
    Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $RingDir) {
        Remove-Item -LiteralPath $RingDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $workDir = Join-Path $CaptureDir "work"
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($stopped) {
        Write-Ok "capture agent stopped; saved incidents were kept"
    } else {
        Write-Info "capture is not armed"
    }
    return $true
}

function Show-CaptureHelp {
    Write-Step "opencode-unlimited capture [arm|status|stop|list]"
    Write-Step ""
    Write-Info "arm                  arm one-shot capture; waits for the next limit.detected"
    Write-Info "                     a rolling ring keeps recent packets, then keeps -PostSec after the hit"
    Write-Info "status               dumpcap/Npcap readiness, armed agent, watcher, saved captures"
    Write-Info "stop                 disarm, stop dumpcap, remove the pre-roll ring"
    Write-Info "list                 saved incident folders and packet sizes"
    Write-Step ""
    Write-Info "-PostSec N           seconds to keep capturing after the limit (default 90, range 5-600)"
    Write-Info "-Interface NAME      capture interface index or name (default: Arman VPN, else default route)"
    Write-Info "-Filter BPF          override the default filter for opencode.ai and models.opencode.ai"
    Write-Step ""
    Write-Info "Saved to: $CaptureDir"
    Write-Info "Needs Npcap + Wireshark dumpcap. Install Npcap once as administrator, then re-run."
}

function Invoke-CaptureArm {
    Write-Step "==> limit capture"
    $state = Read-CaptureState
    $existing = Get-CaptureAgentProcess $state
    if ($existing) {
        Write-Ok ("already armed (agent pid " + [int]$existing.ProcessId + ")")
        if ($state) {
            Write-Info ("interface: " + [string]$state.interfaceIndex + " " + [string]$state.interfaceName)
            Write-Info ("filter   : " + [string]$state.filter)
            Write-Info ("armed at : " + [string]$state.armAt)
        }
        Write-Info "capture status to inspect; capture stop to disarm"
        return $true
    }
    Clear-StaleCaptureState
    $dumpcap = Get-DumpcapPath $DumpcapPath
    if (-not $dumpcap) {
        Write-Bad "dumpcap.exe not found"
        Write-Info "install Wireshark for Windows (includes dumpcap.exe and mergecap.exe)"
        Write-Timeline "capture.arm_failed" ([ordered]@{ reason = "dumpcap_not_found" })
        return $false
    }
    Write-Info ("dumpcap  : " + $dumpcap)
    $listInfo = Invoke-DumpcapList $dumpcap
    if (-not $listInfo.Ok) {
        $hint = Get-NpcapHint $dumpcap $listInfo.Error
        Write-Bad ($hint.Summary + " (dumpcap exit " + [string]$listInfo.ExitCode + ")")
        Write-Info $hint.Hint
        Write-Timeline "capture.arm_failed" ([ordered]@{ reason = "npcap_unavailable"; dumpcap = $dumpcap; dumpcapExit = $listInfo.ExitCode; error = $listInfo.Error; hint = $hint.Hint })
        return $false
    }
    $iface = Select-CaptureInterface $listInfo.Interfaces $Interface
    if (-not $iface) {
        $names = @($listInfo.Interfaces | ForEach-Object { [string]$_.Index + " " + [string]$_.Name })
        Write-Bad "capture interface not found or ambiguous"
        Write-Info ("available: " + ($names -join ", "))
        Write-Info "pass -Interface NAME or -Interface INDEX"
        Write-Timeline "capture.arm_failed" ([ordered]@{ reason = "interface_not_found"; preferred = $Interface; available = @($names) })
        return $false
    }
    $effectiveFilter = Resolve-CaptureFilter $Filter
    if (-not (Test-Path -LiteralPath $ConfigDir)) {
        New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    }
    $self = $PSCommandPath
    $agentArgs = @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $self,
        "-Action", "agent",
        "-Interface", [string]$iface.Index,
        "-Filter", $effectiveFilter,
        "-PostSec", [string]$PostSec,
        "-PreFileKb", [string]$PreFileKb,
        "-RingFiles", [string]$RingFiles,
        "-RingSeconds", [string]$RingSeconds,
        "-SnapLen", [string]$SnapLen,
        "-ConfigDir", $ConfigDir,
        "-DumpcapPath", $dumpcap
    )
    $agentLine = ConvertTo-ArgString $agentArgs
    try {
        $inner = "powershell.exe " + $agentLine + " > " + (ConvertTo-ArgString @($LogFile)) + " 2> " + (ConvertTo-ArgString @($ErrFile))
        $cmdExe = Join-Path $env:SystemRoot "System32\cmd.exe"
        [void](Start-DetachedProcess $cmdExe ("/d /s /c `"" + $inner + "`""))
    } catch {
        Write-Bad ("could not start capture agent: " + $_.Exception.Message)
        Write-Timeline "capture.arm_failed" ([ordered]@{ reason = "start_failed"; error = [string]$_.Exception.Message })
        return $false
    }
    $deadline = (Get-Date).AddSeconds(8)
    $armedState = $null
    $agentPid = 0
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $armedState = Read-CaptureState
        $statePid = 0
        if ($armedState -and $armedState.agentPid) {
            try { $statePid = [int]$armedState.agentPid } catch { $statePid = 0 }
        }
        if ($statePid -gt 0 -and [string]$armedState.status -eq "armed" -and (Get-CaptureAgentProcess $armedState)) {
            $agentPid = $statePid
            break
        }
    }
    if ($agentPid -le 0 -and $armedState -and $armedState.agentPid) {
        try { $agentPid = [int]$armedState.agentPid } catch { $agentPid = 0 }
    }
    if ($armedState -and [string]$armedState.status -eq "armed" -and $agentPid -gt 0 -and (Get-CaptureAgentProcess $armedState)) {
        $dumpProc = Get-DumpcapProcess $armedState
        if ($dumpProc) {
            Write-Ok ("armed (agent pid " + $agentPid + ", dumpcap pid " + $armedState.dumpcapPid + ")")
            Write-Info ("interface: " + [string]$armedState.interfaceIndex + " " + [string]$armedState.interfaceName)
            Write-Info ("filter   : " + [string]$armedState.filter)
            Write-Info ("ring     : last " + [string]$armedState.ringFiles + " files x " + [string]$armedState.ringSeconds + "s / " + [string]$armedState.preFileKb + " KB")
            Write-Info ("post     : " + [string]$armedState.postSec + "s after the next limit.detected event")
            Write-Info ("saved to : " + $CaptureDir)
            Write-Info "capture status to inspect; capture stop to disarm; re-arm after an incident"
            return $true
        }
    }
    if ($agentPid -gt 0) {
        $agentCheck = Get-CaptureAgentProcess $armedState
        if ($agentCheck) { Stop-ProcessTree -TargetPid $agentPid }
    }
    $logText = (Read-TextFile $LogFile).Trim()
    $errText = (Read-TextFile $ErrFile).Trim()
    Write-Bad "capture agent did not arm"
    if ($logText) { Write-Info ("log: " + ($logText -replace "\s+", " ")) }
    if ($errText) { Write-Info ("err: " + ($errText -replace "\s+", " ")) }
    Start-Sleep -Milliseconds 300
    $lateState = Read-CaptureState
    if (-not $lateState) { Clear-StaleCaptureState }
    return $false
}

if ($env:OPENCODE_UNLIMITED_CAPTURE_LIB_ONLY -eq "1") { return }

$ok = $true
switch ($Action) {
    "arm" { if (-not (Invoke-CaptureArm)) { $ok = $false } }
    "status" { Show-CaptureStatus }
    "stop" { if (-not (Stop-CaptureArm)) { $ok = $false } }
    "list" { Show-CaptureList }
    "agent" { if (-not (Invoke-CaptureAgent)) { $ok = $false } }
    "help" { Show-CaptureHelp }
    "-h" { Show-CaptureHelp }
    "--help" { Show-CaptureHelp }
    default {
        Write-Bad ("unknown capture action: " + $Action)
        Show-CaptureHelp
        $ok = $false
    }
}
if (-not $ok) { exit 1 }
exit 0






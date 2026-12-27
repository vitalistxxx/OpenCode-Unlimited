#requires -version 5.1
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = "help",

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Rest
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:UserHome = [Environment]::GetFolderPath("UserProfile")
if (-not $script:UserHome) { $script:UserHome = $env:USERPROFILE }
$script:ConfigDir = if ($env:OPENCODE_UNLIMITED_CONFIG_DIR) { [System.IO.Path]::GetFullPath([string]$env:OPENCODE_UNLIMITED_CONFIG_DIR) } else { Join-Path $script:UserHome ".config\opencode" }
$script:DataDir = if ($env:OPENCODE_UNLIMITED_DATA_DIR) { [System.IO.Path]::GetFullPath([string]$env:OPENCODE_UNLIMITED_DATA_DIR) } else { Join-Path $script:UserHome ".local\share\opencode" }
$script:WatchPidFile = Join-Path $script:ConfigDir "unlimited-watch.pid"
$script:WatchLogFile = Join-Path $script:ConfigDir "unlimited-watch.log"
$script:TimelineFile = Join-Path $script:ConfigDir "unlimited-timeline.jsonl"
$script:TimelinePrevFile = $script:TimelineFile + ".prev"
$script:TimelineMaxBytes = 4 * 1024 * 1024
$script:AutoTaskName = "OpenCodeUnlimitedWatch"
$script:StartupDir = [Environment]::GetFolderPath("Startup")
if (-not $script:StartupDir) { $script:StartupDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup" }
$script:AutoStartFile = Join-Path $script:StartupDir "OpenCodeUnlimitedWatch.vbs"
$script:VpnStateFile = Join-Path $script:ConfigDir "unlimited-vpn.json"
$script:TraceUrl = if ($env:OPENCODE_UNLIMITED_TRACE_URL) { [string]$env:OPENCODE_UNLIMITED_TRACE_URL } else { "https://cloudflare.com/cdn-cgi/trace" }
$script:ArmanApi = if ($env:OPENCODE_UNLIMITED_ARMAN_API) { ([string]$env:OPENCODE_UNLIMITED_ARMAN_API).TrimEnd("/") } else { "http://127.0.0.1:10820" }
$script:ToolVersion = "2.0.0"
$script:CommandExit = 0

$script:ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$script:Root = Split-Path -Parent $script:ScriptDir
if (-not (Test-Path (Join-Path $script:Root "lib\log-watch.js"))) { $script:Root = $script:ScriptDir }

function Write-Step([string]$Text) { Write-Host $Text }
function Write-Ok([string]$Text) { Write-Host "  [+] $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "  [!] $Text" -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host "  [x] $Text" -ForegroundColor Red }
function Write-Info([string]$Text) { Write-Host "      $Text" -ForegroundColor DarkGray }

function Write-TextFile([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-TextFile([string]$Path) {
    if (-not (Test-Path $Path)) { return $null }
    return [System.IO.File]::ReadAllText($Path)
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
        $dir = Split-Path -Parent $script:TimelineFile
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $mutex = $null
        $locked = $false
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            $mutex = New-Object System.Threading.Mutex($false, "Local\OpenCodeUnlimitedTimeline")
            try { $locked = $mutex.WaitOne(500) }
            catch [System.Threading.AbandonedMutexException] { $locked = $true }
            catch { $locked = $false }
        }
        try {
            if ((Test-Path $script:TimelineFile) -and ((Get-Item $script:TimelineFile).Length -ge $script:TimelineMaxBytes)) {
                Move-Item -LiteralPath $script:TimelineFile -Destination $script:TimelinePrevFile -Force -ErrorAction SilentlyContinue
            }
            for ($try = 0; $try -lt 3; $try++) {
                try {
                    [System.IO.File]::AppendAllText($script:TimelineFile, $line, $utf8)
                    break
                } catch {
                    if ($try -ge 2) { throw }
                    Start-Sleep -Milliseconds 40
                }
            }
        } finally {
            if ($locked) { try { $mutex.ReleaseMutex() } catch { } }
            if ($mutex) { try { $mutex.Dispose() } catch { } }
        }
    } catch { }
}

function Get-Json([string]$Path) {
    $raw = Read-TextFile $Path
    if (-not $raw) { return $null }
    try { return ($raw -replace "^\uFEFF", "" | ConvertFrom-Json) } catch { return $null }
}

function Resolve-OpenCode {
    if ($env:OPENCODE_UNLIMITED_OPENCODE) {
        $override = [string]$env:OPENCODE_UNLIMITED_OPENCODE
        if ($override.Trim()) { return $override }
    }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:APPDATA "npm\opencode.cmd"),
        (Join-Path $env:APPDATA "npm\opencode.exe"),
        (Join-Path $env:LOCALAPPDATA "Programs\opencode\opencode.exe"),
        (Join-Path $script:UserHome ".opencode\bin\opencode.exe"),
        (Join-Path $script:UserHome ".bun\bin\opencode.exe"),
        (Join-Path $script:UserHome "scoop\shims\opencode.exe"),
        "C:\ProgramData\chocolatey\bin\opencode.exe",
        "C:\Program Files\opencode\opencode.exe"
    )
    foreach ($path in $candidates) { if (Test-Path $path) { return $path } }
    return "opencode"
}

function Get-Curl {
    $cmd = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ""
}

function Invoke-Curl([string[]]$CurlArgs) {
    $curl = Get-Curl
    if (-not $curl) { return $null }
    $raw = & $curl @CurlArgs 2>$null
    if ($null -eq $raw) { return "" }
    return ($raw -join "`n")
}

function Invoke-WebRequestRaw([string]$Method, [string]$Url, [string]$Body, [string]$ProxyUrl) {
    try {
        $request = [System.Net.WebRequest]::Create($Url)
        $request.Method = $Method
        $request.Timeout = 20000
        $request.UserAgent = "opencode-unlimited/" + $script:ToolVersion
        if ($ProxyUrl -and $ProxyUrl -match "^(https?|socks5h?)://") {
            $request.Proxy = New-Object System.Net.WebProxy($ProxyUrl)
        }
        if ($Body) {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
            $request.ContentType = "application/json"
            $request.ContentLength = $bytes.Length
            $stream = $request.GetRequestStream()
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Dispose()
        }
        $response = $request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $status = [int]$response.StatusCode
        $response.Dispose()
        return [pscustomobject]@{ Status = $status; Body = $text }
    } catch [System.Net.WebException] {
        $response = $_.Exception.Response
        if ($null -eq $response) {
            return [pscustomobject]@{ Status = 0; Body = $_.Exception.Message }
        }
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $status = [int]$response.StatusCode
        $response.Dispose()
        return [pscustomobject]@{ Status = $status; Body = $text }
    } catch {
        return [pscustomobject]@{ Status = 0; Body = $_.Exception.Message }
    }
}

function Get-EgressTrace([string]$ProxyUrl, [switch]$Force, [int]$TimeoutSec = 8, [switch]$NoFallback) {
    $text = ""
    $elapsed = 0
    $curl = Get-Curl
    if ($curl) {
        $connect = [Math]::Max(2, [Math]::Min(5, $TimeoutSec - 1))
        $curlArgs = @("-s", "--connect-timeout", [string]$connect, "--max-time", [string]$TimeoutSec)
        if ($ProxyUrl) { $curlArgs += @("--proxy", $ProxyUrl) }
        $curlArgs += $script:TraceUrl
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $text = Invoke-Curl $curlArgs
        $watch.Stop()
        $elapsed = [int]$watch.ElapsedMilliseconds
    }
    if ((-not $text -or $text -notmatch "ip=") -and -not $NoFallback) {
        $result = Invoke-WebRequestRaw "GET" $script:TraceUrl $null $ProxyUrl
        if ($result.Status -eq 200) { $text = $result.Body }
    }
    $ip = ""
    $country = ""
    $warp = ""
    $colo = ""
    if ($text) {
        foreach ($line in ($text -split "`n")) {
            $clean = $line.Trim()
            if ($clean -match "^ip=(.+)$") { $ip = $Matches[1].Trim() }
            elseif ($clean -match "^loc=(.+)$") { $country = $Matches[1].Trim() }
            elseif ($clean -match "^warp=(.+)$") { $warp = $Matches[1].Trim() }
            elseif ($clean -match "^colo=(.+)$") { $colo = $Matches[1].Trim() }
        }
    }
    return [pscustomobject]@{
        Ip      = $ip
        Country = $country
        Warp    = $warp
        Colo    = $colo
        At      = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        Cached  = $false
        Ms      = $elapsed
    }
}

function Invoke-Native([string]$File, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = (& $File @Arguments 2>&1 | Out-String)
        return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $out }
    } catch {
        return [pscustomobject]@{ Code = -1; Text = $_.Exception.Message }
    } finally {
        $ErrorActionPreference = $previous
    }
}

function Invoke-NodeHelper([string]$Helper, [string[]]$HelperArgs) {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return "" }
    $previous = $env:NODE_NO_WARNINGS
    $env:NODE_NO_WARNINGS = "1"
    try {
        return (& $node.Source $Helper @HelperArgs 2>$null | Out-String)
    } catch {
        return ""
    } finally {
        if ($null -eq $previous) { Remove-Item Env:\NODE_NO_WARNINGS -ErrorAction SilentlyContinue }
        else { $env:NODE_NO_WARNINGS = $previous }
    }
}

function Set-ServiceEnv([string]$Name, [string]$Value) {
    $oc = Resolve-OpenCode
    try {
        if ([string]::IsNullOrEmpty($Value)) {
            & $oc service unset env $Name 2>$null | Out-Null
        } else {
            & $oc service set env $Name $Value 2>$null | Out-Null
        }
    } catch { }
}

function Get-OpenCodeServiceRuntime {
    $oc = Resolve-OpenCode
    $raw = ""
    try { $raw = (& $oc api get /api/info 2>$null | Out-String) } catch { return $null }
    if (-not $raw) { return $null }
    $start = $raw.IndexOf("{")
    if ($start -lt 0) { return $null }
    try {
        $data = $raw.Substring($start) | ConvertFrom-Json
        if (-not $data -or -not $data.pid) { return $null }
        $urls = @($data.urls | Where-Object { $_ })
        return [pscustomobject]@{
            Pid     = [int]$data.pid
            Version = [string]$data.version
            Url     = if ($urls.Count -gt 0) { [string]$urls[0] } else { "" }
            Raw     = $data
        }
    } catch {
        return $null
    }
}

function Restart-Service {
    param([int]$WaitSec = 25)
    $started = Get-Date
    $oc = Resolve-OpenCode
    $before = Get-OpenCodeServiceRuntime
    if (-not $before) {
        Start-Sleep -Milliseconds 400
        $before = Get-OpenCodeServiceRuntime
    }
    $beforePid = if ($before) { [int]$before.Pid } else { 0 }
    Write-Timeline "service.restart.begin" ([ordered]@{
        previousPid = $beforePid
        previousVersion = if ($before) { [string]$before.Version } else { "" }
        previousUrl = if ($before) { [string]$before.Url } else { "" }
        waitSec = $WaitSec
    })
    Write-Info "restarting background service"
    $cmdCode = 0
    try {
        & $oc service restart 2>$null | Out-Null
        if ($null -ne $LASTEXITCODE) { $cmdCode = [int]$LASTEXITCODE }
    } catch {
        $cmdCode = -1
    }
    $deadline = (Get-Date).AddSeconds($WaitSec)
    $lastPid = $beforePid
    do {
        if ($cmdCode -eq -1) { break }
        Start-Sleep -Milliseconds 600
        $now = Get-OpenCodeServiceRuntime
        if ($now) { $lastPid = [int]$now.Pid }
        if ($now -and ($beforePid -eq 0 -or [int]$now.Pid -ne $beforePid)) {
            $moved = if ($beforePid -gt 0) { [string]$beforePid + " -> " + [string]$now.Pid } else { "started pid " + [string]$now.Pid }
            Write-Ok ("opencode service ready (" + $moved + ")")
            $result = [pscustomobject]@{
                PreviousPid = $beforePid
                Pid         = [int]$now.Pid
                Version     = [string]$now.Version
                Url         = [string]$now.Url
                Changed     = ($beforePid -gt 0 -and [int]$now.Pid -ne $beforePid)
            }
            Write-Timeline "service.restart.ok" ([ordered]@{
                previousPid = $beforePid
                pid = [int]$now.Pid
                version = [string]$now.Version
                url = [string]$now.Url
                changed = $result.Changed
                elapsedMs = [int]((Get-Date) - $started).TotalMilliseconds
            })
            return $result
        }
    } while ((Get-Date) -lt $deadline)
    $reason = "timeout"
    if ($cmdCode -eq -1) { $reason = "exception" }
    elseif ($cmdCode -ne 0) { $reason = "exit_" + [string]$cmdCode }
    Write-Timeline "service.restart.failed" ([ordered]@{
        reason = $reason
        commandExit = $cmdCode
        previousPid = $beforePid
        lastPid = $lastPid
        elapsedMs = [int]((Get-Date) - $started).TotalMilliseconds
    })
    if ($cmdCode -eq -1) { Write-Warn2 "service restart failed" }
    elseif ($cmdCode -ne 0) { Write-Warn2 ("service restart failed (exit " + [string]$cmdCode + ")") }
    else { Write-Warn2 ("opencode service did not report a new process within " + $WaitSec + "s") }
    return $null
}

function Get-ServiceProxyEnvNames {
    # service.json can carry both NO_PROXY and no_proxy keys (written by older
    # versions); ConvertFrom-Json rejects duplicate keys, so scan the raw text.
    $raw = Read-TextFile (Join-Path $script:ConfigDir "service.json")
    if (-not $raw) { return @() }
    $found = @()
    foreach ($name in @("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy")) {
        $match = [regex]::Match($raw, '"' + [regex]::Escape($name) + '"\s*:\s*"([^"]*)"')
        if ($match.Success -and $match.Groups[1].Value) { $found += $name }
    }
    return $found
}

function Test-ServiceProxyEnv {
    return @(Get-ServiceProxyEnvNames).Count -gt 0
}

function Clear-ServiceProxyEnv {
    $names = @(Get-ServiceProxyEnvNames)
    if (-not $names.Count) { return $false }
    foreach ($name in $names) {
        Set-ServiceEnv $name ""
    }
    return (-not (Test-ServiceProxyEnv))
}

# ---------------------------------------------------------------- Arman VPN

function Get-ArmanDataDir {
    if ($env:OPENCODE_UNLIMITED_ARMAN_DIR) {
        $candidate = [string]$env:OPENCODE_UNLIMITED_ARMAN_DIR
        if (Test-Path (Join-Path $candidate "local-api.token")) { return $candidate }
    }
    $known = @()
    if ($env:LOCALAPPDATA) { $known += (Join-Path $env:LOCALAPPDATA "Programs\Arman VPN\user-data") }
    if ($env:APPDATA) { $known += (Join-Path $env:APPDATA "Arman VPN\user-data") }
    foreach ($dir in $known) {
        if ($dir -and (Test-Path (Join-Path $dir "local-api.token"))) { return $dir }
    }
    try {
        $proc = Get-CimInstance Win32_Process -Filter "Name = 'arman-vpn-core.exe'" -ErrorAction Stop | Select-Object -First 1
        if ($proc -and $proc.CommandLine -match '-data-dir\s+"([^"]+)"') {
            $dir = $Matches[1]
            if (Test-Path (Join-Path $dir "local-api.token")) { return $dir }
        }
    } catch { }
    foreach ($dir in $known) { if ($dir -and (Test-Path $dir)) { return $dir } }
    return ($known | Select-Object -First 1)
}

function Get-ArmanToken {
    $dir = Get-ArmanDataDir
    if (-not $dir) { return "" }
    $raw = Read-TextFile (Join-Path $dir "local-api.token")
    if (-not $raw) { return "" }
    return $raw.Trim()
}

function Invoke-ArmanRequest([string]$Method, [string]$Path, $Body, [int]$TimeoutSec = 8) {
    $url = $script:ArmanApi + $Path
    $token = Get-ArmanToken
    $headers = @{}
    if ($token) { $headers["Authorization"] = "Bearer " + $token }
    $params = @{
        Uri             = $url
        Method          = $Method
        Headers         = $headers
        TimeoutSec      = $TimeoutSec
        UseBasicParsing = $true
        ErrorAction     = "Stop"
    }
    if ($null -ne $Body) {
        $params["ContentType"] = "application/json"
        $params["Body"] = ($Body | ConvertTo-Json -Compress -Depth 5)
    }
    try {
        $resp = Invoke-WebRequest @params
        $data = $null
        if ($resp.Content) {
            try { $data = $resp.Content | ConvertFrom-Json } catch { $data = $resp.Content }
        }
        return [pscustomobject]@{ Ok = $true; Status = [int]$resp.StatusCode; Data = $data; Error = "" }
    } catch {
        $status = 0
        $body = ""
        $resp = $null
        try { $resp = $_.Exception.Response } catch { }
        if ($resp) {
            try { $status = [int]$resp.StatusCode } catch { }
            try {
                $stream = $resp.GetResponseStream()
                if ($stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    $body = $reader.ReadToEnd()
                    $reader.Dispose()
                }
            } catch { }
        }
        if (-not $body) { $body = [string]$_.Exception.Message }
        if ($body.Length -gt 200) { $body = $body.Substring(0, 200) }
        return [pscustomobject]@{ Ok = $false; Status = $status; Data = $null; Error = $body }
    }
}

function Get-ArmanStatus {
    $res = Invoke-ArmanRequest "GET" "/api/status" $null 5
    if ($res.Ok -and $res.Data -and $res.Data.state) { return $res.Data }
    return $null
}

function Test-ArmanTunActive {
    $status = Get-ArmanStatus
    if (-not $status) { return $null }
    if ([string]$status.state.phase -ne "running") { return $null }
    $sys = if ($status.system_proxy) { [string]$status.system_proxy } else { "" }
    $tun = if ($status.tun -and $status.tun.state) { [string]$status.tun.state } else { "" }
    if ($sys -eq "tun" -or $tun -eq "on") { return $status }
    return $null
}

function Get-ArmanExe {
    $candidates = @()
    if ($env:OPENCODE_UNLIMITED_ARMAN_EXE) { $candidates += [string]$env:OPENCODE_UNLIMITED_ARMAN_EXE }
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA "Programs\Arman VPN\arman-vpn.exe") }
    if ($env:APPDATA) { $candidates += (Join-Path $env:APPDATA "Arman VPN\arman-vpn.exe") }
    foreach ($path in $candidates) {
        if ($path -and (Test-Path $path)) { return $path }
    }
    try {
        $proc = Get-Process -Name "arman-vpn" -ErrorAction Stop | Select-Object -First 1
        if ($proc -and $proc.Path -and (Test-Path $proc.Path)) { return [string]$proc.Path }
    } catch { }
    return ""
}

function Wait-ArmanStatus([int]$Seconds = 30) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $status = Get-ArmanStatus
        if ($status) { return $status }
        if ((Get-Date) -ge $deadline) { break }
        Start-Sleep -Milliseconds 700
    } while ($true)
    return $null
}

function Start-ArmanClient([int]$WaitSeconds = 30) {
    $status = Wait-ArmanStatus 5
    if ($status) { return $status }
    $exe = Get-ArmanExe
    if (-not $exe) { return $null }
    Write-Info "starting Arman VPN client"
    try {
        Start-Process -FilePath $exe -ArgumentList "--autostart" | Out-Null
    } catch {
        try { Start-Process -FilePath $exe | Out-Null } catch { return $null }
    }
    return Wait-ArmanStatus $WaitSeconds
}

function Enable-ArmanTun([int]$StartWaitSec = 30, [int]$PowerWaitSec = 30) {
    $status = Get-ArmanStatus
    if (-not $status) {
        $status = Start-ArmanClient $StartWaitSec
        if (-not $status) { return $null }
    }
    $active = Test-ArmanTunActive
    if ($active) { return $active }
    $phase = if ($status.state -and $status.state.phase) { [string]$status.state.phase } else { "unknown" }
    if ($phase -ne "running") {
        Write-Info ("arman    : phase " + $phase + ", turning the proxy on")
        $on = Invoke-ArmanRequest "POST" "/api/power" @{ on = $true } 10
        if (-not $on.Ok) { Write-Warn2 ("Arman power on failed: " + $on.Error) }
    }
    $deadline = (Get-Date).AddSeconds($PowerWaitSec)
    do {
        Start-Sleep -Milliseconds 700
        $active = Test-ArmanTunActive
        if ($active) { return $active }
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Get-ArmanLocations {
    $res = Invoke-ArmanRequest "GET" "/api/locations" $null 8
    if ($res.Ok -and $res.Data -and $res.Data.locations) { return $res.Data }
    return $null
}

function Update-ArmanLocations([switch]$RefreshPing, [int]$MaxAgeSeconds = 300) {
    $loc = Get-ArmanLocations
    if (-not $loc) { return $null }
    $needPing = [bool]$RefreshPing
    if (-not $needPing) {
        $stale = $true
        if ($loc.pinged_at) {
            try {
                $when = [DateTimeOffset]::Parse([string]$loc.pinged_at).ToUniversalTime()
                $age = ([DateTimeOffset]::UtcNow - $when).TotalSeconds
                if ($age -ge 0 -and $age -le $MaxAgeSeconds) { $stale = $false }
            } catch { $stale = $true }
        }
        if ($stale) { $needPing = $true }
        $missing = @($loc.locations | Where-Object { ([string]$_.code) -match '^[A-Z]{2}$' -and (Get-ArmanPingValue $_) -le 0 })
        if ($missing.Count -gt 0) { $needPing = $true }
    }
    if ($needPing) {
        $codes = @($loc.locations | ForEach-Object { [string]$_.code } | Where-Object { $_ })
        if ($codes.Count -gt 0) {
            $res = Invoke-ArmanRequest "POST" "/api/locations/ping" @{ codes = $codes } 30
            if ($res.Ok) {
                $fresh = Get-ArmanLocations
                if ($fresh) { $loc = $fresh }
            } else {
                Write-Info ("arman ping refresh failed: " + $res.Error)
            }
        }
    }
    return $loc
}

function Get-ArmanPingValue($Item) {
    if (-not $Item -or $null -eq $Item.ping_ms) { return 0 }
    try { return [int]$Item.ping_ms } catch { return 0 }
}

function Get-ArmanRankedLocations($LocationData) {
    if (-not $LocationData -or -not $LocationData.locations) { return @() }
    $items = @($LocationData.locations | Where-Object { ([string]$_.code) -match '^[A-Z]{2}$' })
    if (-not $items.Count) { return @() }
    return @($items | Sort-Object @{ Expression = { $p = Get-ArmanPingValue $_; if ($p -le 0) { 99999 } else { $p } } }, @{ Expression = { [string]$_.code } })
}

function Get-VpnState {
    $saved = Get-Json $script:VpnStateFile
    $state = [ordered]@{
        lastCode   = ""
        lastName   = ""
        lastIp     = ""
        lastExitV4 = ""
        lastExitV6 = ""
        lastAt     = ""
        gate       = @()
    }
    if ($saved) {
        foreach ($name in @("lastCode", "lastName", "lastIp", "lastExitV4", "lastExitV6", "lastAt")) {
            $prop = $saved.PSObject.Properties[$name]
            if ($prop -and $null -ne $prop.Value) { $state[$name] = [string]$prop.Value }
        }
        if ($saved.gate) {
            $gate = @()
            foreach ($item in @($saved.gate)) {
                $stamp = [long]0
                if ([long]::TryParse([string]$item, [ref]$stamp) -and $stamp -gt 0) { $gate += $stamp }
            }
            $state.gate = $gate
        }
    }
    return [pscustomobject]$state
}

function Save-VpnState($State) {
    $payload = [ordered]@{
        lastCode   = [string]$State.lastCode
        lastName   = [string]$State.lastName
        lastIp     = [string]$State.lastIp
        lastExitV4 = [string]$State.lastExitV4
        lastExitV6 = [string]$State.lastExitV6
        lastAt     = [string]$State.lastAt
        gate       = @($State.gate | ForEach-Object { [long]$_ } | Sort-Object)
    }
    Write-TextFile $script:VpnStateFile ($payload | ConvertTo-Json -Depth 5)
}

function Test-VpnRotateGate([int]$Max = 20, [int]$WindowSeconds = 1800) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $state = Get-VpnState
    $keep = @()
    foreach ($stamp in @($state.gate)) {
        $t = [long]$stamp
        if ($t -le $now -and ($now - $t) -lt $WindowSeconds) { $keep += $t }
    }
    if ($keep.Count -ge $Max) { return $false }
    $keep += $now
    $state.gate = @($keep)
    Save-VpnState $state
    return $true
}

function Select-NextArmanLocation($Ranked, [string]$CurrentCode, $State, [string[]]$Exclude) {
    $list = @($Ranked)
    if ($list.Count -eq 0) { return $null }
    $blocked = @()
    if ($CurrentCode) { $blocked += $CurrentCode }
    if ($Exclude) { $blocked += @($Exclude) }
    $startAt = 0
    $lastCode = if ($State -and $State.lastCode) { [string]$State.lastCode } else { "" }
    if ($lastCode -and $lastCode -eq $CurrentCode) {
        for ($i = 0; $i -lt $list.Count; $i++) {
            if ([string]$list[$i].code -eq $lastCode) { $startAt = ($i + 1) % $list.Count; break }
        }
    }
    for ($step = 0; $step -lt $list.Count; $step++) {
        $item = $list[($startAt + $step) % $list.Count]
        if ($blocked -notcontains [string]$item.code) { return $item }
    }
    return $null
}

function Wait-ArmanSwitch([string]$Code, [string]$BeforeV4, [string]$BeforeV6, [int]$TimeoutSec = 30) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        Start-Sleep -Milliseconds 500
        $status = Test-ArmanTunActive
        if ($status) {
            $sel = [string]$status.selection
            $v4 = if ($status.exit) { [string]$status.exit.ipv4 } else { "" }
            $v6 = if ($status.exit) { [string]$status.exit.ipv6 } else { "" }
            $moved = $false
            if ($BeforeV4 -and $v4 -and $v4 -ne $BeforeV4) { $moved = $true }
            elseif (-not $BeforeV4 -and $v4) { $moved = $true }
            elseif ($BeforeV6 -and $v6 -and $v6 -ne $BeforeV6) { $moved = $true }
            if ($sel -eq $Code -and $moved) { return $status }
        }
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Invoke-VpnRotate([switch]$RefreshPing, [switch]$NoRefresh, [int]$MaxTries = 3, [int]$TimeoutSec = 30) {
    $status = Test-ArmanTunActive
    if (-not $status) {
        Write-Timeline "vpn.rotate.failed" ([ordered]@{ reason = "tun_not_active"; maxTries = $MaxTries })
        Write-Warn2 "Arman VPN TUN is not active (open the client and turn the proxy on)"
        return $null
    }
    $current = [string]$status.selection
    $beforeV4 = if ($status.exit) { [string]$status.exit.ipv4 } else { "" }
    $beforeV6 = if ($status.exit) { [string]$status.exit.ipv6 } else { "" }
    $shown = if ($beforeV4) { $beforeV4 } elseif ($beforeV6) { $beforeV6 } else { "unknown" }
    Write-Timeline "vpn.rotate.begin" ([ordered]@{
        current = $current
        exitV4 = $beforeV4
        exitV6 = $beforeV6
        refreshPing = [bool]$RefreshPing
        noRefresh = [bool]$NoRefresh
        maxTries = $MaxTries
    })
    Write-Info ("arman   : " + $current + "  exit " + $shown)
    if ($RefreshPing) { Write-Info "ping    : testing every location with Arman" }
    $loc = Update-ArmanLocations -RefreshPing:$RefreshPing
    if (-not $loc) {
        Write-Timeline "vpn.rotate.failed" ([ordered]@{ reason = "locations_unreadable"; current = $current })
        Write-Warn2 "Arman locations unreadable"
        return $null
    }
    $ranked = @(Get-ArmanRankedLocations $loc)
    if ($ranked.Count -lt 2) {
        Write-Timeline "vpn.rotate.failed" ([ordered]@{ reason = "not_enough_locations"; current = $current; count = $ranked.Count })
        Write-Warn2 ("not enough Arman locations to rotate (" + $ranked.Count + ")")
        return $null
    }
    if ($RefreshPing) {
        Write-Info ("ping    : fastest " + [string]$ranked[0].code + " " + (Get-ArmanPingValue $ranked[0]) + " ms")
    }
    $state = Get-VpnState
    $exclude = @()
    for ($attempt = 1; $attempt -le $MaxTries; $attempt++) {
        $pick = Select-NextArmanLocation $ranked $current $state $exclude
        if (-not $pick) { break }
        $code = [string]$pick.code
        $exclude += $code
        $ping = Get-ArmanPingValue $pick
        Write-Info ("switch  : " + $current + " -> " + $code + "  " + [string]$pick.name + "  [" + $ping + " ms]")
        Write-Timeline "vpn.switch.request" ([ordered]@{
            attempt = $attempt
            from = $current
            to = $code
            name = [string]$pick.name
            pingMs = $ping
        })
        $res = Invoke-ArmanRequest "POST" "/api/location" @{ country = $code } 10
        if (-not $res.Ok) {
            Write-Timeline "vpn.switch.refused" ([ordered]@{ attempt = $attempt; code = $code; error = [string]$res.Error })
            Write-Warn2 ("Arman refused the location: " + $res.Error)
            continue
        }
        $after = Wait-ArmanSwitch $code $beforeV4 $beforeV6 $TimeoutSec
        if (-not $after) {
            Write-Timeline "vpn.switch.timeout" ([ordered]@{ attempt = $attempt; code = $code; timeoutSec = $TimeoutSec })
            Write-Warn2 ("switch to " + $code + " did not come up in " + $TimeoutSec + "s")
            $alive = Test-ArmanTunActive
            if ($alive) {
                if ($alive.exit) {
                    $beforeV4 = [string]$alive.exit.ipv4
                    $beforeV6 = [string]$alive.exit.ipv6
                }
                $current = [string]$alive.selection
            }
            continue
        }
        $newV4 = if ($after.exit) { [string]$after.exit.ipv4 } else { "" }
        $newV6 = if ($after.exit) { [string]$after.exit.ipv6 } else { "" }
        $trace = $null
        for ($probe = 0; $probe -lt 3; $probe++) {
            $trace = Get-EgressTrace "" -Force -TimeoutSec 8
            if ($trace -and $trace.Ip) { break }
            Start-Sleep -Milliseconds 700
        }
        $traceIp = if ($trace -and $trace.Ip) { [string]$trace.Ip } else { "" }
        if (-not $traceIp) {
            Write-Timeline "vpn.trace_missing" ([ordered]@{ code = $code; stage = "after_switch"; exitV4 = $newV4; exitV6 = $newV6 })
            Write-Warn2 "Arman reports a new exit, but the trace probe has not answered yet"
        }
        $state.lastCode = $code
        $state.lastName = [string]$pick.name
        $state.lastIp = if ($traceIp) { $traceIp } elseif ($newV4) { $newV4 } else { $newV6 }
        $state.lastExitV4 = $newV4
        $state.lastExitV6 = $newV6
        $state.lastAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        Save-VpnState $state
        $refresh = $null
        $postIp = ""
        if (-not $NoRefresh) {
            $refresh = Restart-Service
            if ($refresh) {
                $stillOn = Test-ArmanTunActive
                if (-not $stillOn) {
                    Write-Timeline "vpn.post_restart_failed" ([ordered]@{ reason = "tun_not_active"; code = $code })
                    Write-Warn2 "Arman TUN is no longer active after the OpenCode service restart"
                    $refresh = $null
                } else {
                    $postTrace = Get-EgressTrace "" -Force -TimeoutSec 8
                    if ($postTrace -and $postTrace.Ip) {
                        $postIp = [string]$postTrace.Ip
                        if ($postIp -ne $state.lastIp) {
                            Write-Timeline "vpn.route_changed" ([ordered]@{ before = [string]$state.lastIp; after = $postIp })
                            Write-Warn2 ("route changed during service restart: " + $state.lastIp + " -> " + $postIp)
                            $state.lastIp = $postIp
                            Save-VpnState $state
                        }
                    } else {
                        Write-Timeline "vpn.post_restart_failed" ([ordered]@{ reason = "trace_no_answer"; code = $code })
                        Write-Warn2 "trace probe after the service restart did not answer"
                    }
                }
            }
        }
        $result = [pscustomobject]@{
            Code               = $code
            Name               = [string]$pick.name
            PingMs             = $ping
            PreviousCode       = $current
            BeforeV4           = $beforeV4
            BeforeV6           = $beforeV6
            ExitV4             = $newV4
            ExitV6             = $newV6
            TraceIp            = $traceIp
            TraceCountry       = if ($trace -and $trace.Country) { [string]$trace.Country } else { "" }
            PostRefreshIp      = $postIp
            ServiceRefreshed   = [bool]$refresh
            ServiceBeforePid   = if ($refresh) { [int]$refresh.PreviousPid } else { 0 }
            ServicePid         = if ($refresh) { [int]$refresh.Pid } else { 0 }
            Attempts           = $attempt
            At                 = $state.lastAt
        }
        Write-Timeline "vpn.rotate.ok" $result
        return $result
    }
    Write-Timeline "vpn.rotate.failed" ([ordered]@{ reason = "no_location_accepted"; current = $current; maxTries = $MaxTries })
    Write-Warn2 "Arman rotation: no location accepted the switch"
    return $null
}

function Show-ArmanLocations([switch]$RefreshPing) {
    Write-Step "==> Arman VPN locations (ping order)"
    $loc = Update-ArmanLocations -RefreshPing:$RefreshPing
    if (-not $loc) {
        Write-Bad ("Arman VPN API is not answering at " + $script:ArmanApi)
        Write-Info "open the Arman VPN client first"
        return
    }
    $ranked = @(Get-ArmanRankedLocations $loc)
    if (-not $ranked.Count) {
        Write-Warn2 "no locations reported"
        return
    }
    $status = Get-ArmanStatus
    $current = if ($status -and $status.selection) { [string]$status.selection } else { "" }
    $state = Get-VpnState
    $next = Select-NextArmanLocation $ranked $current $state @()
    $nextCode = if ($next) { [string]$next.code } else { "" }
    $pingedAt = if ($loc.pinged_at) { [string]$loc.pinged_at } else { "unknown" }
    Write-Info ("pinged  : " + $pingedAt + "  (Arman measures from this machine)")
    foreach ($item in $ranked) {
        $code = [string]$item.code
        $mark = if ($code -eq $current) { "*" } elseif ($code -eq $nextCode) { ">" } else { " " }
        $ping = Get-ArmanPingValue $item
        Write-Info ($mark + " " + $code.PadRight(3) + " " + ([string]$item.name).PadRight(20) + " " + ([string]$ping).PadLeft(4) + " ms  " + [string]$item.server)
    }
    Write-Info "* current   > next by ping"
}

function Show-VpnStatus {
    Write-Step "==> Arman VPN"
    $status = Get-ArmanStatus
    $state = Get-VpnState
    $watchPid = Get-WatcherPid
    $watchUp = $watchPid -gt 0 -and (Get-Process -Id $watchPid -ErrorAction SilentlyContinue)
    if (-not $status) {
        Write-Warn2 ("API      : not reachable at " + $script:ArmanApi + " (is the Arman VPN client open?)")
    } else {
        $phase = [string]$status.state.phase
        $tunOn = ($status.tun -and [string]$status.tun.state -eq "on") -or ([string]$status.system_proxy -eq "tun")
        $sys = if ($status.system_proxy) { [string]$status.system_proxy } else { "?" }
        Write-Info ("state    : " + $phase + ", tun " + $(if ($tunOn) { "on" } else { "off" }) + ", system " + $sys)
        $sel = if ($status.selection) { [string]$status.selection } else { "" }
        $selName = if ($status.selection_name) { [string]$status.selection_name } else { "" }
        $upstream = if ($status.proxy -and $status.proxy.upstream) { [string]$status.proxy.upstream } else { "" }
        Write-Info ("location : " + $sel + " " + $selName + $(if ($upstream) { "  " + $upstream } else { "" }))
        if ($status.exit) {
            if ($status.exit.ipv4) { Write-Info ("exit v4  : " + [string]$status.exit.ipv4) }
            if ($status.exit.ipv6) { Write-Info ("exit v6  : " + [string]$status.exit.ipv6) }
        }
        $loc = Get-ArmanLocations
        $ranked = @(Get-ArmanRankedLocations $loc)
        if ($ranked.Count -gt 0) {
            $top = @($ranked | Select-Object -First 5 | ForEach-Object { [string]$_.code + " " + (Get-ArmanPingValue $_) + "ms" })
            Write-Info ("ping top : " + ($top -join "  "))
            $next = Select-NextArmanLocation $ranked $sel $state @()
            if ($next) { Write-Info ("next     : " + [string]$next.code + " " + [string]$next.name + "  [" + (Get-ArmanPingValue $next) + " ms]") }
        }
    }
    if ($state.lastCode) {
        Write-Info ("last move: " + $state.lastCode + " " + $state.lastName + " at " + $state.lastAt + $(if ($state.lastExitV4) { ", exit " + $state.lastExitV4 } else { "" }))
    }
    Write-Info ("watcher  : " + $(if ($watchUp) { "running (pid " + $watchPid + ")" } else { "stopped" }))
    Write-Info ("timeline : " + $script:TimelineFile)
    Write-Info ("autostart: " + (Get-AutoStartState))
    if (-not ($watchUp -and (Test-ArmanTunActive))) {
        Write-Info "start auto: opencode-unlimited vpn on"
    }
}

function Cmd-VpnOn {
    Write-Step "==> Arman VPN auto mode"
    $status = Enable-ArmanTun -StartWaitSec 45 -PowerWaitSec 45
    if (-not $status) {
        $api = Get-ArmanStatus
        if (-not $api) {
            Write-Bad ("Arman VPN is not answering at " + $script:ArmanApi)
            Write-Info "install/open Arman VPN once, set TUN mode, then rerun: opencode-unlimited vpn on"
        } else {
            Write-Bad "Arman VPN did not reach the running TUN state"
            Write-Info "make sure Arman is set to TUN mode, then rerun: opencode-unlimited vpn on"
        }
        $script:CommandExit = 1
        return
    }
    $code = [string]$status.selection
    $v4 = if ($status.exit) { [string]$status.exit.ipv4 } else { "" }
    $v6 = if ($status.exit) { [string]$status.exit.ipv6 } else { "" }
    $shown = if ($v4) { $v4 } elseif ($v6) { $v6 } else { "exit not reported yet" }
    Write-Ok ("Arman TUN on: " + $code + "  " + $shown)

    if (Test-ServiceProxyEnv) {
        if (Clear-ServiceProxyEnv) {
            Write-Info "opencode service proxy cleared; Arman TUN carries the traffic"
        } else {
            $script:CommandExit = 1
            Write-Warn2 "opencode service proxy env is still set; check: opencode service get"
        }
    } else {
        Write-Info "service proxy: direct (Arman TUN carries the traffic)"
    }
    $refresh = Restart-Service
    if ($refresh) {
        Write-Ok "opencode service now uses the active Arman exit"
    } else {
        Write-Warn2 "opencode service did not confirm a fresh process"
    }

    $loc = Update-ArmanLocations
    if ($loc) {
        $ranked = @(Get-ArmanRankedLocations $loc)
        if ($ranked.Count -gt 0) {
            $top = @($ranked | Select-Object -First 4 | ForEach-Object { [string]$_.code + " " + (Get-ArmanPingValue $_) + "ms" })
            Write-Info ("ping order: " + ($top -join "  "))
            $next = Select-NextArmanLocation $ranked $code (Get-VpnState) @()
            if ($next) { Write-Info ("on limit  : moves to " + [string]$next.code + " " + [string]$next.name + "  [" + (Get-ArmanPingValue $next) + " ms]") }
        }
    }

    Write-Step ""
    Stop-WatcherDaemon
    $watcherUp = Start-WatcherDaemon
    $auto = Install-AutoStart
    Write-Step ""
    if ($watcherUp) { Write-Ok "auto mode: Arman TUN + watcher" }
    else { Write-Warn2 "Arman TUN is ready, but the watcher did not stay up" }
    Write-Info "autostart: Startup folder launcher (no admin rights required)"
    Write-Info "each new free-limit line moves Arman in ping order, restarts the OpenCode service, and ignores lines from the old server run"
    Write-Info "timeline : all limit, VPN, script and service events go to $($script:TimelineFile)"
    Write-Info "manual switch: opencode-unlimited vpn next"
    Write-Info "status       : opencode-unlimited vpn status"
    Write-Info "stop watcher : opencode-unlimited off  (Arman stays as it is)"
    Write-Timeline "vpn.on.done" ([ordered]@{
        selection = $code
        serviceRefreshed = [bool]$refresh
        servicePid = if ($refresh) { [int]$refresh.Pid } else { 0 }
        watcher = [bool]$watcherUp
        autostart = [bool]$auto
        timeline = $script:TimelineFile
    })
    if (-not $refresh -or -not $watcherUp -or -not $auto) { $script:CommandExit = 1 }
}

function Cmd-Vpn {
    $sub = if ($Rest.Count -ge 1) { ([string]$Rest[0]).ToLowerInvariant() } else { "status" }
    switch ($sub) {
        "on" { Cmd-VpnOn }
        "auto" { Cmd-VpnOn }
        "next" {
            Write-Step "==> Arman VPN rotate"
            $refresh = $Rest -contains "-Ping" -or $Rest -contains "--ping"
            $noRefresh = $Rest -contains "-NoRefresh" -or $Rest -contains "--no-refresh"
            $maxTries = Get-RestInt @("-Tries", "--tries") 3
            $result = Invoke-VpnRotate -RefreshPing:$refresh -NoRefresh:$noRefresh -MaxTries $maxTries
            Write-Step ""
            if ($result) {
                Write-Ok ("Arman: " + $result.PreviousCode + " -> " + $result.Code + " " + $result.Name + "  [" + $result.PingMs + " ms]")
                if ($result.ExitV4) { Write-Info ("exit v4 : " + $(if ($result.BeforeV4) { $result.BeforeV4 + " -> " } else { "" }) + $result.ExitV4) }
                if ($result.ExitV6) { Write-Info ("exit v6 : " + $(if ($result.BeforeV6) { $result.BeforeV6 + " -> " } else { "" }) + $result.ExitV6) }
                if ($result.TraceIp) { Write-Info ("trace   : " + $result.TraceIp + $(if ($result.TraceCountry) { "  " + $result.TraceCountry } else { "" })) }
                if ($result.PostRefreshIp) { Write-Info ("post    : " + $result.PostRefreshIp + " after service restart") }
                if ($result.ServiceRefreshed) {
                    Write-Ok "OpenCode service refreshed on the new exit; resend your last prompt in the same session"
                } elseif ($noRefresh) {
                    Write-Warn2 "service refresh skipped (-NoRefresh); OpenCode may still be on the old connection"
                } else {
                    Write-Warn2 "OpenCode service did not confirm a fresh process; restart OpenCode or rerun: opencode-unlimited vpn next"
                }
            } else {
                $script:CommandExit = 1
                Write-Bad "could not rotate Arman VPN"
                Write-Info "check: opencode-unlimited vpn status (Arman must be open and in TUN mode)"
            }
            if ($result -and -not $result.ServiceRefreshed -and -not $noRefresh) { $script:CommandExit = 1 }
        }
        "list" {
            $refresh = $Rest -contains "-Ping" -or $Rest -contains "--ping"
            Show-ArmanLocations -RefreshPing:$refresh
        }
        "ping" { Show-ArmanLocations -RefreshPing }
        "status" { Show-VpnStatus }
        default {
            $script:CommandExit = 1
            Write-Bad ("unknown vpn action: " + $sub)
            Write-Info "actions: status, list [-Ping], ping, next [-Ping] [-NoRefresh] [-Tries N], on (same as auto)"
        }
    }
}

function Get-RestFlag([string[]]$Names, [string]$Default) {
    for ($i = 0; $i -lt $Rest.Count - 1; $i++) {
        if ($Names -contains $Rest[$i]) { return [string]$Rest[$i + 1] }
    }
    return $Default
}

function Get-RestInt([string[]]$Names, [int]$Default, [int]$Min = 1) {
    $value = 0
    if ([int]::TryParse((Get-RestFlag $Names ""), [ref]$value) -and $value -ge $Min) { return $value }
    return $Default
}

function Cmd-Install {
    Write-Step "==> installing opencode-unlimited"
    Remove-StaleInstalls

    $binDir = $script:ScriptDir
    $userPath = [Environment]::GetEnvironmentVariable("PATH", "User")
    if ($null -eq $userPath) { $userPath = "" }
    if ($userPath -notlike "*$binDir*") {
        $newPath = if ($userPath.Trim()) { $userPath.TrimEnd(";") + ";" + $binDir } else { $binDir }
        [Environment]::SetEnvironmentVariable("PATH", $newPath, "User")
        Write-Ok "added to user PATH: $binDir"
        Write-Info "open a new terminal to pick it up"
    } else {
        Write-Info "already on PATH: $binDir"
    }
    Write-Step ""
    Write-Ok "done. try: opencode-unlimited help"
}

function Get-StaleInstalls {
    $root = (Resolve-Path $script:Root).ProviderPath.TrimEnd("\")
    $entries = @()
    $reg = (Get-ItemProperty "HKCU:\Environment" -Name Path -ErrorAction SilentlyContinue).Path
    foreach ($value in @($reg, $env:PATH)) {
        if (-not $value) { continue }
        foreach ($entry in ($value -split ";")) {
            $clean = $entry.Trim().TrimEnd("\")
            if (-not $clean) { continue }
            if ($clean -ieq $root -or $clean -ieq (Join-Path $root "bin")) { continue }
            $script = Join-Path $clean "opencode-unlimited.ps1"
            $isOurDir = (Split-Path -Leaf $clean) -ieq "bin" -and (Split-Path -Leaf (Split-Path -Parent $clean)) -match "unlimited"
            if (-not (Test-Path $script) -and -not $isOurDir) { continue }
            if ($entries -notcontains $clean) { $entries += $clean }
        }
    }
    return $entries
}

function Remove-StaleInstalls {
    $stale = Get-StaleInstalls
    if (-not $stale) { return }
    $reg = (Get-ItemProperty "HKCU:\Environment" -Name Path -ErrorAction SilentlyContinue).Path
    if (-not $reg) { return }
    $keep = @()
    foreach ($entry in ($reg -split ";")) {
        $clean = $entry.Trim().TrimEnd("\")
        if ($clean -and ($stale -contains $clean)) { continue }
        if ($entry.Trim()) { $keep += $entry.Trim() }
    }
    [System.Environment]::SetEnvironmentVariable("Path", ($keep -join ";"), "User")
    Write-Ok ("removed stale path entries: " + ($stale -join ", "))
}

function Format-EventTime([string]$At) {
    if ($At) {
        try {
            $local = ([DateTime]$At).ToLocalTime()
            if ($local.Date -eq (Get-Date).Date) { return $local.ToString("HH:mm:ss") }
            return $local.ToString("MM-dd HH:mm")
        } catch {
            return $At
        }
    }
    return (Get-Date).ToString("HH:mm:ss")
}

function Cmd-Watch {
    $follow = $Rest -contains "-Follow" -or $Rest -contains "--follow" -or $Rest -contains "-f"
    $auto = $Rest -contains "-Auto" -or $Rest -contains "--auto"
    $all = $Rest -contains "-All" -or $Rest -contains "--all"
    $helper = Join-Path $script:Root "lib\log-watch.js"
    if (-not (Test-Path $helper)) {
        $script:CommandExit = 1
        Write-Bad ("missing helper: " + $helper)
        return
    }
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $script:CommandExit = 1
        Write-Bad "node was not found on PATH (the log watcher needs Node.js)"
        return
    }
    Write-Step "==> free limit watcher"
    $scanArgs = @("scan")
    if ($all) { $scanArgs += "--reset" }
    $first = $true
    $staleRun = ""
    $staleRunAt = [DateTime]::MinValue
    $lastScanFailure = ""
    while ($true) {
        $scan = $null
        try { $scan = (Invoke-NodeHelper $helper $scanArgs) | ConvertFrom-Json } catch { $scan = $null }
        if (-not $scan -or -not $scan.file) {
            $detail = "no opencode log found, start opencode once"
            if ($scan -and $scan.error -and [string]$scan.error -ne "no log file") {
                $detail = "log scan failed: " + [string]$scan.error
            }
            if (-not $follow) {
                Write-Timeline "watch.scan_failed" ([ordered]@{ follow = $follow; auto = $auto })
                Write-Bad $detail
                $script:CommandExit = 1
                return
            }
            if ($lastScanFailure -ne $detail) {
                Write-Timeline "watch.scan_failed" ([ordered]@{ follow = $follow; auto = $auto; detail = $detail })
                Write-Warn2 ($detail + "; retrying")
                $lastScanFailure = $detail
            }
            Start-Sleep -Seconds 2
            continue
        }
        if ($lastScanFailure) {
            Write-Timeline "watch.recovered" ([ordered]@{ log = [string]$scan.file })
            Write-Info ("log available again: " + [string]$scan.file)
            $lastScanFailure = ""
        }
        $events = @($scan.events)
        if ($first) {
            Write-Info ("log    : " + $scan.file)
            Write-Info ("offset : " + $scan.from + " -> " + $scan.offset)
            Write-Timeline "watch.start" ([ordered]@{
                follow = $follow
                auto = $auto
                all = $all
                log = [string]$scan.file
                offset = [long]$scan.offset
                events = $events.Count
            })
            $first = $false
            $scanArgs = @("scan")
        }
        foreach ($rawEvent in $events) {
            if ($rawEvent.kind -eq "rotate") {
                Write-Timeline "limit.detected" ([ordered]@{
                    at = [string]$rawEvent.at
                    run = [string]$rawEvent.run
                    message = [string]$rawEvent.message
                    reason = [string]$rawEvent.reason
                    log = [string]$scan.file
                    offset = [long]$scan.offset
                })
            } elseif ($rawEvent.kind -eq "ask") {
                Write-Timeline "limit.rate" ([ordered]@{
                    at = [string]$rawEvent.at
                    run = [string]$rawEvent.run
                    message = [string]$rawEvent.message
                    reason = [string]$rawEvent.reason
                })
            }
        }
        if (-not $events.Count -and -not $follow) {
            Write-Ok "no free-limit line in the new part of the log"
            Write-Info "pass -all to rescan the whole file, -follow to keep tailing"
        }
        if ($events.Count -gt 6) {
            Write-Info ("older events hidden: " + ($events.Count - 6))
            $events = @($events[($events.Count - 6)..($events.Count - 1)])
        }
        $rotateSeen = 0
        $handled = $false
        if ($staleRun -and ((Get-Date) - $staleRunAt).TotalSeconds -gt 600) {
            Write-Timeline "stale_run.expired" ([ordered]@{ run = $staleRun })
            $staleRun = ""
        }
        foreach ($event in $events) {
            $when = Format-EventTime ([string]$event.at)
            $label = if ($event.message) { $event.message } else { "error" }
            $reasonText = if ($event.reason) { "  [" + $event.reason + "]" } else { "" }
            if ($event.kind -eq "rotate") {
                $rotateSeen += 1
                $eventRun = [string]$event.run
                if ($auto -and $eventRun -and $staleRun -and $eventRun -eq $staleRun) {
                    Write-Timeline "limit.ignored" ([ordered]@{
                        run = $eventRun
                        staleRun = $staleRun
                        at = [string]$event.at
                        reason = "old_server_run"
                    })
                    Write-Info ("old server run " + $eventRun + " limit line ignored; waiting for the refreshed service")
                    continue
                }
                Write-Bad ("limit at " + $when + "   " + $label + $reasonText + "  run=" + $eventRun)
                if (-not $auto) { continue }
                $vpnStatus = Test-ArmanTunActive
                if (-not $vpnStatus) {
                    Write-Info "Arman TUN is not active, bringing it back"
                    $vpnStatus = Enable-ArmanTun -StartWaitSec 15 -PowerWaitSec 30
                }
                if (-not $vpnStatus) {
                    Write-Timeline "rotation.hold" ([ordered]@{ run = $eventRun; provider = "arman"; reason = "tun_down" })
                    Write-Warn2 "Arman TUN is still down; keeping Arman mode and waiting for the next limit line"
                } elseif (-not (Test-VpnRotateGate)) {
                    Write-Timeline "rotation.hold" ([ordered]@{ run = $eventRun; provider = "arman"; reason = "gate_20_per_30m" })
                    Write-Warn2 "Arman rotation gate: 20 moves per 30 minutes, holding"
                } else {
                    Write-Info ("Arman TUN is active (" + [string]$vpnStatus.selection + "), rotating it")
                    Write-Timeline "rotation.dispatch" ([ordered]@{ run = $eventRun; provider = "arman"; selection = [string]$vpnStatus.selection })
                    $vpnMove = Invoke-VpnRotate -MaxTries 3
                    if ($vpnMove) {
                        $exitText = if ($vpnMove.ExitV4) { $vpnMove.ExitV4 } elseif ($vpnMove.ExitV6) { $vpnMove.ExitV6 } else { $vpnMove.TraceIp }
                        Write-Ok ("Arman moved: " + $vpnMove.PreviousCode + " -> " + $vpnMove.Code + " " + $vpnMove.Name + "  exit " + $exitText)
                        if ($vpnMove.ServiceRefreshed) {
                            $staleRun = $eventRun
                            $staleRunAt = Get-Date
                            Write-Timeline "stale_run.set" ([ordered]@{
                                oldRun = $eventRun
                                previousServicePid = [int]$vpnMove.ServiceBeforePid
                                servicePid = [int]$vpnMove.ServicePid
                                exitV4 = [string]$vpnMove.ExitV4
                                traceIp = [string]$vpnMove.TraceIp
                            })
                            Write-Ok "OpenCode service restarted on the new exit"
                            Write-Info "waiting for a fresh line from the new server run; resend your last prompt in the same session"
                        } else {
                            Write-Warn2 "Arman moved, but the OpenCode service was not refreshed; the next fresh line will try again"
                        }
                        $handled = $true
                    } else {
                        Write-Warn2 "Arman rotation failed, the next limit line will try again"
                    }
                }
                # Older lines already queued in this same batch belong to the
                # exit we just left. Drop them and wait for fresh refusals on
                # the new route instead of hopping through several exits.
                break
            } else {
                Write-Warn2 ("rate limit at " + $when + "   " + $label + $reasonText + "  run=" + $event.run)
                Write-Info "that is a throttle, not the daily bucket: wait and retry"
            }
        }
        if ($rotateSeen -gt 0 -and -not $auto -and -not $handled) {
            Write-Info "next: opencode-unlimited vpn next   (Arman VPN)"
            Write-Info "auto: opencode-unlimited watch -follow -auto"
        }
        if (-not $follow) {
            Write-Timeline "watch.done" ([ordered]@{ rotateSeen = $rotateSeen; handled = $handled })
            return
        }
        Start-Sleep -Seconds 2
    }
}

function Test-WatcherCommandLine {
    param([string]$CommandLine, [string]$Entry = "")
    if (-not $CommandLine) { return $false }
    if (-not $Entry) { $Entry = Join-Path $script:ScriptDir "opencode-unlimited.ps1" }
    if ($CommandLine -notmatch ('(?i)-File\s+"?' + [regex]::Escape($Entry) + '"?\s+watch(?=\s|$)')) { return $false }
    if ($CommandLine -notmatch '(?i)(?:^|\s)(?:-follow|--follow|-f)(?=\s|$)') { return $false }
    if ($CommandLine -notmatch '(?i)(?:^|\s)(?:-auto|--auto)(?=\s|$)') { return $false }
    return $true
}

function Get-WatcherProcesses {
    try {
        return @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction Stop | Where-Object {
            Test-WatcherCommandLine -CommandLine ([string]$_.CommandLine)
        })
    } catch {
        return @()
    }
}

function Get-WatcherPid {
    $procs = @(Get-WatcherProcesses)
    if ($procs.Count -eq 0) { return 0 }
    $raw = Read-TextFile $script:WatchPidFile
    if ($raw) {
        $first = ($raw.Trim() -split "\s+")[0]
        if ($first -match "^\d+$") {
            foreach ($proc in $procs) {
                if ([int]$proc.ProcessId -eq [int]$first) { return [int]$first }
            }
        }
    }
    return [int]$procs[0].ProcessId
}

function Start-WatcherDaemon {
    $watchPid = Get-WatcherPid
    if ($watchPid -gt 0) {
        Write-Timeline "watcher.already_running" ([ordered]@{ pid = $watchPid })
        Write-Info ("watcher already running (pid " + $watchPid + ")")
        return $true
    }
    $entry = Join-Path $script:ScriptDir "opencode-unlimited.ps1"
    if (-not (Test-Path $entry)) {
        Write-Warn2 ("watcher entry not found: " + $entry)
        return $false
    }
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
        Write-Timeline "watcher.start_failed" ([ordered]@{ reason = "node_missing" })
        Write-Warn2 "watcher needs Node.js on PATH"
        return $false
    }
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", ('"' + $entry + '"'), "watch", "-follow", "-auto")
    $logHelper = Join-Path $script:Root "lib\log-watch.js"
    if (Test-Path $logHelper) { Invoke-NodeHelper $logHelper @("reset") | Out-Null }
    $errFile = $script:WatchLogFile + ".err"
    try {
        if ((Test-Path $script:WatchLogFile) -and ((Get-Item $script:WatchLogFile).Length -gt 0)) {
            Move-Item $script:WatchLogFile ($script:WatchLogFile + ".prev") -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path $errFile) { Remove-Item $errFile -Force -ErrorAction SilentlyContinue }
    } catch { }
    try {
        $proc = Start-Process -FilePath "powershell.exe" -ArgumentList $argList -WindowStyle Hidden -PassThru -RedirectStandardOutput $script:WatchLogFile -RedirectStandardError $errFile
    } catch {
        Write-Timeline "watcher.start_failed" ([ordered]@{ reason = [string]$_.Exception.Message })
        Write-Warn2 ("watcher could not start: " + $_.Exception.Message)
        return $false
    }
    Start-Sleep -Milliseconds 900
    if (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) {
        Write-TextFile $script:WatchPidFile ([string]$proc.Id)
        Write-Timeline "watcher.start" ([ordered]@{ pid = [int]$proc.Id; log = $script:WatchLogFile })
        Write-Ok ("watcher running (pid " + $proc.Id + "), log " + $script:WatchLogFile)
        return $true
    }
    Write-Timeline "watcher.start_failed" ([ordered]@{ reason = "exited"; log = $errFile })
    Write-Warn2 ("watcher exited at once, read " + $errFile)
    return $false
}

function Stop-WatcherDaemon {
    $procs = @(Get-WatcherProcesses)
    $stopped = 0
    foreach ($proc in $procs) {
        Stop-Process -Id ([int]$proc.ProcessId) -Force -ErrorAction SilentlyContinue
        $stopped += 1
    }
    if ($stopped -gt 0) {
        $stoppedIds = @($procs | ForEach-Object { [int]$_.ProcessId })
        Write-Timeline "watcher.stop" ([ordered]@{ pids = @($stoppedIds) })
        Start-Sleep -Milliseconds 250
        Write-Ok ("watcher stopped (pid " + (($procs | ForEach-Object { [string]$_.ProcessId }) -join ", ") + ")")
    }
    Remove-Item $script:WatchPidFile -Force -ErrorAction SilentlyContinue
}

function Get-AutoStartState {
    if (Test-Path $script:AutoStartFile) { return "installed (Startup)" }
    $legacy = Invoke-Native "schtasks.exe" @("/Query", "/TN", $script:AutoTaskName)
    if ($legacy.Code -eq 0 -and $legacy.Text -notmatch "ERROR:") { return "installed (Task Scheduler, legacy)" }
    return "absent"
}

function Install-AutoStart {
    $entry = Join-Path $script:ScriptDir "opencode-unlimited.ps1"
    if (-not (Test-Path $entry)) { return $false }
    $legacy = Invoke-Native "schtasks.exe" @("/Query", "/TN", $script:AutoTaskName)
    if ($legacy.Code -eq 0 -and $legacy.Text -notmatch "ERROR:") {
        Invoke-Native "schtasks.exe" @("/Delete", "/F", "/TN", $script:AutoTaskName) | Out-Null
    }
    $vbsPath = $entry.Replace('"', '""')
    $vbs = @(
        'Set sh = CreateObject("WScript.Shell")'
        'cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""' + $vbsPath + '"" vpn on"'
        'sh.Run cmd, 0, False'
    ) -join "`r`n"
    try {
        Write-TextFile $script:AutoStartFile ($vbs + "`r`n")
    } catch {
        Write-Warn2 ("autostart launcher not written: " + $_.Exception.Message)
        return $false
    }
    Write-Ok ("autostart installed: " + $script:AutoStartFile)
    return $true
}

function Remove-AutoStart {
    if (Test-Path $script:AutoStartFile) {
        Remove-Item $script:AutoStartFile -Force -ErrorAction SilentlyContinue
        Write-Ok ("autostart removed: " + $script:AutoStartFile)
    }
    $legacy = Invoke-Native "schtasks.exe" @("/Query", "/TN", $script:AutoTaskName)
    if ($legacy.Code -eq 0 -and $legacy.Text -notmatch "ERROR:") {
        $del = Invoke-Native "schtasks.exe" @("/Delete", "/F", "/TN", $script:AutoTaskName)
        if ($del.Code -eq 0) { Write-Ok "legacy autostart task removed" }
    }
}

function Cmd-Off {
    Write-Step "==> opencode-unlimited off"
    Stop-WatcherDaemon
    Remove-AutoStart
    $hadProxy = Test-ServiceProxyEnv
    $cleared = $false
    if ($hadProxy) {
        $cleared = Clear-ServiceProxyEnv
        Restart-Service
    }
    Write-Step ""
    $tunOn = [bool](Test-ArmanTunActive)
    if ($hadProxy -and $cleared) { Write-Ok "watcher stopped, autostart removed, opencode proxy cleared" }
    elseif ($hadProxy) {
        $script:CommandExit = 1
        Write-Warn2 "watcher stopped, autostart removed, but the opencode service proxy env is still set"
    } else { Write-Ok "watcher stopped, autostart removed" }
    if ($tunOn) {
        Write-Info "Arman TUN is still on; turn the proxy off in Arman for direct egress"
    } else {
        Write-Info "egress is direct (Arman TUN is off)"
    }
    Write-Info "sessions, messages and Arman VPN were not touched"
    Write-Timeline "off.done" ([ordered]@{ armanTun = $tunOn; proxyWasSet = [bool]$hadProxy; proxyCleared = [bool]$cleared })
}

function Remove-LegacyConfigEntries {
    $cfgPath = Join-Path $script:ConfigDir "opencode.jsonc"
    if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $script:ConfigDir "opencode.json" }
    if (-not (Test-Path $cfgPath)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($cfgPath) -replace "^\uFEFF", ""
        $cfg = $raw | ConvertFrom-Json
        $changed = $false
        $cmdProp = $cfg.PSObject.Properties["commands"]
        if ($cmdProp -and $cmdProp.Value) {
            foreach ($name in @($cmdProp.Value.PSObject.Properties.Name)) {
                if ($name -like "opencode-unlimited*") {
                    $cmdProp.Value.PSObject.Properties.Remove($name)
                    $changed = $true
                }
            }
        }
        $plgProp = $cfg.PSObject.Properties["plugins"]
        if ($plgProp -and $plgProp.Value) {
            $all = @($plgProp.Value)
            $kept = @($all | Where-Object { -not (($_ -is [string]) -and ($_ -match "unlimited-shield")) })
            if ($kept.Count -ne $all.Count) {
                $changed = $true
                if ($kept.Count -gt 0) { $cfg.plugins = $kept }
                else { $cfg.PSObject.Properties.Remove("plugins") }
            }
        }
        if ($changed) {
            [System.IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
            Write-Ok "legacy plugin and slash commands removed from config"
        }
    } catch {
        Write-Warn2 "config not touched, edit it by hand: $cfgPath"
    }
}

function Cmd-Uninstall {
    Write-Step "==> uninstalling opencode-unlimited"
    Stop-WatcherDaemon
    Remove-AutoStart

    $pluginFolder = Join-Path $script:ConfigDir "plugins\unlimited-shield"
    $pluginFile = Join-Path $pluginFolder "index.js"
    $legacyFiles = @(
        $pluginFile,
        ($pluginFile + ".off"),
        (Join-Path $script:ConfigDir "plugins\unlimited-shield.js"),
        (Join-Path $script:ConfigDir "unlimited-shield.state.json"),
        (Join-Path $script:ConfigDir "unlimited.json"),
        (Join-Path $script:ConfigDir "unlimited-info.json"),
        (Join-Path $script:ConfigDir "unlimited-bridge.pid"),
        (Join-Path $script:ConfigDir "unlimited-bridge.log"),
        (Join-Path $script:ConfigDir "unlimited-ip.json"),
        (Join-Path $script:ConfigDir "unlimited-pool.json"),
        (Join-Path $script:ConfigDir "unlimited-rotate.json"),
        (Join-Path $script:ConfigDir "unlimited-egress.json"),
        (Join-Path $script:ConfigDir "unlimited-identity.json"),
        (Join-Path $script:ConfigDir "unlimited-proxy-health.json"),
        $script:VpnStateFile,
        (Join-Path $script:ConfigDir "unlimited-watch.json"),
        $script:WatchPidFile,
        $script:WatchLogFile,
        ($script:WatchLogFile + ".prev"),
        ($script:WatchLogFile + ".err"),
        $script:TimelineFile,
        $script:TimelinePrevFile
    )
    $removed = 0
    foreach ($file in $legacyFiles) {
        if (Test-Path $file) {
            Remove-Item $file -Force -ErrorAction SilentlyContinue
            $removed += 1
        }
    }
    if (Test-Path $pluginFolder) {
        Remove-Item $pluginFolder -Recurse -Force -ErrorAction SilentlyContinue
        $removed += 1
    }
    if ($removed -gt 0) { Write-Ok "legacy plugin and state files removed" }

    $localRoot = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "opencode-unlimited" } else { Join-Path $script:UserHome "AppData\Local\opencode-unlimited" }
    if (Test-Path $localRoot) {
        Remove-Item $localRoot -Recurse -Force -ErrorAction SilentlyContinue
        Write-Ok ("legacy local data removed: " + $localRoot)
    }

    Remove-LegacyConfigEntries
    if (Test-ServiceProxyEnv) {
        if (Clear-ServiceProxyEnv) { Write-Ok "service proxy cleared" }
        else {
            $script:CommandExit = 1
            Write-Warn2 "service proxy env is still set; check: opencode service get"
        }
    }
    Write-Info ("repo and PATH entry kept, delete manually if you want: " + $script:Root)
}

function Cmd-Version {
    Write-Step ("opencode-unlimited " + $script:ToolVersion)
    $runtime = Get-OpenCodeServiceRuntime
    if ($runtime -and $runtime.Version) {
        Write-Info ("opencode   : v" + $runtime.Version)
    } else {
        $oc = Resolve-OpenCode
        $res = Invoke-Native $oc @("--version")
        $text = if ($res) { ($res.Text -replace "\s+", " ").Trim() } else { "" }
        if ($res -and $res.Code -eq 0 -and $text) { Write-Info ("opencode   : " + $text) }
        else { Write-Info "opencode   : not detected" }
    }
    Write-Info ("arman api  : " + $script:ArmanApi)
    Write-Info ("config dir : " + $script:ConfigDir)
}

function Cmd-Help {
    Write-Step "opencode-unlimited <command>"
    Write-Step ""
    Write-Info "vpn [status]         Arman VPN state, exit ip, ping order, next pick, watcher, autostart"
    Write-Info "vpn list [-Ping]     Arman locations fastest first (-Ping re-measures)"
    Write-Info "vpn ping             re-measure Arman pings and print the list"
    Write-Info "vpn next [-Ping] [-NoRefresh] [-Tries N]"
    Write-Info "                     switch Arman exit, then restart the OpenCode service"
    Write-Info "vpn on | auto        Arman TUN + service refresh + watcher + autostart"
    Write-Info "watch [-follow] [-auto] [-all]"
    Write-Info "                     read the opencode log for free-limit lines"
    Write-Info "watch -follow -auto  rotate Arman when a limit line lands"
    Write-Info "off                  stop watcher, remove autostart, clear service proxy env"
    Write-Info "install              add this folder to user PATH"
    Write-Info "uninstall            remove plugin, slash commands, watcher, autostart, state, logs"
    Write-Info "version              tool version plus the detected opencode version"
    Write-Info "help                 this text"
}

if ($env:OPENCODE_UNLIMITED_LIB_ONLY -eq "1") { return }

$cliCommand = ([string]$Command).ToLowerInvariant()
if ($cliCommand -eq "help" -and $Rest -and $Rest.Count -ge 1) {
    $firstArg = ([string]$Rest[0]).ToLowerInvariant()
    if ($firstArg -eq "--version" -or $firstArg -eq "-version") { $cliCommand = "version" }
    elseif ($firstArg -eq "--help" -or $firstArg -eq "-help") { $cliCommand = "help" }
}
$cliStarted = Get-Date
$cliArgs = @()
if ($Rest) { foreach ($arg in $Rest) { if ($null -ne $arg) { $cliArgs += [string]$arg } } }
$cliParentPid = 0
try {
    $cliSelf = Get-CimInstance Win32_Process -Filter ("ProcessId = " + $PID) -ErrorAction SilentlyContinue
    if ($cliSelf) { $cliParentPid = [int]$cliSelf.ParentProcessId }
} catch { }
Write-Timeline "cli.start" ([ordered]@{
    command = [string]$Command
    args = @($cliArgs)
    cwd = (Get-Location).Path
    parentPid = $cliParentPid
})
try {
    switch ($cliCommand) {
        "install" { Cmd-Install }
        "watch" { Cmd-Watch }
        "version" { Cmd-Version }
        "-v" { Cmd-Version }
        "--version" { Cmd-Version }
        "off" { Cmd-Off }
        "vpn" { Cmd-Vpn }
        "uninstall" { Cmd-Uninstall }
        "help" { Cmd-Help }
        default {
            $script:CommandExit = 1
            Cmd-Help
        }
    }
} finally {
    Write-Timeline "cli.end" ([ordered]@{
        command = [string]$Command
        elapsedMs = [int]((Get-Date) - $cliStarted).TotalMilliseconds
    })
}
if ($script:CommandExit -and $script:CommandExit -ne 0) { exit $script:CommandExit }

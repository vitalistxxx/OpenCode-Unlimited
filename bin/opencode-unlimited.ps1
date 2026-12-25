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
$script:StateFile = Join-Path $script:ConfigDir "unlimited.json"
$script:InfoFile = Join-Path $script:ConfigDir "unlimited-info.json"
$script:PluginDir = Join-Path $script:ConfigDir "plugins"
$script:PluginFolder = Join-Path $script:PluginDir "unlimited-shield"
$script:PluginFile = Join-Path $script:PluginFolder "index.js"
$script:PluginEntry = "./plugins/unlimited-shield"
$script:PluginMarker = Join-Path $script:ConfigDir "unlimited-shield.state.json"
$script:PidFile = Join-Path $script:ConfigDir "unlimited-bridge.pid"
$script:WatchPidFile = Join-Path $script:ConfigDir "unlimited-watch.pid"
$script:WatchLogFile = Join-Path $script:ConfigDir "unlimited-watch.log"
$script:TimelineFile = Join-Path $script:ConfigDir "unlimited-timeline.jsonl"
$script:TimelinePrevFile = $script:TimelineFile + ".prev"
$script:TimelineMaxBytes = 4 * 1024 * 1024
$script:AutoTaskName = "OpenCodeUnlimitedWatch"
$script:StartupDir = [Environment]::GetFolderPath("Startup")
if (-not $script:StartupDir) { $script:StartupDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup" }
$script:AutoStartFile = Join-Path $script:StartupDir "OpenCodeUnlimitedWatch.vbs"
$script:LogFile = Join-Path $script:ConfigDir "unlimited-bridge.log"
$script:IpCacheFile = Join-Path $script:ConfigDir "unlimited-ip.json"
$script:PoolCacheFile = Join-Path $script:ConfigDir "unlimited-pool.json"
$script:RotateGateFile = Join-Path $script:ConfigDir "unlimited-rotate.json"
$script:VpnStateFile = Join-Path $script:ConfigDir "unlimited-vpn.json"
$script:AuthDir = Join-Path $script:DataDir "auth.json"
if ($env:LOCALAPPDATA) { $script:LocalRoot = Join-Path $env:LOCALAPPDATA "opencode-unlimited" }
else { $script:LocalRoot = Join-Path $script:UserHome "AppData\Local\opencode-unlimited" }
$script:AuthSnapshotDir = Join-Path $script:LocalRoot "auth-snapshot"
$script:AuthSnapshot = Join-Path $script:AuthSnapshotDir "auth.json"
$script:Gateway = "https://opencode.ai/inference/openai/v1/chat/completions"
$script:TraceUrl = if ($env:OPENCODE_UNLIMITED_TRACE_URL) { [string]$env:OPENCODE_UNLIMITED_TRACE_URL } else { "https://cloudflare.com/cdn-cgi/trace" }
$script:ArmanApi = if ($env:OPENCODE_UNLIMITED_ARMAN_API) { ([string]$env:OPENCODE_UNLIMITED_ARMAN_API).TrimEnd("/") } else { "http://127.0.0.1:10820" }
$script:DefaultModel = "deepseek-v4.1-flash-free"
$script:DefaultBridgePort = 8899
$script:SlowProxyMs = 3500
$script:DefaultProxySources = @(
    "https://raw.githubusercontent.com/TheSpeedX/PROXY-List/master/http.txt",
    "https://raw.githubusercontent.com/monosans/proxy-list/main/proxies/http.txt",
    "https://raw.githubusercontent.com/proxifly/free-proxy-list/main/proxies/protocols/http/data.txt",
    "https://raw.githubusercontent.com/clarketm/proxy-list/master/proxy-list-raw.txt"
)
$script:ToolVersion = "1.1.0"
$script:InfoCache = $null

$script:ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Definition }
$script:Root = Split-Path -Parent $script:ScriptDir
if (-not (Test-Path (Join-Path $script:Root "lib\proxy-bridge.js"))) { $script:Root = $script:ScriptDir }
$script:BridgeJs = Join-Path $script:Root "lib\proxy-bridge.js"
$script:BundledPlugin = Join-Path $script:Root "plugins\unlimited-shield.js"

function Write-Step([string]$Text) { Write-Host $Text }
function Write-Ok([string]$Text) { Write-Host "  [+] $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "  [!] $Text" -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host "  [x] $Text" -ForegroundColor Red }
function Write-Info([string]$Text) { Write-Host "      $Text" -ForegroundColor DarkGray }

function New-Hex([int]$Bytes) {
    $buf = New-Object byte[] $Bytes
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($buf)
    $rng.Dispose()
    -join ($buf | ForEach-Object { $_.ToString("x2") })
}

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

function Read-TimelineEvents {
    $events = New-Object System.Collections.ArrayList
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($path in @($script:TimelinePrevFile, $script:TimelineFile)) {
        if (-not (Test-Path $path)) { continue }
        try {
            foreach ($line in [System.IO.File]::ReadAllLines($path, $utf8)) {
                if (-not $line -or -not $line.Trim()) { continue }
                try {
                    $event = $line | ConvertFrom-Json
                    if ($event) { [void]$events.Add($event) }
                } catch { }
            }
        } catch { }
    }
    return $events
}

function Format-TimelineEvent($Event) {
    try {
        $local = ([DateTime]$Event.at).ToLocalTime().ToString("HH:mm:ss.fff")
        $detail = ""
        if ($Event.data) { $detail = " " + (($Event.data | ConvertTo-Json -Depth 6 -Compress) -replace "\s+", " ") }
        return ($local + " [" + [string]$Event.kind + "]" + $detail)
    } catch {
        return [string]$Event
    }
}

function Get-Json([string]$Path) {
    $raw = Read-TextFile $Path
    if (-not $raw) { return $null }
    try { return ($raw -replace "^\uFEFF", "" | ConvertFrom-Json) } catch { return $null }
}

function Get-Config {
    $cfg = [ordered]@{
        pluginPath   = $script:PluginFile
        model        = $script:DefaultModel
        orgId        = ""
        proxy        = ""
        proxyPool    = @()
        proxyIndex   = 0
        proxyListUrl = ""
        bridgePort   = $script:DefaultBridgePort
        ipMode       = "manual"
        egressProvider = "auto"
        rotateDb     = $false
        autoMode     = $false
        autoStart    = $false
        autoTries    = 12
        autoMinutes  = 8
        reidOnAuto   = $true
        lastIp       = ""
        lastCountry  = ""
        lastBucket   = ""
        updatedAt    = ""
    }
    $saved = Get-Json $script:StateFile
    if ($saved) {
        foreach ($prop in $saved.PSObject.Properties) {
            if ($cfg.Contains($prop.Name)) {
                if ($null -ne $prop.Value) { $cfg[$prop.Name] = $prop.Value }
            } else {
                $cfg[$prop.Name] = $prop.Value
            }
        }
    }
    return $cfg
}

function Save-Config($cfg) {
    $cfg.updatedAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    Write-TextFile $script:StateFile ($cfg | ConvertTo-Json -Depth 8)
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
        $request.UserAgent = (Get-UserAgent)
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
    $cache = Get-Json $script:IpCacheFile
    if (-not $Force -and $cache -and $cache.ip) {
        $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$cache.at
        if ($age -ge 0 -and $age -lt 60 -and [string]$cache.via -eq [string]$ProxyUrl) {
            return [pscustomobject]@{
                Ip      = [string]$cache.ip
                Country = [string]$cache.country
                Warp    = [string]$cache.warp
                Colo    = [string]$cache.colo
                At      = [long]$cache.at
                Cached  = $true
                Ms      = 0
            }
        }
    }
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
    $at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($ip) {
        $entry = [ordered]@{
            ip      = $ip
            country = $country
            warp    = $warp
            colo    = $colo
            at      = $at
            via     = [string]$ProxyUrl
        }
        Write-TextFile $script:IpCacheFile ($entry | ConvertTo-Json -Depth 3)
    }
    return [pscustomobject]@{
        Ip      = $ip
        Country = $country
        Warp    = $warp
        Colo    = $colo
        At      = $at
        Cached  = $false
        Ms      = $elapsed
    }
}

function Invoke-ProxyHealth([string]$Action, [string[]]$Extra) {
    $helper = Join-Path $script:Root "lib\proxy-health.js"
    if (-not (Test-Path $helper)) { return $null }
    $nodeArgs = @($Action)
    if ($Extra) { $nodeArgs += $Extra }
    $raw = Invoke-NodeHelper $helper $nodeArgs
    if (-not $raw) { return $null }
    try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

function Set-ProxyHealth([string]$Url, [bool]$Ok, [int]$Ms, [string]$Reason) {
    if (-not $Url) { return }
    $extra = @($Url, $(if ($Ok) { "ok" } else { "fail" }), [string]$Ms)
    if ($Reason) { $extra += $Reason }
    Invoke-ProxyHealth "record" $extra | Out-Null
}

function Get-RankedProxyPool($cfg) {
    $pool = @(Get-ProxyPool $cfg)
    if (-not $pool.Count) { return @() }
    $ranked = Invoke-ProxyHealth "rank" $pool
    if ($ranked -and $ranked.proxies) { return @($ranked.proxies) }
    return $pool
}

function Get-ProxyHealthReport($cfg) {
    $pool = @(Get-ProxyPool $cfg)
    if (-not $pool.Count) { return $null }
    return Invoke-ProxyHealth "rank" $pool
}

function Get-EgressIp([string]$ProxyUrl, [switch]$Force) {
    $trace = Get-EgressTrace $ProxyUrl -Force:$Force
    if ($trace.Ip) { return $trace.Ip }
    return ""
}

function Test-RouteOk($trace, [string]$Mode) {
    if (-not $trace -or -not $trace.Ip) { return $false }
    if ($Mode -eq "warp") { return ($trace.Warp -eq "on" -or $trace.Warp -eq "plus") }
    return $true
}

function Test-RouteFilter($trace, [string]$Country, [string]$Prefix) {
    if (-not $trace -or -not $trace.Ip) { return $false }
    if ($Country -and ([string]$trace.Country).ToUpperInvariant() -ne $Country.ToUpperInvariant()) { return $false }
    if ($Prefix -and -not ([string]$trace.Ip).StartsWith($Prefix)) { return $false }
    return $true
}

function Test-SameBlock([string]$Left, [string]$Right) {
    if (-not $Left -or -not $Right) { return $false }
    $helper = Join-Path $script:Root "lib\egress.js"
    if (Test-Path $helper) {
        $raw = Invoke-NodeHelper $helper @("same", $Left, $Right)
        try {
            $data = $raw | ConvertFrom-Json
            if ($null -ne $data -and $null -ne $data.same) { return [bool]$data.same }
        } catch { }
    }
    return ($Left -eq $Right)
}

function Get-OpenCodeInfo([switch]$Refresh) {
    if (-not $Refresh -and $script:InfoCache) { return $script:InfoCache }

    $info = [pscustomobject]@{
        exe          = (Resolve-OpenCode)
        version      = ""
        major        = 0
        api          = 0
        baseURL      = "https://opencode.ai/inference/openai/v1"
        gateway      = $script:Gateway
        orgId        = ""
        dbPath       = ""
        dataDir      = $script:DataDir
        configDir    = $script:ConfigDir
        freeModels   = @()
        freeModel    = $script:DefaultModel
        sessionTable = ""
        running      = $false
        source       = "fallback"
        detectedAt   = 0
    }

    $helper = Join-Path $script:Root "lib\oc-info.js"
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node -or -not (Test-Path $helper)) {
        $script:InfoCache = $info
        return $info
    }

    $previous = $env:NODE_NO_WARNINGS
    $env:NODE_NO_WARNINGS = "1"
    $raw = ""
    try {
        $nodeArgs = @($helper, "info")
        if ($Refresh) { $nodeArgs += "--refresh" }
        $raw = (& $node.Source @nodeArgs 2>$null | Out-String)
    } catch {
        $raw = ""
    } finally {
        if ($null -eq $previous) { Remove-Item Env:\NODE_NO_WARNINGS -ErrorAction SilentlyContinue }
        else { $env:NODE_NO_WARNINGS = $previous }
    }

    $parsed = $null
    try { $parsed = $raw | ConvertFrom-Json } catch { $parsed = $null }
    if ($parsed) {
        if ($parsed.exe) { $info.exe = [string]$parsed.exe }
        if ($parsed.version) { $info.version = [string]$parsed.version }
        if ($parsed.major) { $info.major = [int]$parsed.major }
        if ($parsed.api) { $info.api = [int]$parsed.api }
        if ($parsed.baseURL) { $info.baseURL = [string]$parsed.baseURL }
        if ($parsed.gateway) { $info.gateway = [string]$parsed.gateway }
        if ($parsed.orgId) { $info.orgId = [string]$parsed.orgId }
        if ($parsed.dbPath) { $info.dbPath = [string]$parsed.dbPath }
        if ($parsed.dataDir) { $info.dataDir = [string]$parsed.dataDir }
        if ($parsed.configDir) { $info.configDir = [string]$parsed.configDir }
        if ($parsed.freeModels) { $info.freeModels = @($parsed.freeModels) }
        if ($parsed.freeModel) { $info.freeModel = [string]$parsed.freeModel }
        if ($parsed.service) { $info.running = [bool]$parsed.service.running }
        if ($parsed.schema -and $parsed.schema.sessionTable) { $info.sessionTable = [string]$parsed.schema.sessionTable }
        if ($parsed.detectedAt) { $info.detectedAt = [int64]$parsed.detectedAt }
        $info.source = "detected"
    }

    $script:InfoCache = $info
    return $info
}

function Resolve-ProbeModel($cfg, $info) {
    $model = [string]$cfg.model
    if ($model -like "*/*") { $model = $model.Split("/")[-1] }
    $free = @($info.freeModels)
    if ($free.Count -gt 0 -and ($free -notcontains $model) -and $info.freeModel) {
        $model = [string]$info.freeModel
    }
    if (-not $model) { $model = $script:DefaultModel }
    return $model
}

function Get-OrgId($cfg) {
    if ($cfg.orgId) { return $cfg.orgId }
    $info = Get-OpenCodeInfo
    if ($info.orgId) {
        $cfg.orgId = $info.orgId
        Save-Config $cfg
        return $info.orgId
    }
    return ""
}

function Test-NodeSqlite {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return $false }
    $version = & $node.Source --version 2>$null
    if (-not $version) { return $false }
    $clean = $version.Trim().TrimStart("v")
    $parts = $clean.Split(".")
    if ($parts.Count -lt 2) { return $false }
    $major = 0
    $minor = 0
    if (-not [int]::TryParse($parts[0], [ref]$major)) { return $false }
    if (-not [int]::TryParse($parts[1], [ref]$minor)) { return $false }
    if ($major -gt 22) { return $true }
    if ($major -eq 22 -and $minor -ge 5) { return $true }
    return $false
}

function Get-DatabasePath {
    $info = Get-OpenCodeInfo
    if ($info.dbPath -and (Test-Path $info.dbPath)) { return $info.dbPath }
    $candidates = @(
        (Join-Path $script:DataDir "opencode.db"),
        (Join-Path $script:DataDir "opencode.sqlite"),
        (Join-Path $env:LOCALAPPDATA "opencode\opencode.db"),
        (Join-Path $env:LOCALAPPDATA "opencode\data\opencode.db")
    )
    foreach ($path in $candidates) {
        if ($path -and (Test-Path $path)) { return $path }
    }
    return ""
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

function Invoke-NodeScript([string]$Source, [string[]]$ScriptArgs) {
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { return $null }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("unlimited-" + (New-Hex 5) + ".js")
    Write-TextFile $tmp $Source
    $warn = $env:NODE_NO_WARNINGS
    $env:NODE_NO_WARNINGS = "1"
    try {
        return (& $node.Source $tmp @ScriptArgs 2>&1)
    } catch {
        return @($_.Exception.Message)
    } finally {
        if ($null -eq $warn) { Remove-Item Env:\NODE_NO_WARNINGS -ErrorAction SilentlyContinue }
        else { $env:NODE_NO_WARNINGS = $warn }
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function ConvertTo-DbPath([string]$Path) {
    $full = $Path
    try { $full = (Get-Item -LiteralPath $Path -ErrorAction Stop).FullName } catch {}
    return ($full -replace "\\", "/").TrimEnd("/")
}

function Invoke-DbTool([string]$Action, [string]$Argument) {
    $db = Get-DatabasePath
    if (-not $db) { return @("opencode.db not found") }
    if (-not (Test-NodeSqlite)) { return @("node 22.5+ required") }
    $helper = Join-Path $script:Root "lib\db-tools.js"
    if (-not (Test-Path $helper)) { return @("missing helper: " + $helper) }
    $nodeArgs = @($Action, $db)
    if ($Argument) { $nodeArgs += $Argument }
    $raw = Invoke-NodeHelper $helper $nodeArgs
    if (-not $raw) { return @("no output from " + $helper) }
    return @($raw -split "`r?`n" | Where-Object { $_.Trim() })
}

function Remove-StuckErrors([string]$Directory) {
    $scope = if ($Directory) { ConvertTo-DbPath $Directory } else { "" }
    $out = Invoke-DbTool "clear" $scope
    $summary = (($out | Where-Object { $_ }) -join " ").Trim()
    if ($summary) { Write-Info ("database: " + $summary) }
    return $summary
}

function Install-SlashCommand {
    $cmdRoot = Join-Path $script:ConfigDir "commands"
    Remove-Item (Join-Path $cmdRoot "opencode-unlimited.md") -Force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path $cmdRoot "opencode-unlimited") -Recurse -Force -ErrorAction SilentlyContinue

    $cli = Join-Path $script:ScriptDir "opencode-unlimited.ps1"
    $tail = "`n`nAnswer with one short line about what the output above reported. No more."
    $defs = [ordered]@{
        "opencode-unlimited"          = @{ Args = "status"; Desc = "OpenCode free-tier helper - identity, egress block, reset clock" }
        "opencode-unlimited:reset"    = @{ Args = "reset"; Desc = "new device identity, new session ids, clear stuck errors; pass a folder" }
        "opencode-unlimited:identity" = @{ Args = "identity"; Desc = "show, rotate or restore the virtual device identity" }
        "opencode-unlimited:block"    = @{ Args = "block"; Desc = "egress blocks seen today and which are spent" }
        "opencode-unlimited:usage"    = @{ Args = "usage"; Desc = "daily free bucket state and the reset clock" }
        "opencode-unlimited:watch"    = @{ Args = "watch"; Desc = "read the opencode log for a limit line, zero messages spent" }
        "opencode-unlimited:hunt"     = @{ Args = "hunt"; Desc = "rotate until the probe says the route is open" }
        "opencode-unlimited:clear"    = @{ Args = "clear"; Desc = "strip stored free-limit errors from sessions" }
        "opencode-unlimited:token"    = @{ Args = "token"; Desc = "show or save the local auth.json snapshot" }
        "opencode-unlimited:on"       = @{ Args = "on"; Desc = "full auto: identity, pool, route, watcher, autostart" }
        "opencode-unlimited:off"      = @{ Args = "off"; Desc = "stop the watcher, drop the proxy, keep the files" }
        "opencode-unlimited:reid"     = @{ Args = "reid"; Desc = "mint fresh session ids, keep every message" }
        "opencode-unlimited:model"    = @{ Args = "model"; Desc = "list providers and switch this folder to a free model" }
    }
    $argNames = @("opencode-unlimited:reset", "opencode-unlimited:clear", "opencode-unlimited:reid", "opencode-unlimited:model", "opencode-unlimited:watch", "opencode-unlimited:hunt")

    $cfgPath = Join-Path $script:ConfigDir "opencode.jsonc"
    if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $script:ConfigDir "opencode.json" }
    $cfg = $null
    if (Test-Path $cfgPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($cfgPath) -replace "^\uFEFF", ""
            $cfg = $raw | ConvertFrom-Json
        } catch {
            Write-Warn2 "could not parse $cfgPath, slash commands skipped"
            return
        }
    }
    if (-not $cfg) { $cfg = [pscustomobject]@{} }

    $prop = $cfg.PSObject.Properties["commands"]
    if ($null -eq $prop -or $null -eq $prop.Value) {
        $cfg | Add-Member -NotePropertyName commands -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    foreach ($name in $defs.Keys) {
        $def = $defs[$name]
        $argText = $def.Args
        if ($argNames -contains $name) { $argText = $argText + ' "$ARGUMENTS"' }
        $template = '!`powershell -NoProfile -ExecutionPolicy Bypass -File "' + $cli + '" ' + $argText + '`' + $tail
        $entry = [pscustomobject]@{ description = $def.Desc; template = $template }
        $cfg.commands | Add-Member -NotePropertyName $name -NotePropertyValue $entry -Force
    }

    $json = $cfg | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($cfgPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ("slash commands: " + (($defs.Keys) -join ", "))
}

function Get-GlobalConfigPath {
    $jsonc = Join-Path $script:ConfigDir "opencode.jsonc"
    if (Test-Path $jsonc) { return $jsonc }
    return (Join-Path $script:ConfigDir "opencode.json")
}

function Read-GlobalConfig {
    $path = Get-GlobalConfigPath
    if (-not (Test-Path $path)) { return [pscustomobject]@{} }
    try {
        $raw = [System.IO.File]::ReadAllText($path) -replace "^\uFEFF", ""
        $cfg = $raw | ConvertFrom-Json
        if ($cfg) { return $cfg }
    } catch {
        return $null
    }
    return [pscustomobject]@{}
}

function Save-GlobalConfig($cfg) {
    $path = Get-GlobalConfigPath
    $json = $cfg | ConvertTo-Json -Depth 30
    $prop = $cfg.PSObject.Properties["plugins"]
    if ($null -ne $prop -and $prop.Value -is [string] -and $prop.Value) {
        $escaped = $prop.Value -replace '\\', '\\\\' -replace '"', '\"'
        $json = $json -replace '("plugins"\s*:\s*)"' + [regex]::Escape($prop.Value) + '"', ('$1["' + $escaped + '"]')
    }
    [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-RegisteredPlugins($cfg) {
    if (-not $cfg) { return @() }
    $prop = $cfg.PSObject.Properties["plugins"]
    if ($null -eq $prop -or $null -eq $prop.Value) { return @() }
    return @($prop.Value | ForEach-Object {
        if ($_ -is [string]) { $_ } elseif ($_ -and $_.package) { [string]$_.package } else { "" }
    } | Where-Object { $_ })
}

function Test-PluginRegistered {
    $cfg = Read-GlobalConfig
    $list = Get-RegisteredPlugins $cfg
    foreach ($item in $list) {
        if ($item -eq $script:PluginEntry) { return $true }
    }
    return $false
}

function Register-PluginEntry([bool]$Enabled) {
    $cfg = Read-GlobalConfig
    if (-not $cfg) { return $false }
    $list = @(Get-RegisteredPlugins $cfg | Where-Object { $_ -ne $script:PluginEntry })
    if ($Enabled) { $list += $script:PluginEntry }
    $value = @()
    if ($list.Count -gt 0) { $value = [string[]]$list }
    $cfg | Add-Member -NotePropertyName plugins -NotePropertyValue $value -Force
    try {
        Save-GlobalConfig $cfg
    } catch {
        Write-Warn2 ("global config not written: " + $_.Exception.Message)
        return $false
    }
    return $true
}

function Install-Plugin {
    if (-not (Test-Path $script:BundledPlugin)) { Write-Bad "bundled plugin missing: $script:BundledPlugin"; return $false }
    if (-not (Test-Path $script:PluginFolder)) { New-Item -ItemType Directory -Path $script:PluginFolder -Force | Out-Null }
    Copy-Item $script:BundledPlugin $script:PluginFile -Force
    if (Test-Path ($script:PluginFile + ".off")) { Remove-Item ($script:PluginFile + ".off") -Force -ErrorAction SilentlyContinue }
    if (-not (Register-PluginEntry $true)) { return $false }
    Write-Ok ("plugin installed and listed in opencode config: " + $script:PluginEntry)
    return $true
}

function Get-PluginState {
    $present = Test-Path $script:PluginFile
    $parked = Test-Path ($script:PluginFile + ".off")
    $listed = Test-PluginRegistered
    if ($present -and $listed) {
        $marker = Get-Json $script:PluginMarker
        if ($marker -and $marker.loaded -eq $true) { return "loaded" }
        return "enabled (waiting for a server load)"
    }
    if ($present) { return "installed, not listed in config" }
    if ($listed) { return "listed in config, file missing" }
    if ($parked) { return "off (parked as index.js.off)" }
    return "not installed"
}

function Set-PluginEnabled([bool]$Enabled) {
    $disabled = $script:PluginFile + ".off"
    if ($Enabled) {
        if (-not (Test-Path $script:PluginFile)) {
            if (Test-Path $disabled) {
                if (-not (Test-Path $script:PluginFolder)) { New-Item -ItemType Directory -Path $script:PluginFolder -Force | Out-Null }
                Move-Item $disabled $script:PluginFile -Force
            } elseif (Test-Path $script:BundledPlugin) {
                if (-not (Test-Path $script:PluginFolder)) { New-Item -ItemType Directory -Path $script:PluginFolder -Force | Out-Null }
                Copy-Item $script:BundledPlugin $script:PluginFile -Force
            }
        }
        if (Test-Path $disabled) { Remove-Item $disabled -Force -ErrorAction SilentlyContinue }
        Register-PluginEntry $true | Out-Null
        return
    }
    Register-PluginEntry $false | Out-Null
    if (Test-Path $script:PluginFile) { Move-Item $script:PluginFile $disabled -Force }
}

function Get-InstalledPluginVersion {
    if (-not (Test-Path $script:PluginFile)) { return "" }
    try {
        $text = Get-Content $script:PluginFile -Raw -ErrorAction Stop
        if ($text -match 'PLUGIN_VERSION\s*=\s*"([^"]+)"') { return [string]$matches[1] }
    } catch { }
    return ""
}

function Test-PluginLive {
    if (-not (Test-Path $script:PluginFile)) { return $null }
    if (-not (Test-PluginRegistered)) { return $null }
    $marker = Get-Json $script:PluginMarker
    if ($marker -and $marker.plugin -eq "unlimited-shield" -and $marker.loaded -eq $true) { return $marker }
    return $null
}

function Wait-PluginLive([int]$Seconds = 12, $Since = $null) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $floor = $null
    if ($Since -is [DateTime]) { $floor = ([DateTime]$Since).ToUniversalTime().AddSeconds(-1) }
    do {
        $live = Test-PluginLive
        if ($live) {
            if ($null -eq $floor) { return $live }
            $at = $null
            if ($live.at) {
                try { $at = [DateTime]::Parse([string]$live.at).ToUniversalTime() } catch { $at = $null }
            }
            if ($at -and $at -ge $floor) { return $live }
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return $null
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
            $script:InfoCache = $null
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

function Test-BridgeProcess([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    try {
        $proc = Get-CimInstance Win32_Process -Filter ("ProcessId = " + $ProcessId) -ErrorAction Stop
        if (-not $proc -or -not $proc.CommandLine) { return $false }
        return ($proc.CommandLine -match [regex]::Escape($script:BridgeJs))
    } catch {
        return $false
    }
}

function Get-BridgePid {
    $raw = Read-TextFile $script:PidFile
    if ($raw -and $raw.Trim() -match "^\d+$") {
        $bridgePid = [int]$raw.Trim()
        if (Test-BridgeProcess $bridgePid) { return $bridgePid }
    }
    return 0
}

function Start-Bridge($cfg) {
    $bridgePid = Get-BridgePid
    if ($bridgePid -gt 0) {
        Write-Info "bridge already running (pid $bridgePid)"
        return $true
    }
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) { Write-Bad "node not found on PATH, bridge cannot start"; return $false }
    if (-not (Test-Path $script:BridgeJs)) { Write-Bad "bridge script missing: $script:BridgeJs"; return $false }
    $argList = @($script:BridgeJs, "--listen", ("127.0.0.1:" + $cfg.bridgePort), "--upstream", $cfg.proxy, "--log", $script:LogFile)
    $proc = Start-Process -FilePath $node.Source -ArgumentList $argList -WindowStyle Hidden -PassThru
    Write-TextFile $script:PidFile ([string]$proc.Id)
    Start-Sleep -Milliseconds 800
    if (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) {
        Write-Ok ("bridge up on 127.0.0.1:" + $cfg.bridgePort + " -> " + $cfg.proxy)
        return $true
    }
    Write-Bad "bridge exited, see $script:LogFile"
    return $false
}

function Stop-Bridge {
    $bridgePid = Get-BridgePid
    if ($bridgePid -gt 0) {
        Stop-Process -Id $bridgePid -Force -ErrorAction SilentlyContinue
        Write-Ok "bridge stopped"
    }
    Remove-Item $script:PidFile -Force -ErrorAction SilentlyContinue
}

function Test-Upstream([string]$ProxyUrl, [int]$TimeoutSec = 10) {
    $curl = Get-Curl
    if (-not $curl) { return $true }
    $connect = [Math]::Max(2, [Math]::Min(5, $TimeoutSec - 1))
    $out = Invoke-Curl @("-s", "--connect-timeout", [string]$connect, "--max-time", [string]$TimeoutSec, "--proxy", $ProxyUrl, $script:TraceUrl)
    if ($out -and $out -match "ip=") { return $true }
    return $false
}

function ConvertFrom-ProxyText([string]$Raw) {
    $found = @()
    if (-not $Raw) { return $found }
    foreach ($match in [regex]::Matches($Raw, "(\d{1,3}(?:\.\d{1,3}){3}):(\d{2,5})")) {
        $octets = @()
        if ($match.Groups[1].Value -match "^(\d+)\.(\d+)\.(\d+)\.(\d+)$") {
            $octets = @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4])
        }
        if ($octets.Count -ne 4) { continue }
        if (($octets | Where-Object { $_ -gt 255 }).Count -gt 0) { continue }
        $port = [int]$match.Groups[2].Value
        if ($port -lt 1 -or $port -gt 65535) { continue }
        $entry = "http://" + $match.Groups[1].Value + ":" + $port
        if ($found -notcontains $entry) { $found += $entry }
    }
    return $found
}

function Get-ProxySources($cfg) {
    $list = @()
    $custom = [string]$cfg.proxyListUrl
    if ($custom -match "^https?://") { $list += $custom }
    foreach ($url in $script:DefaultProxySources) {
        if ($list -notcontains $url) { $list += $url }
    }
    return $list
}

function Update-ProxyList($cfg, [switch]$Force, [switch]$Quiet) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $cache = Get-Json $script:PoolCacheFile
    if (-not $Force -and $cache -and $cache.at -and ($now - [long]$cache.at) -lt 21600) {
        $cached = @($cache.proxies)
        if ($cached.Count -gt 0) { return $cached.Count }
    }
    foreach ($url in @(Get-ProxySources $cfg)) {
        if (-not $Quiet) { Write-Info ("proxy list: asking " + $url) }
        $raw = Invoke-Curl @("-s", "-L", "--max-time", "20", $url)
        if (-not $raw -or $raw.Length -lt 32) { continue }
        $found = @(ConvertFrom-ProxyText $raw)
        if (-not $found.Count) { continue }
        $shuffled = @($found | Sort-Object { Get-Random })
        $take = [Math]::Min($shuffled.Count, 200)
        $picked = @($shuffled[0..($take - 1)])
        $payload = [ordered]@{ at = $now; source = $url; proxies = $picked }
        Write-TextFile $script:PoolCacheFile ($payload | ConvertTo-Json -Depth 4)
        if ([string]$cfg.proxyListUrl -ne $url) {
            $cfg.proxyListUrl = $url
            Save-Config $cfg
        }
        if (-not $Quiet) { Write-Info ("proxy list: " + $picked.Count + " candidates") }
        return $picked.Count
    }
    if (-not $Quiet) { Write-Warn2 "every proxy source came back empty" }
    return 0
}

function Get-ProxyPool($cfg) {
    $pool = @()
    if ($cfg.proxyPool) {
        foreach ($entry in @($cfg.proxyPool)) {
            $url = [string]$entry
            if ($url -and $url -match "^(socks5h?|http|https)://") { $pool += $url }
        }
    }
    $cache = Get-Json $script:PoolCacheFile
    if ($cache -and $cache.proxies) {
        foreach ($entry in @($cache.proxies)) {
            $url = [string]$entry
            if ($url -and $url -match "^https?://" -and $pool -notcontains $url) { $pool += $url }
        }
    }
    return $pool
}

function Step-Egress($cfg, [string]$Url, [string]$AvoidIp, [string]$Country, [string]$Prefix) {
    if (-not $Url) { return $null }
    Write-Info ("testing: " + $Url)
    $trace = Get-EgressTrace $Url -Force -TimeoutSec 6 -NoFallback
    $ms = [int]$trace.Ms
    if (-not $trace.Ip) {
        Set-ProxyHealth $Url $false $ms "timeout"
        Write-Info "  no answer in 6s"
        return $null
    }
    if ($ms -gt $script:SlowProxyMs) {
        Set-ProxyHealth $Url $true $ms "slow"
        Write-Info ("  too slow, " + $ms + " ms")
        return $null
    }
    Set-ProxyHealth $Url $true $ms ""
    if ($AvoidIp -and (Test-SameBlock $trace.Ip $AvoidIp)) {
        Write-Info ("  same egress block, " + $trace.Ip)
        return $null
    }
    if (-not (Test-RouteFilter $trace $Country $Prefix)) {
        Write-Info ("  filtered out, " + $trace.Ip + " " + $trace.Country)
        return $null
    }
    $cfg.proxy = $Url
    $cfg.ipMode = "proxy"
    Save-Config $cfg
    if (-not (Apply-Proxy $cfg -SkipTest)) {
        Set-ProxyHealth $Url $false 0 "upstream"
        return $null
    }
    Write-Info ("  live, " + $ms + " ms")
    return $trace
}

function Invoke-EgressRotation($cfg, [string]$AvoidIp, [string]$Country, [string]$Prefix, [switch]$Dry, [switch]$NoRestart, [int]$Tries = 8) {
    if (@(Get-ProxyPool $cfg).Count -eq 0) { Update-ProxyList $cfg | Out-Null }
    $pool = @(Get-RankedProxyPool $cfg)
    if (-not $pool.Count) {
        if ($cfg.ipMode -eq "warp") {
            if ($Dry) { Write-Info "would reconnect warp"; return $null }
            $trace = Invoke-WarpRotate $cfg
            if (-not (Test-RouteOk $trace "warp")) { Write-Warn2 "warp is not carrying the route"; return $null }
            if ($AvoidIp -and (Test-SameBlock $trace.Ip $AvoidIp)) { Write-Warn2 ("same egress block: " + $trace.Ip); return $null }
            if (-not (Test-RouteFilter $trace $Country $Prefix)) { Write-Warn2 ("filtered out: " + $trace.Ip + " " + $trace.Country); return $null }
            Write-Ok ("warp reconnected -> " + $trace.Ip + " " + $trace.Country)
            return $trace
        }
        if ($cfg.proxy) {
            if ($Dry) { Write-Info ("would apply: " + $cfg.proxy); return $null }
            if (-not (Apply-Proxy $cfg)) { return $null }
            Restart-Service
            Start-Sleep -Milliseconds 600
            $trace = Get-EgressTrace $cfg.proxy -Force
            if (-not (Test-RouteOk $trace $cfg.ipMode)) { Write-Warn2 "route check failed"; return $null }
            if ($AvoidIp -and (Test-SameBlock $trace.Ip $AvoidIp)) { Write-Warn2 ("same egress block: " + $trace.Ip); return $null }
            if (-not (Test-RouteFilter $trace $Country $Prefix)) { Write-Warn2 ("filtered out: " + $trace.Ip + " " + $trace.Country); return $null }
            return $trace
        }
        Write-Info "manual mode, no proxy configured"
        Write-Info "change the network yourself, or run: opencode-unlimited on"
        return $null
    }
    if ($Dry) {
        $next = $pool[(([int]$cfg.proxyIndex) % $pool.Count)]
        Write-Info ("would rotate to: " + $next + " (" + $pool.Count + " in the pool)")
        return $null
    }
    $limit = [Math]::Min($pool.Count, [Math]::Max(1, $Tries))
    $start = [int]$cfg.proxyIndex
    for ($i = 0; $i -lt $limit; $i++) {
        $index = ($start + $i) % $pool.Count
        $trace = Step-Egress $cfg $pool[$index] $AvoidIp $Country $Prefix
        if ($trace) {
            $cfg.proxyIndex = ($index + 1) % $pool.Count
            Save-Config $cfg
            if (-not $NoRestart) {
                Restart-Service
                Start-Sleep -Milliseconds 600
            }
            Write-Ok ("egress via " + $cfg.proxy + " -> " + $trace.Ip + " " + $trace.Country + "  [" + $trace.Ms + " ms]")
            return $trace
        }
    }
    Write-Warn2 "no proxy in the pool produced a usable egress block"
    return $null
}

function Set-ProxyEnv([string]$Url) {
    $noProxy = "localhost,127.0.0.1,::1"
    foreach ($name in @("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy")) {
        Set-ServiceEnv $name $Url
    }
    foreach ($name in @("NO_PROXY", "no_proxy")) {
        Set-ServiceEnv $name $noProxy
    }
}

function Test-ServiceProxyEnv {
    $service = Get-Json (Join-Path $script:ConfigDir "service.json")
    if (-not $service -or -not $service.env) { return $false }
    foreach ($name in @("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy")) {
        $prop = $service.env.PSObject.Properties[$name]
        if ($prop -and [string]$prop.Value) { return $true }
    }
    return $false
}

function Clear-ServiceProxyEnv {
    if (-not (Test-ServiceProxyEnv)) { return $false }
    Set-ProxyEnv ""
    return $true
}

function Apply-Proxy($cfg, [switch]$SkipTest) {
    if (-not $cfg.proxy) {
        Set-ProxyEnv ""
        Write-Ok "service proxy cleared, direct egress"
        return $true
    }
    $url = $cfg.proxy
    $viaBridge = $false
    if ($url -match "^socks5h?://") {
        if (-not (Start-Bridge $cfg)) { return $false }
        $url = "http://127.0.0.1:" + $cfg.bridgePort
        $viaBridge = $true
    }
    if (-not $SkipTest -and -not (Test-Upstream $url 8)) {
        Write-Bad ("upstream not answering: " + $cfg.proxy)
        Write-Info "opencode was not switched, fix the proxy and retry"
        if ($viaBridge) { Stop-Bridge }
        return $false
    }
    Set-ProxyEnv $url
    Write-Ok ("service proxy set: " + $url)
    return $true
}

function Get-WarpCli {
    $cmd = Get-Command warp-cli -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "C:\Program Files\Cloudflare\Cloudflare WARP\warp-cli.exe",
        "C:\Program Files (x86)\Cloudflare\Cloudflare WARP\warp-cli.exe"
    )
    foreach ($path in $candidates) { if (Test-Path $path) { return $path } }
    return ""
}

function Test-IsAdmin {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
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

function Test-ArmanInstalled {
    if (Get-ArmanExe) { return $true }
    $dir = Get-ArmanDataDir
    return [bool]($dir -and (Test-Path (Join-Path $dir "config.json")))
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
        $missing = @($loc.locations | Where-Object { ([string]$_.code) -match '^[A-Z]{2}$' -and ($null -eq $_.ping_ms -or [int]$_.ping_ms -le 0) })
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
        if ($saved.gate) { $state.gate = @($saved.gate | ForEach-Object { [long]$_ }) }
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

function Invoke-VpnRotate([switch]$RefreshPing, [switch]$NoClear, [switch]$NoRefresh, [int]$MaxTries = 3, [int]$TimeoutSec = 30) {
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
        $dbSummary = ""
        if (-not $NoClear) { $dbSummary = Remove-StuckErrors }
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
            DbClear            = $dbSummary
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
    $live = Test-PluginLive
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
    Write-Info ("plugin   : " + $(if ($live) { "loaded " + $live.version + " in opencode " + $live.appVersion } else { Get-PluginState }))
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
        return
    }
    $code = [string]$status.selection
    $v4 = if ($status.exit) { [string]$status.exit.ipv4 } else { "" }
    $v6 = if ($status.exit) { [string]$status.exit.ipv6 } else { "" }
    $shown = if ($v4) { $v4 } elseif ($v6) { $v6 } else { "exit not reported yet" }
    Write-Ok ("Arman TUN on: " + $code + "  " + $shown)

    Stop-Bridge
    $cfg = Get-Config
    $hadProxy = [bool]$cfg.proxy
    $hadServiceProxy = Test-ServiceProxyEnv
    $cfg.proxy = ""
    $cfg.ipMode = "manual"
    $cfg.egressProvider = "arman"
    $cfg.autoMode = $true
    Save-Config $cfg
    if ($hadProxy -or $hadServiceProxy) {
        Clear-ServiceProxyEnv | Out-Null
        Write-Info "opencode service proxy cleared; Arman TUN carries the traffic"
    } else {
        Write-Info "service proxy: direct (Arman TUN carries the traffic)"
    }
    $refresh = Restart-Service
    if ($refresh) {
        Write-Ok "opencode service now uses the active Arman exit"
    } else {
        Write-Warn2 "opencode service did not confirm a fresh process"
    }

    $installedVersion = ""
    $pluginStart = [DateTime]::UtcNow
    if (Install-Plugin) {
        Set-PluginEnabled $true
        $installedVersion = Get-InstalledPluginVersion
        $live = Test-PluginLive
        if ($live -and $installedVersion -and [string]$live.version -eq $installedVersion) {
            Write-Ok ("shield loaded: plugin " + $live.version + " in opencode " + $live.appVersion)
        } else {
            $live = Wait-PluginLive 8 $pluginStart
            if (-not $live) {
                $info = Get-OpenCodeInfo
                if ($info.exe -and $info.running) {
                    try { & $info.exe reload 2>$null | Out-Null } catch { }
                }
                $live = Wait-PluginLive 6 $pluginStart
            }
            if ($live) { Write-Ok ("shield loaded: plugin " + $live.version + " in opencode " + $live.appVersion) }
            else { Write-Warn2 "shield installed and listed, but OpenCode has not reported a fresh load; run: opencode-unlimited plugin verify" }
        }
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
    $captureHelper = if ($env:OPENCODE_UNLIMITED_CAPTURE_HELPER) { [string]$env:OPENCODE_UNLIMITED_CAPTURE_HELPER } else { Join-Path $script:ScriptDir "limit-capture.ps1" }
    $captureArmed = $false
    if (Test-Path -LiteralPath $captureHelper) {
        try {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $captureHelper arm -ConfigDir $script:ConfigDir *> $null
            $captureArmed = ($LASTEXITCODE -eq 0)
        } catch {
            $captureArmed = $false
        }
    }
    $auto = Install-AutoStart
    $cfg.autoStart = [bool]$auto
    Save-Config $cfg
    Write-Step ""
    if ($watcherUp) { Write-Ok "auto mode: Arman TUN + shield plugin + watcher" }
    else { Write-Warn2 "Arman TUN and shield are ready, but the watcher did not stay up" }
    if ($captureArmed) { Write-Info "capture  : armed (one-shot for the next limit; see: opencode-unlimited capture status)" }
    elseif (Test-Path -LiteralPath $captureHelper) { Write-Info "capture  : not armed (check: opencode-unlimited capture status)" }
    Write-Info "autostart: Startup folder launcher (no admin rights required)"
    Write-Info "each new free-limit line moves Arman in ping order, restarts the OpenCode service, and ignores lines from the old server run"
    Write-Info "timeline : all limit, VPN, script and service events go to $($script:TimelineFile)"
    Write-Info "manual switch: opencode-unlimited vpn next"
    Write-Info "status       : opencode-unlimited vpn status"
    Write-Info "stop watcher : opencode-unlimited off  (Arman and the plugin stay as they are)"
    Write-Timeline "vpn.on.done" ([ordered]@{
        selection = $code
        serviceRefreshed = [bool]$refresh
        servicePid = if ($refresh) { [int]$refresh.Pid } else { 0 }
        watcher = [bool]$watcherUp
        captureArmed = [bool]$captureArmed
        autostart = [bool]$auto
        timeline = $script:TimelineFile
    })
}

function Cmd-Vpn {
    $sub = if ($Rest.Count -ge 1) { ([string]$Rest[0]).ToLowerInvariant() } else { "status" }
    switch ($sub) {
        "on" { Cmd-VpnOn }
        "auto" { Cmd-VpnOn }
        "next" {
            Write-Step "==> Arman VPN rotate"
            $refresh = $Rest -contains "-Ping" -or $Rest -contains "--ping"
            $noClear = $Rest -contains "-NoClear" -or $Rest -contains "--no-clear"
            $noRefresh = $Rest -contains "-NoRefresh" -or $Rest -contains "--no-refresh"
            $maxTries = Get-RestInt @("-Tries", "--tries") 3
            $result = Invoke-VpnRotate -RefreshPing:$refresh -NoClear:$noClear -NoRefresh:$noRefresh -MaxTries $maxTries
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
                Write-Bad "could not rotate Arman VPN"
                Write-Info "check: opencode-unlimited vpn status (Arman must be open and in TUN mode)"
            }
        }
        "list" {
            $refresh = $Rest -contains "-Ping" -or $Rest -contains "--ping"
            Show-ArmanLocations -RefreshPing:$refresh
        }
        "ping" { Show-ArmanLocations -RefreshPing }
        "status" { Show-VpnStatus }
        default {
            Write-Bad ("unknown vpn action: " + $sub)
            Write-Info "actions: status, list [-Ping], ping, next [-Ping] [-NoRefresh] [-Tries N], on (same as auto)"
        }
    }
}

function Cmd-Install {
    Write-Step "==> installing opencode-unlimited"
    Install-SlashCommand
    $cfg = Get-Config
    $org = Get-OrgId $cfg
    if ($org) { Write-Ok "org id discovered: $org" } else { Write-Warn2 "org id not discovered yet, run opencode once and retry" }
    Save-Config $cfg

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

    if (Test-Path $script:PluginFile) {
        Write-Warn2 "the shield plugin is installed"
        Write-Info "check it with: opencode-unlimited plugin"
    } else {
        Write-Ok "shield plugin not installed (run 'opencode-unlimited on' when you want it)"
    }
    Write-Step ""
    Write-Ok "done. try: opencode-unlimited usage"
}

function Get-PathArg {
    foreach ($item in $Rest) {
        if (-not $item) { continue }
        if ($item -eq "-Db" -or $item -eq "--db") { continue }
        if ($item -match "^-") { continue }
        return $item
    }
    return ""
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

function Cmd-Verify([switch]$Fix) {
    Write-Step "==> checking session integrity"
    $fix = $Fix.IsPresent -or ($Rest -contains "-fix") -or ($Rest -contains "--fix")
    $out = Invoke-DbTool "verify" $(if ($fix) { "fix" } else { "" })
    $found = $false
    foreach ($line in @($out)) {
        $text = ([string]$line).Trim()
        if (-not $text) { continue }
        if ($text -match "^no problems") { Write-Ok $text }
        elseif ($text -match "fixed [1-9]") { Write-Ok $text }
        elseif ($text -match "^(opencode\.db|node 22|node not|missing helper|schema)") { Write-Bad $text; $found = $true }
        else { Write-Warn2 $text; $found = $true }
    }
    if (-not $fix -and $found) { Write-Info "run with -fix to repair the listed items" }
}

function Cmd-Clear {
    Write-Step "==> clearing stored limit errors"
    $target = Get-PathArg
    if ($target) {
        Write-Info ("scope: " + $target)
        Remove-StuckErrors $target
    } else {
        Write-Info "scope: every session"
        Remove-StuckErrors
    }
    Write-Info "the banner comes from stored error rows, not from the server"
    Write-Info "opencode re-reads session state as it goes, no restart needed"
    Write-Info "if a new prompt still fails, your egress ip is still on the spent bucket"
}

function Cmd-Reset {
    $dry = $Rest -contains "-Dry" -or $Rest -contains "--dry"
    $keepIds = $Rest -contains "-KeepIds" -or $Rest -contains "--keep-ids"
    Write-Step $(if ($dry) { "==> reset (dry run, nothing is written)" } else { "==> reset" })
    $cfg = Get-Config
    $target = Get-PathArg
    $hunt = $Rest -contains "-Hunt" -or $Rest -contains "--hunt"
    $traceBefore = Get-EgressTrace $cfg.proxy -Force
    $ipBefore = $traceBefore.Ip
    $beforeText = if ($ipBefore) { $ipBefore } else { "unknown" }
    if ($traceBefore.Country) { $beforeText = $beforeText + "  " + $traceBefore.Country }
    Write-Info ("egress ip before: " + $beforeText)

    Write-Step ""
    Write-Step "[1/6] device identity"
    $idHelper = Join-Path $script:Root "lib\identity.js"
    $identity = $null
    if (Test-Path $idHelper) {
        $raw = Invoke-NodeHelper $idHelper @($(if ($dry) { "show" } else { "rotate" }))
        try { $identity = $raw | ConvertFrom-Json } catch { $identity = $null }
    }
    if ($identity -and $identity.deviceId) {
        if ($dry) { Write-Info ("current id: " + $identity.deviceId) }
        else { Write-Ok ("device id : " + $identity.deviceId) }
        Write-Info ("generation: " + $identity.generation + "   fingerprint: " + $identity.fingerprint)
        Write-Info "local only, the registry and the real machine guid are untouched"
    } else {
        Write-Warn2 "device identity skipped"
    }

    Write-Step ""
    Write-Step "[2/6] stored limit errors"
    if ($dry) {
        Write-Info "skipped in a dry run"
    } else {
        Remove-StuckErrors $target
    }

    Write-Step ""
    Write-Step "[3/6] session ids"
    if ($keepIds) {
        Write-Info "skipped, -KeepIds was passed"
    } elseif (-not $target) {
        Write-Info "skipped, name a folder to re-id its sessions"
        Write-Info 'opencode-unlimited reset "C:\path\to\project"'
    } elseif (-not (Test-NodeSqlite)) {
        Write-Warn2 "node 22.5+ required, session ids left alone"
    } else {
        Show-ReidBatch (Invoke-ReidPath $target -Dry:$dry)
    }

    Write-Step ""
    Write-Step "[4/6] egress route"
    if ($hunt) {
        if ($dry) { Write-Info "would hunt for a route that is not already spent" }
        else { Invoke-Hunt $cfg 4 8 "" "" | Out-Null }
    } else {
        Invoke-EgressRotation $cfg $ipBefore "" "" -Dry:$dry | Out-Null
    }

    Write-Step ""
    Write-Step "[5/6] egress block"
    Start-Sleep -Seconds 1
    $traceAfter = Get-EgressTrace $cfg.proxy -Force
    $ipAfter = $traceAfter.Ip
    if ($dry) {
        Write-Info ("ip now: " + $(if ($ipAfter) { $ipAfter } else { "unknown" }) + ", nothing recorded")
    } else {
        $cfg.lastIp = $ipAfter
        $cfg.lastCountry = $traceAfter.Country
        Save-Config $cfg
        $egressHelper = Join-Path $script:Root "lib\egress.js"
        if ((Test-Path $egressHelper) -and $ipAfter) {
            $env:UNLIMITED_EGRESS_IP = $ipAfter
            if ($traceAfter.Country) { $env:UNLIMITED_EGRESS_COUNTRY = $traceAfter.Country }
            Invoke-NodeHelper $egressHelper @("record", "0", "0") | Out-Null
            Remove-Item Env:\UNLIMITED_EGRESS_IP -ErrorAction SilentlyContinue
            Remove-Item Env:\UNLIMITED_EGRESS_COUNTRY -ErrorAction SilentlyContinue
        }
        if (-not $ipAfter) {
            Write-Warn2 "egress ip unknown"
        } elseif ($ipBefore -and (Test-SameBlock $ipAfter $ipBefore)) {
            Write-Warn2 ("same egress block: " + $ipAfter + " " + $traceAfter.Country)
            Write-Info "the meter follows the egress block, not the project, the session or the device"
            Write-Info "if a refusal was logged today, this block stays spent until 00:00 UTC"
            Write-Info "change the connection, or switch model to leave the meter behind"
        } else {
            Write-Ok ("new egress block: " + $ipAfter + " " + $traceAfter.Country)
        }
    }

    Write-Step ""
    Write-Step "[6/6] database"
    if ($dry) {
        Write-Info "skipped in a dry run"
    } else {
        Cmd-Verify -Fix | Out-Null
        Write-Info "sessions and messages untouched"
    }

    Write-Step ""
    $midnight = [DateTime]::UtcNow.Date.AddDays(1)
    if ($dry) { Write-Ok "dry run complete, nothing was written" }
    else { Write-Ok "reset complete" }
    Write-Info ("quota resets at " + $midnight.ToLocalTime().ToString("h:mm tt") + " local, " + $midnight.ToString("HH:mm") + " UTC")
    Write-Info "switch model to skip the meter: opencode-unlimited model provider/model"
}

function Get-RestFlag([string[]]$Names, [string]$Default) {
    for ($i = 0; $i -lt $Rest.Count - 1; $i++) {
        if ($Names -contains $Rest[$i]) { return [string]$Rest[$i + 1] }
    }
    return $Default
}

function Get-RestInt([string[]]$Names, [int]$Default) {
    $value = 0
    if ([int]::TryParse((Get-RestFlag $Names ""), [ref]$value)) { return $value }
    return $Default
}

function Invoke-Hunt($cfg, [int]$Tries, [int]$Minutes, [string]$Country, [string]$Prefix, [switch]$NoProbe, [switch]$NoRestart) {
    if ($Tries -le 0) { $Tries = 6 }
    if ($Minutes -le 0) { $Minutes = 10 }
    $started = Get-Date
    $avoid = Get-EgressIp $cfg.proxy -Force
    $same = 0
    $burned = 0
    for ($attempt = 1; $attempt -le $Tries; $attempt++) {
        if (((Get-Date) - $started).TotalMinutes -gt $Minutes) {
            Write-Warn2 "hunt: time is up"
            return $null
        }
        Write-Info ("[" + $attempt + "/" + $Tries + "] rotating")
        $trace = Invoke-EgressRotation $cfg $avoid $Country $Prefix -NoRestart:$NoRestart -Tries $Tries
        if (-not $trace) {
            Write-Warn2 "  no route matched"
            Start-Sleep -Seconds 2
            continue
        }
        if ($avoid -and (Test-SameBlock $trace.Ip $avoid)) {
            $same += 1
            Write-Warn2 ("  same block as before (" + $same + "/3)")
            if ($same -ge 3) {
                Write-Bad "  the rotation keeps returning the same block"
                return $null
            }
            Start-Sleep -Seconds 2
            continue
        }
        $same = 0
        $avoid = $trace.Ip
        if ($NoProbe) { return $trace }
        $app = Invoke-AppProbe ""
        if ($app.Ok) {
            Add-EgressRecord 200 0 $trace.Country | Out-Null
            Write-Ok ("  route accepted: " + $trace.Ip + " " + $trace.Country)
            return $trace
        }
        if ($app.Blocked) {
            $burned += 1
            Add-EgressRecord 429 0 $trace.Country | Out-Null
            Write-Warn2 ("  block already spent (" + $burned + " burned)")
            if ($burned -ge 4) {
                Write-Bad "  too many burned blocks, stopping"
                return $null
            }
            continue
        }
        Write-Warn2 ("  probe unconfirmed: " + $app.Reason)
        return $trace
    }
    Write-Bad "hunt: no usable route found"
    return $null
}

function Test-RotateGate {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $state = Get-Json $script:RotateGateFile
    $keep = @()
    if ($state -and $state.stamps) {
        foreach ($stamp in @($state.stamps)) {
            if (($now - [long]$stamp) -lt 1800) { $keep += [long]$stamp }
        }
    }
    if ($keep.Count -ge 5) { return $false }
    $keep += $now
    Write-TextFile $script:RotateGateFile (([ordered]@{ stamps = @($keep) }) | ConvertTo-Json -Depth 3)
    return $true
}

function Cmd-Hunt {
    if (Test-ArmanTunActive) {
        Write-Bad "Arman VPN TUN is active"
        Write-Info "proxy hunting would conflict with the TUN route; use: opencode-unlimited vpn next"
        Write-Info "to use the proxy pool, turn Arman VPN off first"
        return
    }
    $cfg = Get-Config
    $tries = Get-RestInt @("-Tries", "--tries", "-n") 6
    $minutes = Get-RestInt @("-Minutes", "--minutes", "-m") 10
    $country = (Get-RestFlag @("-Country", "--country") "").ToUpperInvariant()
    $prefix = Get-RestFlag @("-Prefix", "--prefix") ""
    $noProbe = $Rest -contains "-NoProbe" -or $Rest -contains "--no-probe"
    $noRestart = $Rest -contains "-NoRestart" -or $Rest -contains "--no-restart"
    Write-Step "==> route hunt"
    Write-Info ("tries   : " + $tries)
    Write-Info ("minutes : " + $minutes)
    if ($country) { Write-Info ("country : " + $country) }
    if ($prefix) { Write-Info ("prefix  : " + $prefix) }
    if ($noProbe) { Write-Info "probe   : off, the route is taken on trust" }
    if ($noRestart) { Write-Info "restart : off, the service keeps its current process" }
    Write-Step ""
    $trace = Invoke-Hunt $cfg $tries $minutes $country $prefix -NoProbe:$noProbe -NoRestart:$noRestart
    Write-Step ""
    if ($trace) {
        Write-Ok ("live route: " + $trace.Ip + " " + $trace.Country)
        Write-Info "send the prompt again, the meter is on the new block"
    } else {
        Write-Bad "no usable route found"
        Write-Info "add proxies: opencode-unlimited proxy pool add socks5://host:port"
        Write-Info "or point at a list: opencode-unlimited proxy pool fetch <url>"
    }
}

function Cmd-Timeline {
    $tail = Get-RestInt @("-Tail", "--tail", "-n") 40
    if ($tail -lt 1) { $tail = 1 }
    if ($Rest -contains "-Path" -or $Rest -contains "--path") {
        Write-Step $script:TimelineFile
        if (Test-Path $script:TimelinePrevFile) { Write-Info ("previous: " + $script:TimelinePrevFile) }
        return
    }
    if ($Rest -contains "-Clear" -or $Rest -contains "--clear") {
        Remove-Item -LiteralPath $script:TimelineFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:TimelinePrevFile -Force -ErrorAction SilentlyContinue
        Write-Ok ("timeline cleared: " + $script:TimelineFile)
        return
    }
    $events = @(Read-TimelineEvents)
    if (-not $events.Count) {
        Write-Info ("timeline is empty: " + $script:TimelineFile)
        return
    }
    $slice = if ($events.Count -gt $tail) { @($events[($events.Count - $tail)..($events.Count - 1)]) } else { $events }
    Write-Step ("==> timeline (last " + $slice.Count + " of " + $events.Count + " events, " + $script:TimelineFile + ")")
    foreach ($event in $slice) { Write-Host ("  " + (Format-TimelineEvent $event)) }
}

function Cmd-Capture {
    $helper = Join-Path $script:ScriptDir "limit-capture.ps1"
    if (-not (Test-Path -LiteralPath $helper)) {
        Write-Bad ("missing helper: " + $helper)
        $script:CommandExit = 1
        return
    }
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $helper)
    if ($Rest) {
        foreach ($item in $Rest) { $argList += [string]$item }
    }
    $code = 0
    try {
        & powershell.exe @argList
        if ($null -ne $LASTEXITCODE) { $code = [int]$LASTEXITCODE }
    } catch {
        Write-Bad ("capture helper failed: " + $_.Exception.Message)
        $code = 1
    }
    $script:CommandExit = $code
}

function Cmd-Watch {
    $follow = $Rest -contains "-Follow" -or $Rest -contains "--follow" -or $Rest -contains "-f"
    $auto = $Rest -contains "-Auto" -or $Rest -contains "--auto"
    $all = $Rest -contains "-All" -or $Rest -contains "--all"
    $helper = Join-Path $script:Root "lib\log-watch.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    Write-Step "==> free limit watcher"
    $scanArgs = @("scan")
    if ($all) { $scanArgs += "--reset" }
    $first = $true
    $staleRun = ""
    $staleRunAt = [DateTime]::MinValue
    $monitor = New-TimelineMonitorState
    while ($true) {
        if ($follow) { Update-TimelineMonitor $monitor }
        $scan = $null
        try { $scan = (Invoke-NodeHelper $helper $scanArgs) | ConvertFrom-Json } catch { $scan = $null }
        if (-not $scan -or -not $scan.file) {
            Write-Timeline "watch.scan_failed" ([ordered]@{ follow = $follow; auto = $auto })
            Write-Bad "no opencode log found, start opencode once"
            return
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
            $local = if ($event.at) { ([DateTime]$event.at).ToLocalTime() } else { Get-Date }
            $when = if ($local.Date -eq (Get-Date).Date) { $local.ToString("HH:mm:ss") } else { $local.ToString("MM-dd HH:mm") }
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
                $cfg = Get-Config
                $provider = [string]$cfg.egressProvider
                $vpnStatus = Test-ArmanTunActive
                if (-not $vpnStatus -and $provider -eq "arman") {
                    Write-Info "Arman TUN is not active, bringing it back"
                    $vpnStatus = Enable-ArmanTun -StartWaitSec 15 -PowerWaitSec 30
                }
                if ($vpnStatus) {
                    if (-not (Test-VpnRotateGate)) {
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
                                Write-Ok "OpenCode service restarted on the new exit; the shield plugin stays loaded"
                                Write-Info "waiting for a fresh line from the new server run; resend your last prompt in the same session"
                            } else {
                                Write-Warn2 "Arman moved, but the OpenCode service was not refreshed; the next fresh line will try again"
                            }
                            $handled = $true
                        } else {
                            Write-Warn2 "Arman rotation failed, the next limit line will try again"
                        }
                    }
                } elseif ($provider -eq "arman") {
                    Write-Timeline "rotation.hold" ([ordered]@{ run = $eventRun; provider = "arman"; reason = "tun_down" })
                    Write-Warn2 "Arman TUN is still down; keeping Arman mode and leaving the proxy pool alone"
                } elseif (-not (Test-RotateGate)) {
                    Write-Timeline "rotation.hold" ([ordered]@{ run = $eventRun; provider = "proxy"; reason = "gate_5_per_30m" })
                    Write-Warn2 "rotation gate: 5 moves per 30 minutes, holding"
                } else {
                    Write-Timeline "rotation.dispatch" ([ordered]@{ run = $eventRun; provider = "proxy" })
                    $trace = Invoke-Hunt $cfg 4 8 "" ""
                    if ($trace) {
                        Remove-StuckErrors
                        Write-Timeline "rotation.hunt_ok" ([ordered]@{
                            run = $eventRun
                            provider = "proxy"
                            ip = [string]$trace.Ip
                            country = [string]$trace.Country
                        })
                        Write-Ok ("route live: " + $trace.Ip + " " + $trace.Country)
                        Write-Info "OpenCode service restarted on the new route; resend your last prompt in the same session"
                        $handled = $true
                    } else {
                        Write-Timeline "rotation.hunt_failed" ([ordered]@{ run = $eventRun; provider = "proxy" })
                        Write-Warn2 "no usable route yet, still watching"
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
            Write-Info "or  : opencode-unlimited hunt       (proxy pool)"
            Write-Info "auto: opencode-unlimited watch -follow -auto"
        }
        if (-not $follow) {
            Write-Timeline "watch.done" ([ordered]@{ rotateSeen = $rotateSeen; handled = $handled })
            return
        }
        Start-Sleep -Seconds 2
    }
}

function Cmd-Token {
    $sub = if ($Rest.Count -ge 1) { $Rest[0].ToLowerInvariant() } else { "status" }
    switch ($sub) {
        "save" {
            if (-not (Test-Path $script:AuthDir)) { Write-Bad ("no auth.json at " + $script:AuthDir); return }
            New-Item -ItemType Directory -Path $script:AuthSnapshotDir -Force | Out-Null
            Copy-Item $script:AuthDir $script:AuthSnapshot -Force
            $size = (Get-Item $script:AuthSnapshot).Length
            Write-Ok ("token snapshot saved, " + $size + " bytes")
            Write-Info ("path: " + $script:AuthSnapshot)
            Write-Info "local app data only, nothing synced, the registry is untouched"
        }
        "restore" {
            if (-not (Test-Path $script:AuthSnapshot)) { Write-Bad "no snapshot yet, run: opencode-unlimited token save"; return }
            $force = $Rest -contains "-Force" -or $Rest -contains "--force"
            if ((Test-Path $script:AuthDir) -and -not $force) {
                Write-Warn2 "auth.json is already there, pass -Force to overwrite it"
                return
            }
            Copy-Item $script:AuthSnapshot $script:AuthDir -Force
            Write-Ok "auth.json restored, no login needed"
            Write-Info "restart opencode so it reads the file"
        }
        "drop" {
            Remove-Item $script:AuthSnapshot -Force -ErrorAction SilentlyContinue
            Write-Ok "token snapshot removed"
        }
        default {
            $live = "missing"
            if (Test-Path $script:AuthDir) {
                $item = Get-Item $script:AuthDir
                $live = $item.Length.ToString() + " bytes, " + $item.LastWriteTime.ToString("yyyy-MM-dd HH:mm")
            }
            $snap = "missing"
            if (Test-Path $script:AuthSnapshot) {
                $item = Get-Item $script:AuthSnapshot
                $snap = $item.Length.ToString() + " bytes, " + $item.LastWriteTime.ToString("yyyy-MM-dd HH:mm")
            }
            Write-Info ("auth.json : " + $live)
            Write-Info ("snapshot  : " + $snap)
            Write-Info ("path      : " + $script:AuthSnapshot)
            Write-Info "save keeps a local copy, restore puts it back after the app drops it"
        }
    }
}

function Get-OpenCodeExe {
    $info = Get-OpenCodeInfo
    if ($info.exe -and (Test-Path $info.exe) -and $info.exe -like "*.exe") { return $info.exe }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    $candidates = @()
    if ($cmd) {
        $candidates += $cmd.Source
        $candidates += ($cmd.Source -replace "\.(ps1|cmd|bat)$", ".exe")
    }
    $candidates += (Join-Path $env:APPDATA "npm\node_modules\@opencode\cli\bin\opencode.exe")
    foreach ($path in $candidates) {
        if ($path -and $path -like "*.exe" -and (Test-Path $path)) { return $path }
    }
    if ($cmd) { return $cmd.Source }
    return "opencode"
}

function Get-UserAgent {
    $info = Get-OpenCodeInfo
    $version = if ($info.version) { $info.version } else { "latest" }
    return "opencode/latest/" + $version + "/cli"
}

function Test-LimitOutput([string]$Text) {
    if (-not $Text) { return $false }
    return ($Text -match "FreeUsageLimit|Free usage limit|free messages|free tier")
}

function Remove-ProbeSession([string]$OpenCode, [string]$SessionId) {
    if (-not $SessionId) { return }
    try { & $OpenCode session delete $SessionId 2>&1 | Out-Null } catch { }
}

function Invoke-AppProbe([string]$Directory) {
    $oc = Get-OpenCodeExe
    if (-not $oc -or -not (Test-Path $oc)) {
        return [pscustomobject]@{ Ok = $false; Blocked = $false; Broken = $true; Kind = "broken"; Reason = "opencode binary not found"; Raw = ""; Model = ""; Session = "" }
    }
    $cfg = Get-Config
    $info = Get-OpenCodeInfo
    $model = "opencode/" + (Resolve-ProbeModel $cfg $info)
    $work = $Directory
    $throwaway = $false
    if (-not $work) {
        $work = Join-Path ([System.IO.Path]::GetTempPath()) ("unlimited-probe-" + (New-Hex 6))
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $throwaway = $true
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    Push-Location $work
    try {
        $out = (& $oc run --format json -m $model "reply with exactly: ok" 2>&1 | Out-String)
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $previous
        if ($throwaway) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $session = ""
    if ($out -match "(ses_[A-Za-z0-9]+)") { $session = $Matches[1] }
    if ($session) { Remove-ProbeSession $oc $session }
    if (Test-LimitOutput $out) {
        return [pscustomobject]@{ Ok = $false; Blocked = $true; Broken = $false; Kind = "limit"; Reason = "app refused on free limit"; Raw = $out; Model = $model; Session = $session }
    }
    if ($code -eq 0 -and $out -match "\bok\b") {
        return [pscustomobject]@{ Ok = $true; Blocked = $false; Broken = $false; Kind = "ok"; Reason = "app answered"; Raw = $out; Model = $model; Session = $session }
    }
    return [pscustomobject]@{ Ok = $false; Blocked = $false; Broken = $true; Kind = "broken"; Reason = "app did not answer"; Raw = $out; Model = $model; Session = $session }
}

function Get-VirtualIdentity {
    $helper = Join-Path $script:Root "lib\identity.js"
    if (-not (Test-Path $helper)) { return $null }
    $raw = Invoke-NodeHelper $helper @("show")
    try { return $raw | ConvertFrom-Json } catch { return $null }
}

function Cmd-Identity {
    $helper = Join-Path $script:Root "lib\identity.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    $action = "show"
    if ($Rest -contains "rotate" -or $Rest -contains "--rotate") { $action = "rotate" }
    if ($Rest -contains "restore" -or $Rest -contains "--restore") { $action = "restore" }
    $raw = Invoke-NodeHelper $helper @($action)
    $data = $null
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) {
        Write-Bad "identity helper returned nothing"
        return
    }
    if ($action -eq "restore") {
        Write-Ok "virtual device identity removed"
        Write-Info ("state   : " + $data.stateFile)
        Write-Info "the real machine guid was never written, nothing to undo there"
        return
    }
    Write-Step "==> device identity"
    if (-not $data.exists -and $action -eq "show") {
        Write-Warn2 "no virtual identity minted yet"
        Write-Info "opencode-unlimited identity rotate"
        return
    }
    Write-Info ("device id  : " + $data.deviceId)
    if ($data.projectId) { Write-Info ("project id : " + $data.projectId) }
    Write-Info ("fingerprint: " + $data.fingerprint)
    Write-Info ("generation : " + $data.generation)
    Write-Info ("state      : " + $data.stateFile)
    Write-Info ("value file : " + $data.shimFile)
    Write-Info "registry   : not touched"
    if ($action -eq "rotate") { Write-Ok "new device identity minted" }
}

function Add-EgressRecord([int]$Status, [int]$RetryAfter, [string]$Country) {
    $cfg = Get-Config
    $trace = Get-EgressTrace $cfg.proxy -Force
    if (-not $trace.Ip) { return "" }
    $helper = Join-Path $script:Root "lib\egress.js"
    if (-not (Test-Path $helper)) { return $trace.Ip }
    $env:UNLIMITED_EGRESS_IP = $trace.Ip
    if ($Country) { $env:UNLIMITED_EGRESS_COUNTRY = $Country }
    elseif ($trace.Country) { $env:UNLIMITED_EGRESS_COUNTRY = $trace.Country }
    Invoke-NodeHelper $helper @("record", [string]$Status, [string]$RetryAfter) | Out-Null
    Remove-Item Env:\UNLIMITED_EGRESS_IP -ErrorAction SilentlyContinue
    Remove-Item Env:\UNLIMITED_EGRESS_COUNTRY -ErrorAction SilentlyContinue
    return $trace.Ip
}

function Cmd-Block {
    $helper = Join-Path $script:Root "lib\egress.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    if ($Rest -contains "clear" -or $Rest -contains "--clear") {
        Invoke-NodeHelper $helper @("clear") | Out-Null
        Write-Ok "egress ledger cleared for today"
        return
    }
    if ($Rest -contains "check" -or $Rest -contains "--check") {
        $cfg = Get-Config
        $ip = Get-EgressIp $cfg.proxy -Force
        if (-not $ip) { Write-Bad "could not read the egress ip"; return }
        $raw = Invoke-NodeHelper $helper @("check", $ip)
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
        Write-Step ("==> " + $ip + "  block " + $(if ($data) { $data.block } else { "?" }))
        if ($data -and $data.spent) {
            Write-Warn2 "SPENT - refused today, dead until 00:00 UTC"
            Write-Info "change the address, or switch model"
        } else {
            Write-Ok "no refusal recorded today on this block"
        }
        return
    }
    $raw = Invoke-NodeHelper $helper @("show")
    $data = $null
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) {
        Write-Bad "egress ledger unreadable"
        return
    }
    Write-Step ("==> egress blocks seen today (" + $data.total + ", spent " + $data.spent + ")")
    Write-Info "the meter keys on the block, an ipv4 address or an ipv6 /64"
    foreach ($row in @($data.blocks)) {
        $state = if ($row.spent) { "SPENT" } else { "open " }
        $where = if ($row.country) { "  " + $row.country.PadRight(2) } else { "    " }
        Write-Info ($row.block.PadRight(24) + " " + $state + $where + "  open=" + $row.open + " refused=" + $row.refused + "  last=" + $row.lastStatus)
    }
    $minutes = [math]::Floor($data.secondsToReset / 60)
    Write-Step ""
    Write-Info ("reset at 00:00 UTC, in " + $minutes + " minutes")
}

function Cmd-Usage {
    $cfg = Get-Config
    $deep = $Rest -contains "-check" -or $Rest -contains "--check" -or $Rest -contains "-live" -or $Rest -contains "--live"
    Write-Step "==> free tier check"
    $trace = Get-EgressTrace $cfg.proxy -Force
    $ip = $trace.Ip
    Write-Info ("egress ip : " + $(if ($ip) { $ip } else { "unknown" }))
    if ($trace.Country) { Write-Info ("country   : " + $trace.Country) }
    if ($trace.Warp) { Write-Info ("warp      : " + $trace.Warp) }
    $cfg.lastIp = $ip
    $cfg.lastCountry = $trace.Country
    Save-Config $cfg

    $helper = Join-Path $script:Root "lib\egress.js"
    $row = $null
    $ledger = $null
    if ((Test-Path $helper) -and $ip) {
        $raw = Invoke-NodeHelper $helper @("check", $ip)
        try { $row = $raw | ConvertFrom-Json } catch { $row = $null }
        if ($row -and -not $row.known) { $row = $null }
        $raw = Invoke-NodeHelper $helper @("show")
        try { $ledger = $raw | ConvertFrom-Json } catch { $ledger = $null }
    }

    if ($row) {
        Write-Info ("block     : " + $row.block)
        if ($row.spent) {
            Write-Warn2 ("SPENT - a refusal was recorded today (HTTP " + $row.lastStatus + ")")
            Write-Info "the meter is per egress block, every session on this address shares it"
            Write-Info "change the address, or switch model, or wait for the reset"
        } else {
            Write-Ok "no refusal recorded today on this block"
            if ($row.open -gt 0) { Write-Info ($row.open + " answered requests seen today") }
        }
    } else {
        Write-Info ("block     : " + $(if ($ip) { $ip } else { "unknown" }))
        Write-Warn2 "nothing recorded today on this block"
        Write-Info "a refusal gets logged here the next time the app reports one"
    }

    if ($deep) {
        Write-Step ""
        Write-Step "app check"
        Write-Info "this opens a throwaway session, then deletes it"
        $app = Invoke-AppProbe ""
        if ($app.Ok) {
            Add-EgressRecord 200 0 $trace.Country | Out-Null
            Write-Ok "OPEN - the app answered on this connection"
        } elseif ($app.Blocked) {
            Add-EgressRecord 429 0 $trace.Country | Out-Null
            Write-Bad "BLOCKED - the app itself was refused on this connection"
        } else {
            Write-Warn2 ("unconfirmed - " + $app.Reason)
        }
        if ($app.Session) { Write-Info ("probe session removed: " + $app.Session) }
    }

    if ($ledger) {
        Write-Step ""
        Write-Info ("blocks today: " + $ledger.total + "   spent " + $ledger.spent)
    }

    $midnight = [DateTime]::UtcNow.Date.AddDays(1)
    $wait = [math]::Floor(($midnight - [DateTime]::UtcNow).TotalMinutes)
    Write-Step ""
    Write-Info ("reset : " + $midnight.ToLocalTime().ToString("h:mm tt") + " local   in " + $wait + " minutes")
    Write-Info "zero-cost detection: opencode-unlimited watch"
    Write-Info "skip the meter entirely: opencode-unlimited model"
}

function Invoke-ReidPath([string]$Target, [switch]$Dry) {
    $db = Get-DatabasePath
    if (-not $db) { return $null }
    $helper = Join-Path $script:Root "lib\session-reid.js"
    if (-not (Test-Path $helper)) { return $null }
    $cmdArgs = @($db, "reid-all", $Target)
    if ($Dry) { $cmdArgs += "--dry" }
    $raw = Invoke-NodeHelper $helper $cmdArgs
    $data = $null
    try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
    if (-not $data) {
        $text = ($raw -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join " "
        return [pscustomobject]@{ error = $text }
    }
    return $data
}

function Show-ReidBatch($Data) {
    if (-not $Data) { Write-Bad "no result"; return }
    if ($Data.error) { Write-Bad ([string]$Data.error); return }
    if ($Data.dryRun) {
        $mb = [math]::Round((($Data.results | Measure-Object -Property bytes -Sum).Sum) / 1048576, 1)
        Write-Step ("==> would re-id " + $Data.selected + " of " + $Data.total + " sessions, " + $mb + " MB")
        foreach ($row in ($Data.results | Select-Object -First 15)) {
            Write-Info ($row.oldId + "  messages=" + $row.messages + " refs=" + $row.refs)
        }
        if ($Data.total -gt 15) { Write-Info ("... and " + ($Data.total - 15) + " more") }
        Write-Info "nothing was written, drop -Dry to run it"
        return
    }
    foreach ($row in @($Data.results)) {
        Write-Ok ($row.oldId + "  ->  " + $row.newId + "  (" + $row.messages + " messages, " + $row.moved + " rows moved)")
    }
    foreach ($row in @($Data.failed)) {
        if ($row) { Write-Bad ($row.oldId + "  " + $row.error) }
    }
    Write-Info ("total   : " + $Data.total + " sessions in that folder")
    Write-Info ("reid    : " + $Data.reid + "   failed: " + @($Data.failed).Count)
    Write-Info ("moved   : " + $Data.rows + " rows, " + $Data.messages + " messages kept")
    Write-Info "no rows were deleted, the old ids are gone from the table"
}

function Cmd-Reid {
    if (-not (Test-NodeSqlite)) { Write-Bad "node 22.5+ required"; return }
    $dry = $Rest -contains "-Dry" -or $Rest -contains "--dry"
    $target = Get-PathArg
    if (-not $target) {
        Write-Step "==> mint a fresh session id"
        Write-Bad "name a session id or a folder"
        Write-Info "opencode-unlimited reid ses_abc123..."
        Write-Info "opencode-unlimited reid \"C:\path\to\project\" -Dry"
        return
    }

    if ($target -like "ses_*") {
        if ($dry) { Write-Info "dry run is for folders, a single id is one transaction"; }
        Write-Step "==> minting a fresh session id"
        $db = Get-DatabasePath
        if (-not $db) { Write-Bad "opencode.db not found"; return }
        $helper = Join-Path $script:Root "lib\session-reid.js"
        if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
        $raw = Invoke-NodeHelper $helper @($db, "reid", $target)
        $result = $null
        try { $result = $raw | ConvertFrom-Json } catch { $result = $null }
        if (-not $result -or -not $result.newId -or $result.error) {
            Write-Bad "reid failed"
            $reason = if ($result -and $result.error) { [string]$result.error } else { ($raw -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join " " }
            Write-Info $reason
            return
        }
        Write-Ok ("old id : " + $result.oldId)
        Write-Ok ("new id : " + $result.newId)
        Write-Info ("table  : " + $result.sessionTable)
        Write-Info ("messages: " + $result.messages + "   rows moved: " + $result.moved)
        if ($null -ne $result.sequence) { Write-Info ("sequence: " + $result.sequence + " (counter kept ahead of the messages)") }
        foreach ($item in @($result.touched)) { if ($item) { Write-Info ("moved  : " + $item) } }
        Write-Info "open the new id in the app, the messages are all there"
        Write-Info "reid does not refill the quota, it only breaks a fork chain"
        return
    }

    Write-Step ("==> re-id every session in " + $target)
    Show-ReidBatch (Invoke-ReidPath $target -Dry:$dry)
    Write-Info "reid does not refill the quota, it only breaks a fork chain"
}

function Get-RestArgs {
    return @($Rest | Where-Object { $_ -and -not ($_ -match "^-") })
}

function Test-ModelSpec([string]$Value) {
    if (-not $Value) { return $false }
    if ($Value -match "^[A-Za-z]:[\\/]") { return $false }
    if ($Value -match "^ses_") { return $false }
    if ($Value -notmatch "/") { return $false }
    if (Test-Path -LiteralPath $Value) { return $false }
    return $true
}

function Write-ModelLine($Model) {
    if (-not $Model) { return "unset" }
    $provider = [string]$Model.providerID
    $id = [string]$Model.id
    $variant = [string]$Model.variant
    if (-not $provider) { return ($Model | ConvertTo-Json -Compress -Depth 3) }
    $text = $provider + "/" + $id
    if ($variant) { $text = $text + "#" + $variant }
    return $text
}

function Cmd-Model {
    $db = Get-DatabasePath
    if (-not $db) { Write-Bad "opencode.db not found"; return }
    if (-not (Test-NodeSqlite)) { Write-Bad "node 22.5+ required"; return }
    $helper = Join-Path $script:Root "lib\model-switch.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }

    $items = @(Get-RestArgs)
    $target = ""
    $spec = ""

    if ($items.Count -eq 0) {
        $raw = Invoke-NodeHelper $helper @($db, "list")
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
        if (-not $data -or -not $data.providers) {
            Write-Bad "could not read the model registry"
            Write-Info "run opencode once so the cache fills, then try again"
            return
        }
        Write-Step ("==> providers with credentials (" + @($data.providers).Count + ")")
        Write-Info ("registry: " + $data.registry)
        Write-Info "free means the provider bills nothing for that model"
        foreach ($provider in $data.providers) {
            $models = @($provider.models)
            $free = @($models | Where-Object { $_.free })
            Write-Step ""
            Write-Step ("  " + $provider.providerID + "  models=" + $models.Count + "  free=" + $free.Count)
            foreach ($model in ($free | Select-Object -First 12)) {
                $ctx = ""
                if ($model.context -gt 0) { $ctx = "  ctx " + [math]::Round($model.context / 1000) + "k" }
                Write-Info ("    " + $provider.providerID + "/" + $model.id + $ctx)
            }
            if ($free.Count -eq 0) {
                foreach ($model in ($models | Select-Object -First 4)) {
                    Write-Info ("    " + $provider.providerID + "/" + $model.id)
                }
            }
        }
        Write-Step ""
        Write-Info "switch a session: opencode-unlimited model <session-id|folder> provider/model"
        return
    }

    if ($items.Count -eq 1) {
        if (Test-ModelSpec $items[0]) {
            $spec = $items[0]
            $target = (Get-Location).Path
        } else {
            $target = $items[0]
        }
    } else {
        $target = $items[0]
        $spec = $items[1]
    }

    if (-not $spec) {
        $raw = Invoke-NodeHelper $helper @($db, "get", $target)
        $data = $null
        try { $data = $raw | ConvertFrom-Json } catch { $data = $null }
        if (-not $data -or -not $data.sessions) {
            Write-Bad "could not read the model for that target"
            if ($data -and $data.error) { Write-Info ([string]$data.error) }
            return
        }
        Write-Step ("==> current model (" + @($data.sessions).Count + " sessions)")
        foreach ($row in $data.sessions) {
            Write-Info ($row.id + "  " + (Write-ModelLine $row.model))
        }
        return
    }

    $raw = Invoke-NodeHelper $helper @($db, "set", $target, $spec)
    $result = $null
    try { $result = $raw | ConvertFrom-Json } catch { $result = $null }
    if (-not $result -or $result.error) {
        Write-Bad "switch failed"
        if ($result -and $result.error) { Write-Info ([string]$result.error) }
        return
    }

    Write-Step "==> model switched"
    Write-Info ("target : " + $result.kind + " " + $(if ($result.directory) { $result.directory } else { "" }))
    Write-Info ("model  : " + $result.spec)
    foreach ($row in @($result.changed)) {
        Write-Ok ($row.id + "  " + (Write-ModelLine $row.before) + " -> " + (Write-ModelLine $row.after))
    }
    Write-Info ("sessions changed: " + @($result.changed).Count)
    Write-Step ""
    if ($result.applied.providerID -eq "opencode") {
        Write-Warn2 "opencode models are metered per egress address, this keeps the daily wall"
    } else {
        Write-Ok "this pipe is not metered by the opencode free wall"
    }
    Write-Info "restart the app so the session picks up the new model"
}

function Cmd-Sessions {
    $db = Get-DatabasePath
    if (-not $db) { Write-Bad "opencode.db not found"; return }
    if (-not (Test-NodeSqlite)) { Write-Bad "node 22.5+ required"; return }
    $helper = Join-Path $script:Root "lib\session-reid.js"
    if (-not (Test-Path $helper)) { Write-Bad ("missing helper: " + $helper); return }
    $target = Get-PathArg
    $cmdArgs = @($db, "list")
    if ($target) { $cmdArgs += $target }
    $raw = Invoke-NodeHelper $helper $cmdArgs
    $rows = @()
    try { $rows = @($raw | ConvertFrom-Json) } catch { $rows = @() }
    if ($rows.Count -eq 0) {
        Write-Warn2 "no sessions found"
        return
    }
    $schema = ""
    $info = Get-OpenCodeInfo
    if ($info.sessionTable) { $schema = $info.sessionTable }
    Write-Step ("==> sessions (" + $rows.Count + ")" + $(if ($schema) { ", table " + $schema } else { "" }))
    Write-Info "size is the replayed history, the thing a free turn has to pay for"
    foreach ($row in $rows) {
        $title = [string]$row.title
        if (-not $title) { $title = "(untitled)" }
        if ($title.Length -gt 40) { $title = $title.Substring(0, 40) }
        $when = ""
        if ($row.updated -gt 0) {
            $when = ([DateTimeOffset]::FromUnixTimeMilliseconds([int64]$row.updated)).ToLocalTime().ToString("M/d HH:mm")
        }
        $mb = [math]::Round(([double]$row.bytes) / 1048576, 1)
        $size = ($mb.ToString("0.0").PadLeft(7) + " MB")
        Write-Info ($row.id + "  " + $when.PadRight(12) + "  " + $size + "  " + $title)
    }
}

function Cmd-Status {
    $cfg = Get-Config
    $info = Get-OpenCodeInfo
    Write-Step "==> opencode-unlimited status"
    Write-Step ""
    Write-Step "runtime"
    $versionText = if ($info.version) { "v" + $info.version } else { "not detected" }
    if ($info.api) { $versionText += "  (api v" + $info.api + ")" }
    Write-Info ("opencode   : " + $versionText)
    Write-Info ("binary     : " + $info.exe)
    Write-Info ("service    : " + $(if ($info.running) { "running" } else { "not running (start the app once)" }))
    Write-Info ("gateway    : " + $info.gateway)
    Write-Info ("database   : " + $(if ($info.dbPath) { $info.dbPath } else { "not found" }))
    Write-Info ("session t. : " + $(if ($info.sessionTable) { $info.sessionTable } else { "unknown" }))
    if (@($info.freeModels).Count -gt 0) {
        Write-Info ("free models: " + @($info.freeModels).Count + " listed, default " + $info.freeModel)
    }
    Write-Step ""
    Write-Step "identity"
    $vid = Get-VirtualIdentity
    if ($vid -and $vid.exists) {
        Write-Info ("device id  : " + $vid.deviceId)
        Write-Info ("fingerprint: " + $vid.fingerprint + "   generation " + $vid.generation)
        Write-Info "registry   : not touched, this id lives in a local file"
    } else {
        Write-Warn2 "no virtual identity yet, run: opencode-unlimited identity rotate"
    }
    Write-Step ""
    Write-Step "plugin"
    Write-Info ("state      : " + (Get-PluginState))
    Write-Info ("path       : " + $script:PluginFile)
    Write-Info ("config     : " + $(if (Test-PluginRegistered) { $script:PluginEntry + " listed" } else { "not listed, so opencode never loads it" }))
    $live = Test-PluginLive
    if ($live) {
        Write-Info ("loaded     : plugin " + $live.version + " in opencode " + $live.appVersion + ", hooks " + (@($live.hooks) -join ", ") + ", at " + $live.at)
    }
    Write-Step ""
    Write-Step "automation"
    $watchPid = Get-WatcherPid
    $watchLive = $watchPid -gt 0 -and (Get-Process -Id $watchPid -ErrorAction SilentlyContinue)
    Write-Info ("mode       : " + $(if ($cfg.autoMode) { "on" } else { "off" }))
    $providerLabel = switch ([string]$cfg.egressProvider) {
        "arman" { "Arman VPN (TUN, ping-ordered)" }
        "proxy" { "proxy pool" }
        default { "auto (Arman when installed, otherwise pool)" }
    }
    Write-Info ("provider   : " + $providerLabel)
    Write-Info ("watcher    : " + $(if ($watchLive) { "running (pid " + $watchPid + ")" } else { "stopped" }))
    Write-Info ("autostart  : " + (Get-AutoStartState))
    $arman = Get-ArmanStatus
    if ($arman) {
        $tunOn = ($arman.tun -and [string]$arman.tun.state -eq "on") -or ([string]$arman.system_proxy -eq "tun")
        $armanExit = if ($arman.exit -and $arman.exit.ipv4) { "  exit " + [string]$arman.exit.ipv4 } else { "" }
        Write-Info ("Arman VPN  : " + [string]$arman.state.phase + ", " + [string]$arman.selection + " " + [string]$arman.selection_name + $armanExit + ", tun " + $(if ($tunOn) { "on" } else { "off" }))
    } else {
        Write-Info "Arman VPN  : not reachable (client closed?)"
    }
    $health = Get-ProxyHealthReport $cfg
    if ($health) {
        Write-Info ("pool health: " + $health.usable + " usable, " + $health.held + " parked of " + $health.total)
    } else {
        Write-Info "pool health: no pool yet"
    }
    Write-Step ""
    Write-Step "network"
    $trace = Get-EgressTrace $cfg.proxy
    $ipText = if ($trace.Ip) { $trace.Ip } else { "unknown" }
    if ($trace.Country) { $ipText = $ipText + "  " + $trace.Country }
    if ($trace.Warp) { $ipText = $ipText + "  warp=" + $trace.Warp }
    Write-Info ("egress ip  : " + $ipText)
    Write-Info ("ipMode     : " + $cfg.ipMode)
    $upstreamLabel = if ($cfg.proxy) { $cfg.proxy } elseif (Test-ArmanTunActive) { "none (Arman TUN)" } else { "none (manual)" }
    Write-Info ("upstream   : " + $upstreamLabel)
    if ($cfg.proxyListUrl) { Write-Info ("list url   : " + $cfg.proxyListUrl) }
    $bridgePid = Get-BridgePid
    if ($bridgePid -gt 0 -and (Get-Process -Id $bridgePid -ErrorAction SilentlyContinue)) {
        Write-Info ("bridge     : running (pid " + $bridgePid + ", port " + $cfg.bridgePort + ")")
    } else {
        Write-Info "bridge     : stopped"
    }
    $warp = Get-WarpCli
    Write-Info ("warp-cli   : " + $(if ($warp) { $warp } else { "not installed (optional)" }))
    Write-Step ""
    Write-Step "egress ledger"
    $helper = Join-Path $script:Root "lib\egress.js"
    if (Test-Path $helper) {
        $raw = Invoke-NodeHelper $helper @("show")
        $ledger = $null
        try { $ledger = $raw | ConvertFrom-Json } catch { $ledger = $null }
        if ($ledger) {
            Write-Info ("today       : " + $ledger.day + "   blocks seen " + $ledger.total + "   spent " + $ledger.spent)
            $minutes = [math]::Floor($ledger.secondsToReset / 60)
            Write-Info ("next reset  : 00:00 UTC, in " + $minutes + " minutes")
        } else {
            Write-Warn2 "ledger unreadable"
        }
    } else {
        Write-Warn2 "egress helper missing"
    }
    Write-Info "details     : opencode-unlimited usage"
}

function Get-WatcherProcesses {
    $entry = Join-Path $script:ScriptDir "opencode-unlimited.ps1"
    $pattern = '(?i)-File\s+"?' + [regex]::Escape($entry) + '"?\s+watch\b[^"\r\n]*(?:-follow|--follow|-f)\b[^"\r\n]*(?:-auto|--auto)\b'
    try {
        return @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction Stop | Where-Object {
            $_.CommandLine -and ($_.CommandLine -match $pattern)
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

function Get-OpenCodeProcessSnapshot {
    $items = @()
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'opencode%'" -ErrorAction SilentlyContinue)
        foreach ($proc in $procs) {
            $name = [string]$proc.Name
            $cmd = if ($proc.CommandLine) { [string]$proc.CommandLine } else { "" }
            $role = if ($name -match "desktop") { "desktop" }
                    elseif ($cmd -match "serve\s+--service") { "service" }
                    elseif ($cmd -match "\bserve\b") { "server" }
                    else { "cli" }
            if ($role -eq "cli") { continue }
            $started = ""
            if ($proc.CreationDate) {
                try { $started = ([DateTime]$proc.CreationDate).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ") } catch { $started = "" }
            }
            $items += [pscustomobject][ordered]@{
                pid = [int]$proc.ProcessId
                name = $name
                role = $role
                parentPid = [int]$proc.ParentProcessId
                startedAt = $started
            }
        }
    } catch { }
    return @($items | Sort-Object role, pid)
}

function Get-ArmanMonitorSnapshot {
    $status = Get-ArmanStatus
    if (-not $status) {
        return [pscustomobject][ordered]@{ reachable = $false }
    }
    return [pscustomobject][ordered]@{
        reachable = $true
        phase = if ($status.state -and $status.state.phase) { [string]$status.state.phase } else { "" }
        tun = if ($status.tun -and $status.tun.state) { [string]$status.tun.state } else { "" }
        systemProxy = if ($status.system_proxy) { [string]$status.system_proxy } else { "" }
        selection = if ($status.selection) { [string]$status.selection } else { "" }
        name = if ($status.selection_name) { [string]$status.selection_name } else { "" }
        exitV4 = if ($status.exit -and $status.exit.ipv4) { [string]$status.exit.ipv4 } else { "" }
        exitV6 = if ($status.exit -and $status.exit.ipv6) { [string]$status.exit.ipv6 } else { "" }
    }
}

function Get-MonitorKey($Value) {
    return (ConvertTo-Json -InputObject $Value -Depth 7 -Compress)
}

function New-TimelineMonitorState {
    return @{
        Ready      = $false
        ProcKey    = ""
        Procs      = @()
        ArmanKey   = ""
        Arman      = $null
        ServiceKey = ""
        Service    = $null
    }
}

function Update-TimelineMonitor($Monitor) {
    if (-not $Monitor) { return }
    $procs = @(Get-OpenCodeProcessSnapshot)
    $procKey = Get-MonitorKey @($procs)
    $arman = Get-ArmanMonitorSnapshot
    $armanKey = Get-MonitorKey $arman
    if (-not $Monitor.Ready) {
        $runtime = $null
        if (@($procs | Where-Object { $_.role -eq "service" -or $_.role -eq "server" }).Count -gt 0) {
            $runtime = Get-OpenCodeServiceRuntime
        }
        Write-Timeline "monitor.start" ([ordered]@{
            processes = @($procs)
            service = $runtime
            arman = $arman
        })
        $Monitor.ProcKey = $procKey
        $Monitor.Procs = @($procs)
        $Monitor.ServiceKey = if ($runtime) { Get-MonitorKey $runtime } else { "" }
        $Monitor.Service = $runtime
        $Monitor.ArmanKey = $armanKey
        $Monitor.Arman = $arman
        $Monitor.Ready = $true
        return
    }
    if ($procKey -ne $Monitor.ProcKey) {
        $old = @($Monitor.Procs)
        $new = @($procs)
        $added = @($new | Where-Object {
            $p = $_
            -not ($old | Where-Object { $_.role -eq $p.role -and [int]$_.pid -eq [int]$p.pid })
        })
        $removed = @($old | Where-Object {
            $p = $_
            -not ($new | Where-Object { $_.role -eq $p.role -and [int]$_.pid -eq [int]$p.pid })
        })
        Write-Timeline "opencode.process" ([ordered]@{
            added = @($added)
            removed = @($removed)
            running = @($new)
        })
        $serviceNow = @($new | Where-Object { $_.role -eq "service" -or $_.role -eq "server" })
        if ($serviceNow.Count -gt 0) {
            $runtime = Get-OpenCodeServiceRuntime
            $runtimeKey = if ($runtime) { Get-MonitorKey $runtime } else { "" }
            if ($runtimeKey -ne $Monitor.ServiceKey) {
                Write-Timeline "opencode.service" ([ordered]@{
                    previous = $Monitor.Service
                    current = $runtime
                    processes = @($serviceNow)
                })
                $Monitor.ServiceKey = $runtimeKey
                $Monitor.Service = $runtime
            }
        } elseif ($Monitor.Service) {
            Write-Timeline "opencode.service" ([ordered]@{
                previous = $Monitor.Service
                current = $null
                processes = @()
            })
            $Monitor.ServiceKey = ""
            $Monitor.Service = $null
        }
        $Monitor.ProcKey = $procKey
        $Monitor.Procs = @($new)
    }
    if ($armanKey -ne $Monitor.ArmanKey) {
        Write-Timeline "arman.status" ([ordered]@{
            previous = $Monitor.Arman
            current = $arman
        })
        $Monitor.ArmanKey = $armanKey
        $Monitor.Arman = $arman
    }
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
    $argList = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $entry, "watch", "-follow", "-auto")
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

function Select-FreeModel($cfg) {
    $info = Get-OpenCodeInfo
    $free = @($info.freeModels)
    $current = [string]$cfg.model
    if ($current -and ($free.Count -eq 0 -or $free -contains $current)) { return $current }
    $pick = [string]$info.freeModel
    if (-not $pick -and $free.Count -gt 0) { $pick = [string]$free[0] }
    if (-not $pick) { $pick = $script:DefaultModel }
    if ($pick -ne $current) {
        $cfg.model = $pick
        Save-Config $cfg
    }
    return $pick
}

function Invoke-AutoSetup($cfg, [switch]$KeepId, [switch]$NoReid, [switch]$NoProbe, [switch]$NoStart, [switch]$KeepRoute, [switch]$ForceProxy) {
    $total = 7
    $node = Get-Command node -ErrorAction SilentlyContinue
    if (-not $node) {
        Write-Bad "node is not on PATH, install Node.js 22.5 or newer first"
        return $false
    }

    Write-Step ("[1/" + $total + "] prerequisites")
    Write-Ok ("node " + ((& $node.Source --version) -join "").Trim())
    $oc = Resolve-OpenCode
    Write-Info ("opencode : " + $oc)
    $dbPath = Get-DatabasePath
    Write-Info ("database : " + $(if ($dbPath) { $dbPath } else { "not found, the app has not run yet" }))

    Write-Step ""
    Write-Step ("[2/" + $total + "] device identity")
    $idHelper = Join-Path $script:Root "lib\identity.js"
    if (-not (Test-Path $idHelper)) {
        Write-Warn2 "identity helper missing"
    } else {
        $action = if ($KeepId) { "show" } else { "rotate" }
        $raw = Invoke-NodeHelper $idHelper @($action)
        $ident = $null
        try { $ident = $raw | ConvertFrom-Json } catch { $ident = $null }
        if ($ident -and $ident.deviceId) {
            $tag = if ($KeepId) { "kept" } else { "fresh" }
            Write-Ok ("device id : " + $ident.deviceId + "  (" + $tag + ")")
            Write-Info ("generation: " + $ident.generation + "   fingerprint: " + $ident.fingerprint)
            Write-Info "local file only, the registry and the real machine id are untouched"
        } else {
            Write-Warn2 "identity left as it was"
        }
    }

    Write-Step ""
    Write-Step ("[3/" + $total + "] model")
    $model = Select-FreeModel $cfg
    Write-Ok ("free model: " + $model)

    $useArman = $false
    if (-not $ForceProxy) {
        if ([string]$cfg.egressProvider -eq "arman" -or (Test-ArmanInstalled) -or (Test-ArmanTunActive)) { $useArman = $true }
    }

    if ($KeepRoute) {
        Write-Step ""
        Write-Step ("[4/" + $total + "] egress provider")
        Write-Info "route left alone (-KeepRoute); proxy pool and Arman power are not touched"
        Write-Step ""
        Write-Step ("[5/" + $total + "] egress route")
        $trace = Get-EgressTrace $cfg.proxy -Force
        if ($trace.Ip) { Write-Info ("left alone, egress " + $trace.Ip + " " + $trace.Country) }
        else { Write-Warn2 "route unknown" }
        if (Test-ArmanTunActive) { $cfg.egressProvider = "arman" }
        elseif ($cfg.proxy) { $cfg.egressProvider = "proxy" }
        Save-Config $cfg
    } elseif ($useArman) {
        Write-Step ""
        Write-Step ("[4/" + $total + "] Arman VPN")
        Write-Ok "Arman VPN selected; proxy pool and proxy hunting are skipped"
        $arman = Enable-ArmanTun -StartWaitSec 45 -PowerWaitSec 45
        if (-not $arman) {
            if (Get-ArmanStatus) {
                Write-Bad "Arman VPN did not reach the running TUN state"
                Write-Info "set Arman system proxy mode to tun once, then rerun: opencode-unlimited on"
            } else {
                Write-Bad ("Arman VPN client did not answer at " + $script:ArmanApi)
                Write-Info "open Arman VPN once, or force the legacy pool with: opencode-unlimited on -Proxy"
            }
            return $false
        }
        $armanCode = [string]$arman.selection
        $armanName = [string]$arman.selection_name
        $armanExit = if ($arman.exit -and $arman.exit.ipv4) { [string]$arman.exit.ipv4 } elseif ($arman.exit -and $arman.exit.ipv6) { [string]$arman.exit.ipv6 } else { "exit pending" }
        Write-Ok ("Arman TUN on: " + $armanCode + " " + $armanName + "  " + $armanExit)

        Write-Step ""
        Write-Step ("[5/" + $total + "] egress route")
        $hadProxy = [bool]$cfg.proxy
        $hadServiceProxy = Test-ServiceProxyEnv
        if ($hadProxy -or $hadServiceProxy) {
            $cfg.proxy = ""
            $cfg.ipMode = "manual"
            Save-Config $cfg
            Stop-Bridge
            Clear-ServiceProxyEnv | Out-Null
            Write-Ok "opencode proxy route removed; Arman TUN carries the traffic"
        } else {
            Write-Info "opencode service proxy is already clear; Arman TUN carries the traffic"
        }
        $cfg.egressProvider = "arman"
        Save-Config $cfg
        $refresh = Restart-Service
        if ($refresh) { Write-Ok "opencode service refreshed on the Arman exit" }
        else { Write-Warn2 "opencode service did not confirm a fresh process" }
        $trace = $null
        for ($try = 0; $try -lt 3; $try++) {
            $trace = Get-EgressTrace "" -Force -TimeoutSec 8
            if ($trace -and $trace.Ip) { break }
            Start-Sleep -Milliseconds 700
        }
        if ($trace -and $trace.Ip) {
            Write-Ok ("route live: " + $trace.Ip + $(if ($trace.Country) { " " + $trace.Country } else { "" }))
        } else {
            Write-Warn2 "Arman TUN is on, the trace probe has not answered yet"
        }
    } else {
        Write-Step ""
        Write-Step ("[4/" + $total + "] proxy pool")
        $pool = @(Get-ProxyPool $cfg)
        if ($pool.Count -eq 0) {
            Write-Info "pool is empty, pulling a public list"
            Update-ProxyList $cfg | Out-Null
            $pool = @(Get-ProxyPool $cfg)
        }
        if ($pool.Count -gt 0) {
            $report = Get-ProxyHealthReport $cfg
            $tail = ""
            if ($report) { $tail = ", " + $report.usable + " usable, " + $report.held + " parked" }
            Write-Ok ([string]$pool.Count + " candidates" + $tail)
        } else {
            Write-Warn2 "no proxy list came back, the machine keeps its own route"
        }

        Write-Step ""
        Write-Step ("[5/" + $total + "] egress route")
        if ($pool.Count -eq 0) {
            Write-Info "no pool to rotate through, nothing to change"
        } else {
            $tries = [int]$cfg.autoTries
            $minutes = [int]$cfg.autoMinutes
            if ($tries -le 0) { $tries = 12 }
            if ($minutes -le 0) { $minutes = 8 }
            Write-Info ("hunting: " + $tries + " tries, " + $minutes + " minute cap" + $(if ($NoProbe) { ", probe off" } else { ", each route probed" }))
            $trace = Invoke-Hunt $cfg $tries $minutes "" "" -NoProbe:$NoProbe
            if ($trace) {
                Write-Ok ("route live: " + $trace.Ip + " " + $trace.Country + "  [" + $trace.Ms + " ms]")
            } else {
                Write-Warn2 "nothing in the pool worked, rolling back to direct"
                $cfg.proxy = ""
                $cfg.ipMode = "manual"
                Save-Config $cfg
                Apply-Proxy $cfg | Out-Null
                Restart-Service
            }
        }
        $cfg.egressProvider = "proxy"
        Save-Config $cfg
    }

    Write-Step ""
    Write-Step ("[6/" + $total + "] sessions")
    $here = (Get-Location).Path
    Write-Info "checking sessions for stored free-limit rows written by this OpenCode version"
    Remove-StuckErrors | Out-Null
    if ($NoReid -or -not $cfg.reidOnAuto) {
        Write-Info "reid skipped"
    } elseif (-not (Test-NodeSqlite)) {
        Write-Warn2 "node 22.5+ required for reid, sessions left alone"
    } else {
        Show-ReidBatch (Invoke-ReidPath $here)
    }

    Write-Step ""
    Write-Step ("[7/" + $total + "] watcher and plugin")
    if (-not (Install-Plugin)) { Write-Warn2 "plugin not installed, everything else still runs" }
    Set-PluginEnabled $true
    Start-Sleep -Milliseconds 1200
    $live = Test-PluginLive
    if ($live) {
        Write-Ok ("plugin loaded in opencode " + $live.version + ", hooks " + (@($live.hooks) -join ", "))
    } else {
        Write-Info "plugin is installed and listed, opencode picks it up on the next file save or app start"
    }
    if ($NoStart) {
        Write-Info "watcher skipped, -NoStart was passed"
    } else {
        $cfg.autoMode = $true
        Save-Config $cfg
        Stop-WatcherDaemon
        Start-WatcherDaemon | Out-Null
        $cfg.autoStart = [bool](Install-AutoStart)
        Save-Config $cfg
    }
    return $true
}

function Cmd-On {
    $cfg = Get-Config
    Write-Step "==> opencode-unlimited on"
    Write-Info "one pass: identity, model, Arman or pool, verified route, sessions, watcher, autostart"
    Write-Info "after that the watcher keeps it moving by itself"
    Write-Step ""
    $ok = Invoke-AutoSetup $cfg `
        -KeepId:($Rest -contains "-KeepId" -or $Rest -contains "--keep-id") `
        -NoReid:($Rest -contains "-NoReid" -or $Rest -contains "--no-reid") `
        -NoProbe:($Rest -contains "-NoProbe" -or $Rest -contains "--no-probe") `
        -NoStart:($Rest -contains "-NoStart" -or $Rest -contains "--no-start") `
        -KeepRoute:($Rest -contains "-KeepRoute" -or $Rest -contains "--keep-route") `
        -ForceProxy:($Rest -contains "-Proxy" -or $Rest -contains "--proxy")
    Write-Step ""
    if (-not $ok) {
        Write-Bad "setup stopped early, see the notes above"
        return
    }
    $trace = Get-EgressTrace $cfg.proxy
    $ipText = if ($trace.Ip) { $trace.Ip } else { "unknown" }
    if ($trace.Country) { $ipText = $ipText + "  " + $trace.Country }
    $watcherText = if ($Rest -contains "-NoStart" -or $Rest -contains "--no-start") { "watcher off" } else { "watcher on" }
    Write-Ok ("ready. egress " + $ipText + ", " + $watcherText + ", autostart " + $(if ($cfg.autoStart) { "installed" } else { "off" }))
    Write-Info "state: opencode-unlimited status"
    Write-Info "stop : opencode-unlimited off"
}

function Cmd-Off {
    $cfg = Get-Config
    Write-Step "==> opencode-unlimited off"
    Stop-WatcherDaemon
    Remove-AutoStart
    Stop-Bridge
    $hadProxy = [bool]$cfg.proxy -or (Test-ServiceProxyEnv)
    $cfg.autoMode = $false
    $cfg.autoStart = $false
    $cfg.proxy = ""
    $cfg.ipMode = "manual"
    Save-Config $cfg
    if ($hadProxy) {
        Clear-ServiceProxyEnv | Out-Null
        Restart-Service
    }
    Write-Step ""
    if (Test-ArmanTunActive) {
        Write-Ok "watcher stopped, autostart removed, opencode proxy cleared"
        Write-Info "Arman TUN is still on; turn the proxy off in Arman for direct egress"
    } else {
        Write-Ok "watcher stopped, autostart removed, egress direct again"
    }
    Write-Info "shield plugin left as it is (disable it with: opencode-unlimited plugin off)"
    Write-Info "sessions, messages, Arman VPN and the identity file were not touched"
    Write-Timeline "off.done" ([ordered]@{ armanTun = [bool](Test-ArmanTunActive); proxyWasSet = [bool]$hadProxy })
}

function Show-ProxyPool($cfg) {
    $pool = @(Get-ProxyPool $cfg)
    $cache = Get-Json $script:PoolCacheFile
    if (-not $pool.Count) {
        Write-Info "pool: empty"
        Write-Info "opencode-unlimited proxy pool add socks5://host:port"
        Write-Info "opencode-unlimited proxy pool fetch https://example.com/list.txt"
        return
    }
    $active = [int]$cfg.proxyIndex
    Write-Info ("pool: " + $pool.Count + " entries, active #" + ($active + 1))
    $shown = [Math]::Min($pool.Count, 20)
    for ($i = 0; $i -lt $shown; $i++) {
        $mark = if ($i -eq $active) { "->" } else { "  " }
        Write-Info ("  " + $mark + " " + ($i + 1) + ". " + $pool[$i])
    }
    if ($pool.Count -gt $shown) { Write-Info ("  .. " + ($pool.Count - $shown) + " more, use: proxy stats") }
    if ($cache -and $cache.proxies) { Write-Info ("list cache: " + @($cache.proxies).Count + " from " + $cache.source) }
    if ($cfg.proxyListUrl) { Write-Info ("list url  : " + $cfg.proxyListUrl) }
}

function Show-ProxyStats($cfg) {
    $report = Get-ProxyHealthReport $cfg
    if (-not $report) {
        Write-Info "pool: empty"
        Write-Info "opencode-unlimited proxy pool fetch"
        return
    }
    Write-Info ("pool    : " + $report.total + " entries, " + $report.usable + " usable, " + $report.held + " parked")
    $index = 0
    foreach ($row in @($report.detail | Select-Object -First 40)) {
        $index++
        $state = if ($row.quarantined) { "park" } elseif ($row.ms -gt $script:SlowProxyMs) { "slow" } elseif ($row.ms -gt 0) { "ok  " } else { "new " }
        $msText = if ($row.ms -gt 0) { ([string]$row.ms).PadLeft(5) + " ms" } else { "    ---" }
        $failText = ([string]$row.fail).PadLeft(2)
        Write-Info ("  " + ([string]$index).PadLeft(2) + ". " + $state + " " + $msText + "  fail=" + $failText + "  " + $row.url)
    }
}

function Test-ProxyBatch($cfg, [int]$Top) {
    $pool = @(Get-RankedProxyPool $cfg)
    if (-not $pool.Count) {
        Write-Bad "pool is empty, run: opencode-unlimited proxy pool fetch"
        return
    }
    if ($Top -le 0) { $Top = 20 }
    $limit = [Math]::Min($pool.Count, $Top)
    Write-Info ("probing " + $limit + " of " + $pool.Count + " proxies, 6s each")
    $usable = 0
    for ($i = 0; $i -lt $limit; $i++) {
        $url = $pool[$i]
        $trace = Get-EgressTrace $url -Force -TimeoutSec 6 -NoFallback
        $ms = [int]$trace.Ms
        if ($trace.Ip) {
            Set-ProxyHealth $url $true $ms ""
            $mark = if ($ms -gt $script:SlowProxyMs) { "slow" } else { "ok  " }
            if ($ms -le $script:SlowProxyMs) { $usable++ }
            Write-Info ("  " + $mark + " " + ([string]$ms).PadLeft(5) + " ms  " + $trace.Ip.PadRight(15) + " " + $trace.Country.PadRight(2) + "  " + $url)
        } else {
            Set-ProxyHealth $url $false 0 "timeout"
            Write-Info ("  dead     ---  " + $url)
        }
    }
    Write-Step ""
    if ($usable -gt 0) { Write-Ok ($usable + " usable of " + $limit + " probed") }
    else { Write-Bad ("0 usable of " + $limit + " probed") }
}

function Cmd-Plugin {
    $sub = if ($Rest.Count -ge 1) { [string]$Rest[0] } else { "status" }
    switch ($sub.ToLowerInvariant()) {
        "install" {
            Write-Step "==> installing the shield plugin"
            if (Install-Plugin) {
                Set-PluginEnabled $true
                Write-Info "opencode reloads config on save, the plugin appears at the next request"
                Write-Info "check it with: opencode-unlimited plugin status"
            }
        }
        "off" {
            Set-PluginEnabled $false
            Remove-Item $script:PluginMarker -Force -ErrorAction SilentlyContinue
            Write-Ok "plugin unlisted from opencode config and parked on disk"
        }
        "verify" {
            $startedAt = [DateTime]::UtcNow
            $info = Get-OpenCodeInfo
            if ($info.exe -and $info.running) {
                try { & $info.exe reload 2>$null | Out-Null } catch { }
            }
            $live = Wait-PluginLive 4 $startedAt
            if (-not $live) {
                Restart-Service
                $live = Wait-PluginLive 15 $startedAt
            }
            if ($live) { Write-Ok ("loaded plugin " + $live.version + " in opencode " + $live.appVersion + ", hooks " + (@($live.hooks) -join ", ")) }
            else { Write-Warn2 "not loaded yet; check: opencode-unlimited plugin status" }
        }
        default {
            Write-Step "==> shield plugin"
            Write-Info ("state  : " + (Get-PluginState))
            Write-Info ("path   : " + $script:PluginFile)
            Write-Info ("config : " + $(if (Test-PluginRegistered) { $script:PluginEntry + " listed" } else { "not listed" }))
            $live = Test-PluginLive
            if ($live) {
                Write-Ok ("live   : plugin " + $live.version + " in opencode " + $live.appVersion + ", hooks " + (@($live.hooks) -join ", "))
                if ($live.projectId) { Write-Info ("project id : " + $live.projectId + $(if ($live.identity -and $live.identity.source) { "  (" + $live.identity.source + ")" } else { "" })) }
                if ($live.affinity) {
                    $saltState = if ($live.affinity.salt -eq "set") { "set, " + $live.affinity.saltSource } else { "missing" }
                    Write-Info ("affinity   : " + $(if ($live.affinity.enabled) { "on" } else { "off" }) + " (salt " + $saltState + ", overrides " + $live.affinity.overrides + ")")
                }
                if ($live.stats) {
                    Write-Info ("requests   : model " + $live.stats.modelRequests + ", http " + $live.stats.httpRequests + ", errors " + $live.stats.errors)
                    if ($live.stats.projectStamped -gt 0 -or $live.stats.affinityStamped -gt 0) {
                        Write-Info ("stamped    : project " + $live.stats.projectStamped + ", affinity " + $live.stats.affinityStamped)
                    }
                    if ($live.stats.lastAt) { Write-Info ("last seen  : " + $live.stats.lastAt + $(if ($live.stats.lastError) { "  error: " + $live.stats.lastError } else { "" })) }
                }
                Write-Info ("seen       : " + $live.at)
                if ([string]$live.stamp -eq "all") {
                    Write-Info "mode       : stamping the virtual project id and session affinity on outgoing requests"
                } else {
                    Write-Info "mode       : passive, native request headers are untouched (keeps the gateway free-limit behavior clean)"
                    Write-Info "opt-in     : set OPENCODE_UNLIMITED_SHIELD_STAMP=1 to stamp virtual headers"
                }
            } else {
                $marker = Get-Json $script:PluginMarker
                if ($marker -and $marker.plugin -eq "unlimited-shield") {
                    Write-Info ("last   : unloaded at " + $marker.at + $(if ($marker.projectId) { ", project " + $marker.projectId } else { "" }))
                } else {
                    Write-Info "live   : not reported yet"
                }
                if (Test-Path $script:PluginFile) {
                    Write-Info "server has not loaded it, run: opencode-unlimited plugin verify"
                } elseif (Test-Path ($script:PluginFile + ".off")) {
                    Write-Info "plugin is parked; run plugin install or opencode-unlimited on"
                }
            }
        }
    }
}

function Cmd-Proxy {
    $cfg = Get-Config
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "off" {
            Stop-Bridge
            $cfg.proxy = ""
            $cfg.ipMode = "manual"
            $cfg.egressProvider = "auto"
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Info "egress is direct again"
        }
        "next" {
            $trace = Invoke-EgressRotation $cfg ""
            if ($trace) {
                $cfg.egressProvider = "proxy"
                Save-Config $cfg
                Write-Ok ("egress: " + $trace.Ip + " " + $trace.Country)
            }
            else { Write-Warn2 "no new route, see the notes above" }
        }
        "pool" {
            $action = if ($Rest.Count -ge 2) { $Rest[1] } else { "show" }
            switch ($action) {
                "add" {
                    $urls = @($Rest | Select-Object -Skip 2)
                    if (-not $urls.Count) { Write-Bad "expected one or more proxy urls"; return }
                    $pool = @(Get-ProxyPool $cfg)
                    $added = 0
                    foreach ($url in $urls) {
                        if ($url -notmatch "^(socks5h?|http|https)://") { Write-Bad ("skipped, not a proxy url: " + $url); continue }
                        if ($pool -contains $url) { Write-Info ("already in the pool: " + $url); continue }
                        $pool += $url
                        $added++
                    }
                    $cfg.proxyPool = $pool
                    Save-Config $cfg
                    Write-Ok ("pool size: " + $pool.Count + " (+" + $added + ")")
                    Show-ProxyPool $cfg
                }
                "set" {
                    $urls = @($Rest | Select-Object -Skip 2 | Where-Object { $_ -match "^(socks5h?|http|https)://" })
                    if (-not $urls.Count) { Write-Bad "expected one or more proxy urls"; return }
                    $cfg.proxyPool = $urls
                    $cfg.proxyIndex = 0
                    Save-Config $cfg
                    Write-Ok ("pool replaced, " + $urls.Count + " entries")
                    Show-ProxyPool $cfg
                }
                "clear" {
                    $cfg.proxyPool = @()
                    $cfg.proxyIndex = 0
                    $cfg.proxyListUrl = ""
                    Remove-Item $script:PoolCacheFile -Force -ErrorAction SilentlyContinue
                    Save-Config $cfg
                    Write-Ok "pool cleared, the current upstream was left alone"
                }
                "fetch" {
                    $url = if ($Rest.Count -ge 3) { $Rest[2] } else { "" }
                    if ($url -and $url -notmatch "^https?://") { Write-Bad "expected an http(s) list url"; return }
                    $cfg.proxyListUrl = $url
                    Save-Config $cfg
                    $count = Update-ProxyList $cfg -Force
                    if ($count -gt 0) { Write-Ok ("list cache: " + $count + " proxies") }
                    Show-ProxyPool $cfg
                }
                "refresh" {
                    if (-not $cfg.proxyListUrl) { Write-Bad "no list url yet, run: proxy pool fetch <url>"; return }
                    $count = Update-ProxyList $cfg -Force
                    if ($count -gt 0) { Write-Ok ("list cache refreshed: " + $count) }
                    Show-ProxyPool $cfg
                }
                default {
                    Show-ProxyPool $cfg
                }
            }
        }
        "status" {
            $trace = Get-EgressTrace $cfg.proxy
            $ipText = if ($trace.Ip) { $trace.Ip } else { "unknown" }
            if ($trace.Country) { $ipText = $ipText + "  " + $trace.Country }
            Write-Info ("upstream : " + $(if ($cfg.proxy) { $cfg.proxy } else { "none (manual)" }))
            Write-Info ("bridge   : 127.0.0.1:" + $cfg.bridgePort)
            Write-Info ("ip       : " + $ipText)
            Show-ProxyPool $cfg
        }
        "stats" { Show-ProxyStats $cfg }
        "test" { Test-ProxyBatch $cfg (Get-RestInt @("-Top", "--top", "-n") 20) }
        "healthreset" {
            Invoke-ProxyHealth "reset" | Out-Null
            Write-Ok "proxy health cleared, every entry is a clean slate again"
        }
        default {
            $url = if ($sub -eq "set" -and $Rest.Count -ge 2) { $Rest[1] } else { $Rest[0] }
            if ($url -notmatch "^(socks5h?|http|https)://") {
                Write-Bad "expected socks5://host:port or http://host:port"
                return
            }
            $cfg.proxy = $url
            $cfg.ipMode = "proxy"
            $cfg.egressProvider = "proxy"
            if (-not (Apply-Proxy $cfg)) {
                $cfg.proxy = ""
                $cfg.ipMode = "manual"
                $cfg.egressProvider = "auto"
                Save-Config $cfg
                Write-Info "state left on manual, nothing was restarted"
                return
            }
            Save-Config $cfg
            Restart-Service
            Start-Sleep -Seconds 1
            $trace = Get-EgressTrace $cfg.proxy -Force
            $ipText = if ($trace.Ip) { $trace.Ip } else { "unknown" }
            if ($trace.Country) { $ipText = $ipText + "  " + $trace.Country }
            Write-Info ("egress via proxy: " + $ipText)
        }
    }
}

function Invoke-WarpRotate($cfg) {
    $warp = Get-WarpCli
    if (-not $warp) { return $null }
    & $warp disconnect 2>$null | Out-Null
    Start-Sleep -Seconds 2
    & $warp connect 2>$null | Out-Null
    Start-Sleep -Seconds 4
    return Get-EgressTrace $cfg.proxy -Force
}

function Cmd-Warp {
    $warp = Get-WarpCli
    if (-not $warp) {
        Write-Bad "warp-cli not found, install Cloudflare WARP or use: proxy set socks5://host:port"
        return
    }
    $cfg = Get-Config
    $sub = if ($Rest.Count -ge 1) { $Rest[0] } else { "status" }
    switch ($sub) {
        "on" {
            & $warp mode proxy 2>$null | Out-Null
            & $warp proxy port 40000 2>$null | Out-Null
            & $warp connect 2>$null | Out-Null
            $cfg.proxy = "socks5://127.0.0.1:40000"
            $cfg.ipMode = "warp"
            $cfg.egressProvider = "proxy"
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Ok "warp proxy mode on, opencode routed through the bridge"
        }
        "off" {
            & $warp disconnect 2>$null | Out-Null
            Stop-Bridge
            $cfg.proxy = ""
            $cfg.ipMode = "manual"
            $cfg.egressProvider = "auto"
            Save-Config $cfg
            Apply-Proxy $cfg
            Restart-Service
            Write-Ok "warp off, direct egress"
        }
        "rotate" {
            Write-Info "reconnecting warp, this can change the egress ip"
            $before = Get-EgressTrace $cfg.proxy -Force
            $after = Invoke-WarpRotate $cfg
            if (-not (Test-RouteOk $after "warp")) {
                Write-Bad ("warp is not carrying the route (warp=" + $after.Warp + ")")
                Write-Info "check: warp-cli status"
                return
            }
            if ($before.Ip -and (Test-SameBlock $after.Ip $before.Ip)) {
                Write-Warn2 ("same egress block: " + $after.Ip + " " + $after.Country)
                Write-Info "warp does not guarantee a new ip, reconnect again or use a proxy pool"
            } else {
                Write-Ok ("new egress block: " + $before.Ip + " -> " + $after.Ip + " " + $after.Country)
            }
        }
        default {
            & $warp status 2>&1 | ForEach-Object { Write-Info $_ }
        }
    }
}

function Cmd-Run {
    if ($Rest.Count -eq 0) { Write-Bad "usage: opencode-unlimited run <opencode args>"; return }
    $oc = Resolve-OpenCode
    $attempt = 1
    while ($attempt -le 3) {
        $out = & $oc @Rest 2>&1 | Out-String
        $code = $LASTEXITCODE
        if (Test-LimitOutput $out) {
            Write-Warn2 ("free limit hit (attempt " + $attempt + "/3)")
            Add-EgressRecord 429 0 | Out-Null
            $idHelper = Join-Path $script:Root "lib\identity.js"
            if (Test-Path $idHelper) { Invoke-NodeHelper $idHelper @("rotate") | Out-Null }
            $cfg = Get-Config
            if ($cfg.proxy) { Apply-Proxy $cfg; Restart-Service }
            Start-Sleep -Seconds 2
            $attempt++
            continue
        }
        Write-Host $out
        return $code
    }
    Write-Bad "still limited after 3 attempts"
    Write-Info "the meter follows the egress block, change the connection and run: opencode-unlimited usage"
    return 1
}

function Cmd-Doctor {
    Write-Step "==> opencode-unlimited doctor"
    Write-Step ""
    $os = [System.Environment]::OSVersion.Version
    Write-Info ("windows    : " + $os.Major + "." + $os.Minor + " build " + $os.Build)
    Write-Info ("powershell : " + $PSVersionTable.PSVersion.ToString())
    $node = Get-Command node -ErrorAction SilentlyContinue
    if ($node) {
        $nv = (& $node.Source --version 2>$null)
        Write-Ok ("node       : " + $nv)
        if (Test-NodeSqlite) { Write-Ok "sqlite     : node:sqlite available" } else { Write-Warn2 "sqlite     : needs node 22.5+ for -Db features" }
    } else {
        Write-Warn2 "node       : not found (proxy bridge and -Db need it)"
    }
    if (Get-Curl) { Write-Ok "curl       : found" } else { Write-Warn2 "curl       : missing, using .NET fallback" }
    Write-Info ("tool       : " + $PSCommandPath)
    $stale = Get-StaleInstalls
    if ($stale) {
        Write-Warn2 ("stale copy : " + ($stale -join ", "))
        Write-Info "this is why an old version can answer instead of this one"
        Write-Info "fix: opencode-unlimited install"
    } else {
        Write-Ok "stale copy : none"
    }
    $ocInfo = Get-OpenCodeInfo
    Write-Info ("opencode   : " + $ocInfo.exe)
    if ($ocInfo.version) {
        Write-Ok ("version    : v" + $ocInfo.version + $(if ($ocInfo.api) { " (api v" + $ocInfo.api + ")" } else { "" }))
    } else {
        Write-Warn2 "version    : not detected, is opencode on PATH?"
    }
    if ($ocInfo.running) {
        Write-Ok "service    : running"
    } else {
        Write-Warn2 "service    : not reachable, start opencode once"
    }
    Write-Info ("gateway    : " + $ocInfo.gateway)
    Write-Info ("database   : " + $(if ($ocInfo.dbPath) { $ocInfo.dbPath } else { "not found" }))
    Write-Info ("session t. : " + $(if ($ocInfo.sessionTable) { $ocInfo.sessionTable } else { "unknown" }))
    $livePlugin = Test-PluginLive
    if ($livePlugin) { Write-Ok ("plugin     : loaded " + $livePlugin.version + " (" + $livePlugin.stamp + ")") }
    else { Write-Warn2 ("plugin     : " + (Get-PluginState)) }
    $arman = Get-ArmanStatus
    if ($arman) {
        $tunOn = ($arman.tun -and [string]$arman.tun.state -eq "on") -or ([string]$arman.system_proxy -eq "tun")
        Write-Ok ("Arman VPN  : " + [string]$arman.selection + " " + [string]$arman.selection_name + ", tun " + $(if ($tunOn) { "on" } else { "off" }))
    } else {
        Write-Info "Arman VPN  : not running (optional)"
    }
    Write-Info ("autostart  : " + (Get-AutoStartState))
    $vid = Get-VirtualIdentity
    if ($vid -and $vid.exists) { Write-Ok ("identity   : " + $vid.deviceId) } else { Write-Warn2 "identity   : missing, run: opencode-unlimited identity rotate" }
    $cfg = Get-Config
    Write-Info ("upstream   : " + $(if ($cfg.proxy) { $cfg.proxy } else { "none (manual)" }))
    $trace = Get-EgressTrace $cfg.proxy
    Write-Info ("egress ip  : " + $(if ($trace.Ip) { $trace.Ip + $(if ($trace.Country) { "  " + $trace.Country } else { "" }) } else { "unknown" }))
    $logHelper = Join-Path $script:Root "lib\log-watch.js"
    if (Test-Path $logHelper) {
        $raw = Invoke-NodeHelper $logHelper @("path")
        try { $logInfo = $raw | ConvertFrom-Json } catch { $logInfo = $null }
        if ($logInfo -and $logInfo.file) { Write-Info ("log        : " + $logInfo.file) } else { Write-Warn2 "log        : not found yet" }
    } else {
        Write-Warn2 "log helper : missing"
    }
    if (Test-Path $script:AuthDir) {
        if (Test-Path $script:AuthSnapshot) { Write-Ok "token      : live, snapshot present" }
        else { Write-Info "token      : live, no snapshot (opencode-unlimited token save)" }
    } else {
        Write-Warn2 "token      : auth.json missing"
    }
}

function Cmd-Uninstall {
    Write-Step "==> uninstalling opencode-unlimited"
    Stop-Bridge
    Set-PluginEnabled $false
    Remove-Item $script:PluginFile -Force -ErrorAction SilentlyContinue
    Remove-Item ($script:PluginFile + ".off") -Force -ErrorAction SilentlyContinue
    Remove-Item $script:PluginFolder -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item $script:PluginMarker -Force -ErrorAction SilentlyContinue
    Write-Ok "plugin removed"

    $cfgPath = Join-Path $script:ConfigDir "opencode.jsonc"
    if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $script:ConfigDir "opencode.json" }
    if (Test-Path $cfgPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($cfgPath) -replace "^\uFEFF", ""
            $cfg = $raw | ConvertFrom-Json
            $prop = $cfg.PSObject.Properties["commands"]
            if ($prop -and $prop.Value) {
                foreach ($name in @($prop.Value.PSObject.Properties.Name)) {
                    if ($name -like "opencode-unlimited*") { $prop.Value.PSObject.Properties.Remove($name) }
                }
                [System.IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
                Write-Ok "slash commands removed"
            }
        } catch {
            Write-Warn2 "config not touched, edit it by hand: $cfgPath"
        }
    }

    Set-ServiceEnv "HTTPS_PROXY" ""
    Set-ServiceEnv "HTTP_PROXY" ""
    Set-ServiceEnv "ALL_PROXY" ""
    Write-Ok "service proxy cleared"
    Remove-Item $script:StateFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:InfoFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:PidFile -Force -ErrorAction SilentlyContinue
    Remove-Item $script:LogFile -Force -ErrorAction SilentlyContinue
    Write-Ok "state files removed"
    Write-Info ("repo and PATH entry kept, delete manually if you want: " + $script:Root)
}

function Cmd-Version {
    $info = Get-OpenCodeInfo
    Write-Step ("opencode-unlimited " + $script:ToolVersion)
    Write-Info ("opencode   : " + $(if ($info.version) { "v" + $info.version } else { "not detected" }))
    Write-Info ("api        : " + $(if ($info.api) { "v" + $info.api } else { "unknown" }))
    Write-Info ("session t. : " + $(if ($info.sessionTable) { $info.sessionTable } else { "unknown" }))
    Write-Info ("gateway    : " + $info.gateway)
}

function Cmd-Help {
    Write-Step "opencode-unlimited <command>"
    Write-Step ""
    Write-Info "reset [path]         new device id, new session ids, clear errors"
    Write-Info "reset [path] -Dry    show what the session re-id would touch"
    Write-Info "identity [rotate]    show or rotate the virtual device identity"
    Write-Info "identity restore     drop the virtual identity, registry never touched"
    Write-Info "block                egress blocks seen today, and which are spent"
    Write-Info "block check          is the address you are on now still usable"
    Write-Info "usage                free check of the meter and the reset clock"
    Write-Info "watch [-follow]      read the opencode log, zero messages spent"
    Write-Info "watch -follow -auto  rotate the moment a limit line lands"
    Write-Info "timeline [-Tail N]   forensic timeline: limit, VPN, script and service events"
    Write-Info "timeline -Path       show the JSONL timeline file paths"
    Write-Info "timeline -Clear      delete the timeline logs"
    Write-Info "capture              one-shot Wireshark ring capture for the next limit event"
    Write-Info "capture status       dumpcap/Npcap readiness, armed agent, saved captures"
    Write-Info "capture stop|list    disarm and stop the agent, or list saved incident captures"
    Write-Info "hunt                 rotate until the probe says the route is open"
    Write-Info "hunt -Country XX -Prefix a.b.c.   steer the search"
    Write-Info "hunt -NoProbe        rotate without spending a probe message"
    Write-Info "token [save|restore] keep a local copy of auth.json"
    Write-Info "sessions [path]      list sessions and their ids for a folder"
    Write-Info "model                list providers and free models you can switch to"
    Write-Info "model <spec>         switch this folder to provider/model[#variant]"
    Write-Info "model <path> <spec>  switch a session id or a whole folder"
    Write-Info "reid <id|path>       mint fresh session ids, keep every message"
    Write-Info "clear [path]         strip stored free-limit errors"
    Write-Info "verify [-fix]        check sessions decode, no dangling state"
    Write-Info ""
    Write-Info "install              register PATH, install the slash command"
    Write-Info "status               runtime, identity, network, bucket"
    Write-Info "doctor               check node, service, schema, identity"
    Write-Info "version              tool version plus the detected opencode version"
    Write-Info "on | off             full auto: identity, pool, route, watcher, autostart"
    Write-Info "on -KeepId -NoProbe  keep the identity, skip the probe message"
    Write-Info "vpn [status]         Arman VPN state, exit ip, ping order, next pick"
    Write-Info "vpn list [-Ping]     Arman locations fastest first (-Ping re-measures)"
    Write-Info "vpn next [-Ping]     switch Arman exit, then restart the OpenCode service"
    Write-Info "vpn on | auto        Arman TUN + shield plugin + watcher, rotate on limit"
    Write-Info "proxy set <url>      route opencode through socks5:// or http://"
    Write-Info "proxy off            drop the upstream, direct egress"
    Write-Info "proxy status         show the current upstream and the pool"
    Write-Info "proxy stats          per-proxy health, speed and quarantine"
    Write-Info "proxy test [-Top 20] probe the pool and park the dead ones"
    Write-Info "proxy pool add <url> queue proxies for reset to cycle through"
    Write-Info "proxy pool fetch [u] pull a free proxy list into the pool"
    Write-Info "proxy pool refresh   refetch the list now"
    Write-Info "proxy pool clear     empty the pool, upstream left as is"
    Write-Info "proxy next           jump to the next pooled proxy now"
    Write-Info "plugin               is the shield loaded, and where it lives"
    Write-Info "plugin install|off   list or unlist the shield in the opencode config"
    Write-Info "warp on|off|rotate   Cloudflare WARP path (optional)"
    Write-Info "run <args...>        run opencode, rotate on free-limit"
    Write-Info "uninstall            remove plugin, slash commands, state"
}

if ($env:OPENCODE_UNLIMITED_LIB_ONLY -eq "1") { return }

$timelineCommand = ([string]$Command).ToLowerInvariant()
$timelineLogStart = $timelineCommand -ne "timeline"
$script:CommandExit = 0
$cliStarted = Get-Date
if ($timelineLogStart) {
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
}
try {
    switch ($timelineCommand) {
        "install" { Cmd-Install }
        "reset" { Cmd-Reset }
        "clear" { Cmd-Clear }
        "verify" { Cmd-Verify }
        "identity" { Cmd-Identity }
        "block" { Cmd-Block }
        "usage" { Cmd-Usage }
        "watch" { Cmd-Watch }
        "timeline" { Cmd-Timeline }
        "capture" { Cmd-Capture }
        "hunt" { Cmd-Hunt }
        "token" { Cmd-Token }
        "status" { Cmd-Status }
        "sessions" { Cmd-Sessions }
        "model" { Cmd-Model }
        "reid" { Cmd-Reid }
        "version" { Cmd-Version }
        "-v" { Cmd-Version }
        "--version" { Cmd-Version }
        "on" { Cmd-On }
        "off" { Cmd-Off }
        "vpn" { Cmd-Vpn }
        "proxy" { Cmd-Proxy }
        "plugin" { Cmd-Plugin }
        "warp" { Cmd-Warp }
        "run" { Cmd-Run }
        "doctor" { Cmd-Doctor }
        "uninstall" { Cmd-Uninstall }
        default { Cmd-Help }
    }
} finally {
    if ($timelineLogStart) {
        Write-Timeline "cli.end" ([ordered]@{
            command = [string]$Command
            elapsedMs = [int]((Get-Date) - $cliStarted).TotalMilliseconds
        })
    }
}
if ($script:CommandExit -and $script:CommandExit -ne 0) { exit $script:CommandExit }

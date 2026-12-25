$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MockArman.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

$mock = Start-MockArman -Token "test-token"
$tokenDir = New-MockTokenDir "test-token"
$helperDir = New-TempDir "vpn-helper"

$helperOk = Join-Path $helperDir "fake-capture-ok.ps1"
[System.IO.File]::WriteAllText($helperOk, @'
param([Parameter(Position = 0)][string]$Action = "arm", [string]$ConfigDir = "")
$log = $env:OPENCODE_UNLIMITED_FAKE_CAPTURE_LOG
if ($log) {
    $line = $Action + "|" + $ConfigDir + "`n"
    [System.IO.File]::AppendAllText($log, $line, (New-Object System.Text.UTF8Encoding($false)))
}
Write-Output ("fake capture " + $Action)
exit 0
'@, (New-Object System.Text.UTF8Encoding($false)))

$helperFail = Join-Path $helperDir "fake-capture-fail.ps1"
[System.IO.File]::WriteAllText($helperFail, @'
param([Parameter(Position = 0)][string]$Action = "arm", [string]$ConfigDir = "")
Write-Output "fake capture failure"
exit 1
'@, (New-Object System.Text.UTF8Encoding($false)))

function New-VpnOnEnv([string]$Api = $mock.Url, [string]$CaptureHelper = $helperOk, [string]$CaptureLog = "") {
    $env = @{
        OPENCODE_UNLIMITED_ARMAN_API = $Api
        OPENCODE_UNLIMITED_ARMAN_DIR = $tokenDir
        OPENCODE_UNLIMITED_TRACE_URL = ($Api + "/trace")
        OPENCODE_UNLIMITED_ARMAN_EXE = "C:\nonexistent\arman-vpn.exe"
        OPENCODE_UNLIMITED_OPENCODE = "C:\nonexistent\opencode.cmd"
        OPENCODE_UNLIMITED_CAPTURE_HELPER = $CaptureHelper
    }
    if ($CaptureLog) { $env["OPENCODE_UNLIMITED_FAKE_CAPTURE_LOG"] = $CaptureLog }
    return $env
}

try {
    Write-TestSuite "vpn on: orchestration with mock Arman"

    Run-Test "vpn on enables TUN, saves Arman config, installs shield, starts watcher and arms capture" {
        $tmp = New-TempDir "vpnon-ok"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60 } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $captureLog = Join-Path $tmp "capture.log"
            Write-JsonFile (Join-Path $cfg "unlimited.json") ([ordered]@{
                model = "keep-model"
                proxy = "http://127.0.0.1:9"
                ipMode = "proxy"
                egressProvider = "proxy"
                autoMode = $false
                customKey = "kept"
            })
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv -CaptureLog $captureLog) -Body {
                $calls = New-Object System.Collections.ArrayList
                function Stop-Bridge { [void]$calls.Add("stop-bridge") }
                function Clear-ServiceProxyEnv { [void]$calls.Add("clear-proxy"); return $true }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return [pscustomobject]@{ PreviousPid = 100; Pid = 200; Version = "9.9.9"; Url = "http://127.0.0.1:4096"; Changed = $true } }
                function Test-PluginLive { [void]$calls.Add("plugin-live"); return [pscustomobject]@{ plugin = "unlimited-shield"; loaded = $true; version = "2.0.2"; appVersion = "9.9.9" } }
                function Wait-PluginLive { param([int]$Seconds = 12, $Since = $null) [void]$calls.Add("plugin-wait"); return $null }
                function Stop-WatcherDaemon { [void]$calls.Add("stop-watcher") }
                function Start-WatcherDaemon { [void]$calls.Add("start-watcher"); return $true }
                function Install-AutoStart { [void]$calls.Add("autostart"); return $true }

                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman TUN on: BG  203.0.113.10"
                Assert-Contains $out "ping order: DE 20ms  NL 25ms  BG 30ms  FR 40ms"
                Assert-Contains $out "on limit  : moves to DE Germany  [20 ms]"
                Assert-Contains $out "auto mode: Arman TUN + shield plugin + watcher"
                Assert-Contains $out "capture  : armed (one-shot for the next limit; see: opencode-unlimited capture status)"
                Assert-Contains $out "shield loaded: plugin 2.0.2 in opencode 9.9.9"
                Assert-Contains $out "autostart: Startup folder launcher (no admin rights required)"
                Assert-ArrayEqual @($calls) @("stop-bridge", "clear-proxy", "restart", "plugin-live", "stop-watcher", "start-watcher", "autostart")
            }
            $saved = Read-JsonFile (Join-Path $cfg "unlimited.json")
            Assert-Equal $saved.proxy ""
            Assert-Equal $saved.ipMode "manual"
            Assert-Equal $saved.egressProvider "arman"
            Assert-Equal $saved.autoMode $true
            Assert-Equal $saved.autoStart $true
            Assert-Equal $saved.model "keep-model"
            Assert-Equal $saved.customKey "kept"
            Assert-FileExists (Join-Path $cfg "plugins\unlimited-shield\index.js")
            $globalCfg = Read-JsonFile (Join-Path $cfg "opencode.json")
            Assert-ArrayEqual @($globalCfg.plugins) @("./plugins/unlimited-shield")
            $capture = [System.IO.File]::ReadAllText($captureLog).Trim()
            Assert-Contains $capture ("arm|" + $cfg)
            $done = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "vpn.on.done")
            Assert-Equal $done.Count 1
            Assert-Equal $done[0].data.selection "BG"
            Assert-Equal $done[0].data.serviceRefreshed $true
            Assert-Equal ([int]$done[0].data.servicePid) 200
            Assert-Equal $done[0].data.watcher $true
            Assert-Equal $done[0].data.captureArmed $true
            Assert-Equal $done[0].data.autostart $true
            Assert-Equal $done[0].data.timeline (Join-Path $cfg "unlimited-timeline.jsonl")
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "vpn on powers a stopped proxy on and reports partial failures without throwing" {
        $tmp = New-TempDir "vpnon-degraded"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{
                statusPatch = @{
                    state = @{ phase = "stopped"; message = "Proxy stopped" }
                    tun = @{ state = "off" }
                    system_proxy = ""
                }
                powerDelayMs = 60
            } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv -CaptureHelper $helperFail) -Body {
                function Stop-Bridge { }
                function Restart-Service { param([int]$WaitSec = 25) return $null }
                function Test-PluginLive { return $null }
                function Wait-PluginLive { param([int]$Seconds = 12, $Since = $null) return $null }
                function Get-OpenCodeInfo { param([switch]$Refresh) return [pscustomobject]@{ exe = ""; running = $false } }
                function Stop-WatcherDaemon { }
                function Start-WatcherDaemon { return $false }
                function Install-AutoStart { return $false }

                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman TUN on: BG  203.0.113.10"
                Assert-Contains $out "opencode service did not confirm a fresh process"
                Assert-Contains $out "shield installed and listed, but OpenCode has not reported a fresh load"
                Assert-Contains $out "Arman TUN and shield are ready, but the watcher did not stay up"
                Assert-Contains $out "capture  : not armed (check: opencode-unlimited capture status)"
            }
            $state = Get-MockArmanState $mock
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/power" }).Count 1
            $done = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "vpn.on.done")
            Assert-Equal $done.Count 1
            Assert-Equal $done[0].data.serviceRefreshed $false
            Assert-Equal ([int]$done[0].data.servicePid) 0
            Assert-Equal $done[0].data.watcher $false
            Assert-Equal $done[0].data.captureArmed $false
            Assert-Equal $done[0].data.autostart $false
            $saved = Read-JsonFile (Join-Path $cfg "unlimited.json")
            Assert-Equal $saved.egressProvider "arman"
            Assert-Equal $saved.autoStart $false
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "vpn on fails clearly when the Arman API is unreachable" {
        $tmp = New-TempDir "vpnon-down"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Write-JsonFile (Join-Path $cfg "unlimited.json") ([ordered]@{ egressProvider = "proxy"; proxy = "http://127.0.0.1:9"; marker = "unchanged" })
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv -Api "http://127.0.0.1:1") -Body {
                $calls = New-Object System.Collections.ArrayList
                function Start-ArmanClient { param([int]$WaitSeconds = 30) [void]$calls.Add("start"); return $null }
                function Stop-Bridge { [void]$calls.Add("stop-bridge") }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return $null }
                function Start-WatcherDaemon { [void]$calls.Add("watcher"); return $true }
                function Install-AutoStart { [void]$calls.Add("autostart"); return $true }

                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman VPN is not answering at http://127.0.0.1:1"
                Assert-Contains $out "install/open Arman VPN once, set TUN mode, then rerun: opencode-unlimited vpn on"
                Assert-ArrayEqual @($calls) @("start")
            }
            $saved = Read-JsonFile (Join-Path $cfg "unlimited.json")
            Assert-Equal $saved.egressProvider "proxy"
            Assert-Equal $saved.marker "unchanged"
            Assert-Equal @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "vpn.on.done").Count 0
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "vpn on reports when Arman answers but TUN never comes up" {
        $tmp = New-TempDir "vpnon-notun"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv) -Body {
                function Enable-ArmanTun { param([int]$StartWaitSec = 30, [int]$PowerWaitSec = 30) return $null }
                function Stop-Bridge { throw "config must not be touched when TUN fails" }
                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman VPN did not reach the running TUN state"
                Assert-Contains $out "make sure Arman is set to TUN mode, then rerun: opencode-unlimited vpn on"
            }
            Assert-PathMissing (Join-Path $cfg "unlimited.json")
            Assert-Equal @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "vpn.on.done").Count 0
        } finally {
            Remove-TempDirSafe $tmp
        }
    }
} finally {
    Stop-MockArman $mock
    Remove-TempDirSafe $tokenDir
    Remove-TempDirSafe $helperDir
}

Complete-TestRun

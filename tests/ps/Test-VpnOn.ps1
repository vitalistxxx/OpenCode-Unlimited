$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MockArman.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

$mock = Start-MockArman -Token "test-token"
$tokenDir = New-MockTokenDir "test-token"

function New-VpnOnEnv([string]$Api = $mock.Url) {
    $env = @{
        OPENCODE_UNLIMITED_ARMAN_API = $Api
        OPENCODE_UNLIMITED_ARMAN_DIR = $tokenDir
        OPENCODE_UNLIMITED_TRACE_URL = ($Api + "/trace")
        OPENCODE_UNLIMITED_ARMAN_EXE = "C:\nonexistent\arman-vpn.exe"
        OPENCODE_UNLIMITED_OPENCODE = "C:\nonexistent\opencode.cmd"
    }
    return $env
}

try {
    Write-TestSuite "vpn on: orchestration with mock Arman"

    Run-Test "vpn on enables TUN, clears stale proxy env, restarts service, starts watcher and autostart" {
        $tmp = New-TempDir "vpnon-ok"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60 } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv) -Body {
                $calls = New-Object System.Collections.ArrayList
                function Test-ServiceProxyEnv { [void]$calls.Add("check-proxy"); return $true }
                function Clear-ServiceProxyEnv { [void]$calls.Add("clear-proxy"); return $true }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return [pscustomobject]@{ PreviousPid = 100; Pid = 200; Version = "9.9.9"; Url = "http://127.0.0.1:4096"; Changed = $true } }
                function Stop-WatcherDaemon { [void]$calls.Add("stop-watcher") }
                function Start-WatcherDaemon { [void]$calls.Add("start-watcher"); return $true }
                function Install-AutoStart { [void]$calls.Add("autostart"); return $true }

                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman TUN on: BG  203.0.113.10"
                Assert-Contains $out "opencode service proxy cleared; Arman TUN carries the traffic"
                Assert-Contains $out "opencode service now uses the active Arman exit"
                Assert-Contains $out "ping order: DE 20ms  NL 25ms  BG 30ms  FR 40ms"
                Assert-Contains $out "on limit  : moves to DE Germany  [20 ms]"
                Assert-Contains $out "auto mode: Arman TUN + watcher"
                Assert-NotContains $out "plugin"
                Assert-Contains $out "autostart: Startup folder launcher (no admin rights required)"
                Assert-ArrayEqual @($calls) @("check-proxy", "clear-proxy", "restart", "stop-watcher", "start-watcher", "autostart")
                $done = @(Find-TimelineEvents $script:TimelineFile "vpn.on.done")
                Assert-Equal $done.Count 1
                Assert-Equal $done[0].data.selection "BG"
                Assert-Equal $done[0].data.serviceRefreshed $true
                Assert-Equal ([int]$done[0].data.servicePid) 200
                Assert-Equal $done[0].data.watcher $true
                Assert-Equal $done[0].data.autostart $true
                Assert-Equal $done[0].data.timeline $script:TimelineFile
                Assert-True ($null -eq $done[0].data.PSObject.Properties["shield"])
                Assert-Equal $script:CommandExit 0
            }
            Assert-PathMissing (Join-Path $cfg "unlimited.json")
            Assert-PathMissing (Join-Path $cfg "plugins")
            Assert-PathMissing (Join-Path $cfg "opencode.json")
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
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv) -Body {
                function Test-ServiceProxyEnv { return $false }
                function Restart-Service { param([int]$WaitSec = 25) return $null }
                function Stop-WatcherDaemon { }
                function Start-WatcherDaemon { return $false }
                function Install-AutoStart { return $false }

                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman TUN on: BG  203.0.113.10"
                Assert-Contains $out "service proxy: direct (Arman TUN carries the traffic)"
                Assert-Contains $out "opencode service did not confirm a fresh process"
                Assert-Contains $out "Arman TUN is ready, but the watcher did not stay up"
                $done = @(Find-TimelineEvents $script:TimelineFile "vpn.on.done")
                Assert-Equal $done.Count 1
                Assert-Equal $done[0].data.serviceRefreshed $false
                Assert-Equal ([int]$done[0].data.servicePid) 0
                Assert-Equal $done[0].data.watcher $false
                Assert-Equal $done[0].data.autostart $false
                Assert-Equal $script:CommandExit 1
            }
            $state = Get-MockArmanState $mock
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/power" }).Count 1
            Assert-PathMissing (Join-Path $cfg "unlimited.json")
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "vpn on fails clearly when the Arman API is unreachable" {
        $tmp = New-TempDir "vpnon-down"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv -Api "http://127.0.0.1:1") -Body {
                $calls = New-Object System.Collections.ArrayList
                function Start-ArmanClient { param([int]$WaitSeconds = 30) [void]$calls.Add("start"); return $null }
                function Test-ServiceProxyEnv { [void]$calls.Add("check-proxy"); return $false }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return $null }
                function Start-WatcherDaemon { [void]$calls.Add("watcher"); return $true }
                function Install-AutoStart { [void]$calls.Add("autostart"); return $true }

                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman VPN is not answering at http://127.0.0.1:1"
                Assert-Contains $out "install/open Arman VPN once, set TUN mode, then rerun: opencode-unlimited vpn on"
                Assert-ArrayEqual @($calls) @("start")
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "vpn.on.done").Count 0
                Assert-Equal $script:CommandExit 1
            }
            Assert-PathMissing (Join-Path $cfg "unlimited.json")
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
                function Test-ServiceProxyEnv { throw "service proxy must not be touched when TUN fails" }
                function Restart-Service { param([int]$WaitSec = 25) throw "service must not be restarted when TUN fails" }
                function Start-WatcherDaemon { throw "watcher must not start when TUN fails" }
                function Install-AutoStart { throw "autostart must not be installed when TUN fails" }
                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "Arman VPN did not reach the running TUN state"
                Assert-Contains $out "make sure Arman is set to TUN mode, then rerun: opencode-unlimited vpn on"
                Assert-Equal $script:CommandExit 1
            }
            Assert-PathMissing (Join-Path $cfg "unlimited.json")
            Assert-Equal @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "vpn.on.done").Count 0
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "vpn on warns when stale service proxy env cannot be cleared" {
        $tmp = New-TempDir "vpnon-proxy-stuck"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-VpnOnEnv) -Body {
                function Test-ServiceProxyEnv { return $true }
                function Clear-ServiceProxyEnv { return $false }
                function Restart-Service { param([int]$WaitSec = 25) return [pscustomobject]@{ PreviousPid = 100; Pid = 200; Version = "9.9.9"; Url = ""; Changed = $true } }
                function Stop-WatcherDaemon { }
                function Start-WatcherDaemon { return $true }
                function Install-AutoStart { return $true }
                $out = Capture-Output { Cmd-VpnOn }
                Assert-Contains $out "opencode service proxy env is still set"
                Assert-NotContains $out "opencode service proxy cleared"
                Assert-Equal $script:CommandExit 1
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }
} finally {
    Stop-MockArman $mock
    Remove-TempDirSafe $tokenDir
}

Complete-TestRun

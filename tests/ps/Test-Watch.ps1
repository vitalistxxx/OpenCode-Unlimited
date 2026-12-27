$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MockArman.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

$mock = Start-MockArman -Token "test-token"
$tokenDir = New-MockTokenDir "test-token"
$fakeOpenCode = Join-Path $script:TestsDir "fake-opencode.cmd"

function New-WatchEnv([string]$userHome, [string]$Api = $mock.Url, [string]$FakeState = "") {
    $env = @{
        HOME = $userHome
        USERPROFILE = $userHome
        OPENCODE_UNLIMITED_ARMAN_API = $Api
        OPENCODE_UNLIMITED_ARMAN_DIR = $tokenDir
        OPENCODE_UNLIMITED_TRACE_URL = ($Api + "/trace")
        OPENCODE_UNLIMITED_ARMAN_EXE = "C:\nonexistent\arman-vpn.exe"
        OPENCODE_UNLIMITED_OPENCODE = $fakeOpenCode
    }
    if ($FakeState) { $env["OPENCODE_UNLIMITED_FAKE_STATE"] = $FakeState }
    return $env
}

function New-LogFile([string]$userHome) {
    $dir = Join-Path $userHome ".local\share\opencode\log"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $file = Join-Path $dir "opencode.log"
    if (-not (Test-Path -LiteralPath $file)) {
        [System.IO.File]::WriteAllText($file, "", (New-Object System.Text.UTF8Encoding($false)))
    }
    return $file
}

function Add-LogLine([string]$File, [string]$Message, [string]$Run = "aaaa1111", [string]$Level = "ERROR") {
    $stamp = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
    $line = 'timestamp=' + $stamp + ' level=' + $Level + ' message="' + $Message + '" run=' + $Run + "`n"
    [System.IO.File]::AppendAllText($File, $line, (New-Object System.Text.UTF8Encoding($false)))
}

try {
    Write-TestSuite "watch: Cmd-Watch without Arman rotation"

    Run-Test "watch reports a failed scan when no opencode log exists" {
        $tmp = New-TempDir "watch-nolog"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            # simulate a missing log directory by pointing HOME at an empty folder
            $emptyHome = Join-Path $tmp "empty-home"
            New-Item -ItemType Directory -Path $emptyHome -Force | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $emptyHome) -Body {
                $Rest = @()
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "no opencode log found"
                $failed = @(Find-TimelineEvents $script:TimelineFile "watch.scan_failed")
                Assert-Equal $failed.Count 1
                Assert-Equal $failed[0].data.follow $false
                Assert-Equal $failed[0].data.auto $false
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "watch.done").Count 0
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch with a fresh log and no events finishes cleanly" {
        $tmp = New-TempDir "watch-empty"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "INFO boot ok" "aaaa0000" "INFO"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                $Rest = @("-All")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "log    : $logFile"
                Assert-Contains $out "no free-limit line in the new part of the log"
                Assert-Contains $out "pass -all to rescan the whole file, -follow to keep tailing"
                $start = @(Find-TimelineEvents $script:TimelineFile "watch.start")
                Assert-Equal $start.Count 1
                Assert-Equal $start[0].data.all $true
                Assert-Equal ([int]$start[0].data.events) 0
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "limit.detected").Count 0
                $done = @(Find-TimelineEvents $script:TimelineFile "watch.done")
                Assert-Equal $done.Count 1
                Assert-Equal ([int]$done[0].data.rotateSeen) 0
                Assert-Equal $done[0].data.handled $false
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "rate-limit lines become limit.rate only, without rotation hints" {
        $tmp = New-TempDir "watch-rate"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "rate limit exceeded" "aaaa1111"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                $Rest = @("-All")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "rate limit at"
                Assert-Contains $out "[rate limit]"
                Assert-Contains $out "that is a throttle"
                Assert-NotContains $out "next: opencode-unlimited vpn next"
                $rate = @(Find-TimelineEvents $script:TimelineFile "limit.rate")
                Assert-Equal $rate.Count 1
                Assert-Equal $rate[0].data.run "aaaa1111"
                Assert-Equal $rate[0].data.reason "rate limit"
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "limit.detected").Count 0
                $done = @(Find-TimelineEvents $script:TimelineFile "watch.done")
                Assert-Equal ([int]$done[0].data.rotateSeen) 0
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch without -auto reports the limit and points at manual rotation" {
        $tmp = New-TempDir "watch-manual"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "free usage limit reached" "aaaa1111"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                $Rest = @("-All")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "limit at"
                Assert-Contains $out "free usage limit reached"
                Assert-Contains $out "run=aaaa1111"
                Assert-Contains $out "next: opencode-unlimited vpn next   (Arman VPN)"
                Assert-Contains $out "auto: opencode-unlimited watch -follow -auto"
                $detected = @(Find-TimelineEvents $script:TimelineFile "limit.detected")
                Assert-Equal $detected.Count 1
                Assert-Equal $detected[0].data.run "aaaa1111"
                Assert-Equal $detected[0].data.reason "free usage limit"
                Assert-Equal $detected[0].data.log $logFile
                $done = @(Find-TimelineEvents $script:TimelineFile "watch.done")
                Assert-Equal ([int]$done[0].data.rotateSeen) 1
                Assert-Equal $done[0].data.handled $false
            }
            $state = Get-MockArmanState $mock
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/location" }).Count 0
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch tolerates a malformed timestamp in a limit line" {
        $tmp = New-TempDir "watch-bad-stamp"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            [System.IO.File]::AppendAllText($logFile, "timestamp=not-a-date level=ERROR message=`"free usage limit reached`" run=badc0de`n", (New-Object System.Text.UTF8Encoding($false)))
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                $Rest = @("-All")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "limit at not-a-date"
                Assert-Contains $out "run=badc0de"
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "limit.detected").Count 1
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch -follow retries while the log is missing and logs recovery" {
        $tmp = New-TempDir "watch-follow-retry"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                $global:OcuRetryCalls = 0
                function Invoke-NodeHelper {
                    param([string]$Helper, [string[]]$HelperArgs)
                    $global:OcuRetryCalls += 1
                    if ($global:OcuRetryCalls -eq 1) {
                        return '{"error":"no log file","file":"","from":0,"offset":0,"size":0,"events":[],"counts":{"rotate":0,"ask":0,"noop":0}}'
                    }
                    return '{"file":"C:/fake/opencode.log","from":0,"offset":10,"size":10,"events":[],"counts":{"rotate":0,"ask":0,"noop":0}}'
                }
                function Start-Sleep {
                    param([int]$Seconds)
                    if ($global:OcuRetryCalls -ge 2) { throw "stop-test-loop" }
                }
                $Rest = @("-Follow")
                $caught = ""
                try { Capture-Output { Cmd-Watch } | Out-Null } catch { $caught = [string]$_.Exception.Message }
                if ($caught -ne "stop-test-loop") { throw ("unexpected watcher failure: " + $caught) }
                Assert-Equal $script:CommandExit 0
                $failed = @(Find-TimelineEvents $script:TimelineFile "watch.scan_failed")
                Assert-Equal $failed.Count 1
                Assert-Equal $failed[0].data.follow $true
                Assert-Contains ([string]$failed[0].data.detail) "no opencode log found"
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "watch.recovered").Count 1
                Assert-Equal @(Find-TimelineEvents $script:TimelineFile "watch.start").Count 1
            }
        } finally {
            Remove-Variable OcuRetryCalls -Scope Global -ErrorAction SilentlyContinue
            Remove-TempDirSafe $tmp
        }
    }

    Write-TestSuite "watch: Cmd-Watch -auto against mock Arman"

    Run-Test "watch -auto rotates Arman, refreshes service and sets the stale run" {
        $tmp = New-TempDir "watch-auto"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.7"; traceCountry = "DE" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "free usage limit reached" "abc12345"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                $calls = New-Object System.Collections.ArrayList
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return [pscustomobject]@{ PreviousPid = 100; Pid = 200; Version = "9.9.9"; Url = "http://127.0.0.1:4096"; Changed = $true } }
                $Rest = @("-All", "-Auto")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "Arman TUN is active (BG), rotating it"
                Assert-Contains $out "Arman moved: BG -> DE Germany  exit 203.0.113.20"
                Assert-Contains $out "OpenCode service restarted on the new exit"
                Assert-Contains $out "waiting for a fresh line from the new server run"
                Assert-ArrayEqual @($calls) @("restart")
            }
            $kinds = Get-TimelineKinds (Join-Path $cfg "unlimited-timeline.jsonl")
            foreach ($kind in @("watch.start", "limit.detected", "rotation.dispatch", "vpn.rotate.begin", "vpn.switch.request", "vpn.rotate.ok", "stale_run.set", "watch.done")) {
                Assert-True ($kinds -contains $kind) ("missing timeline kind " + $kind)
            }
            $stale = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "stale_run.set")
            Assert-Equal $stale.Count 1
            Assert-Equal $stale[0].data.oldRun "abc12345"
            Assert-Equal ([int]$stale[0].data.previousServicePid) 100
            Assert-Equal ([int]$stale[0].data.servicePid) 200
            Assert-Equal $stale[0].data.exitV4 "203.0.113.20"
            Assert-Equal $stale[0].data.traceIp "198.51.100.7"
            $dispatch = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "rotation.dispatch")
            Assert-Equal $dispatch[0].data.provider "arman"
            Assert-Equal $dispatch[0].data.selection "BG"
            $done = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "watch.done")
            Assert-Equal $done[0].data.handled $true
            $vpnState = Read-JsonFile (Join-Path $cfg "unlimited-vpn.json")
            Assert-Equal $vpnState.lastCode "DE"
            Assert-Equal $vpnState.lastIp "198.51.100.7"
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch -auto restores a stopped Arman proxy before rotating" {
        $tmp = New-TempDir "watch-auto-power"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{
                statusPatch = @{
                    state = @{ phase = "stopped"; message = "Proxy stopped" }
                    tun = @{ state = "off" }
                    system_proxy = ""
                }
                powerDelayMs = 60
                switchDelayMs = 60
                traceIp = "198.51.100.7"
                traceCountry = "DE"
            } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "free usage limit reached" "abc12345"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                function Restart-Service { param([int]$WaitSec = 25) return [pscustomobject]@{ PreviousPid = 100; Pid = 200; Version = "9.9.9"; Url = ""; Changed = $true } }
                $Rest = @("-All", "-Auto")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "Arman TUN is not active, bringing it back"
                Assert-Contains $out "Arman moved: BG -> DE Germany  exit 203.0.113.20"
            }
            $state = Get-MockArmanState $mock
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/power" }).Count 1
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/location" }).Count 1
            $stale = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "stale_run.set")
            Assert-Equal $stale.Count 1
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch -auto holds when Arman TUN stays down" {
        $tmp = New-TempDir "watch-auto-tundown"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{
                statusPatch = @{
                    state = @{ phase = "stopped"; message = "Proxy stopped" }
                    tun = @{ state = "off" }
                    system_proxy = ""
                }
                ignorePower = $true
            } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "free usage limit reached" "abc12345"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                function Restart-Service { param([int]$WaitSec = 25) throw "service must not be touched when TUN is down" }
                $Rest = @("-All", "-Auto")
                $out = Capture-Output { Cmd-Watch }
                Assert-NotContains $out "Arman moved"
                Assert-Contains $out "Arman TUN is still down; keeping Arman mode and waiting for the next limit line"
            }
            $state = Get-MockArmanState $mock
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/location" }).Count 0
            $hold = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "rotation.hold")
            Assert-Equal $hold.Count 1
            Assert-Equal $hold[0].data.reason "tun_down"
            Assert-Equal $hold[0].data.provider "arman"
            $done = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "watch.done")
            Assert-Equal $done[0].data.handled $false
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch -auto respects the 20-per-30-minute Arman rotation gate" {
        $tmp = New-TempDir "watch-auto-gate"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.7"; traceCountry = "DE" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "free usage limit reached" "abc12345"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                function Restart-Service { param([int]$WaitSec = 25) throw "service must not be touched when the gate is closed" }
                $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                $gateState = Get-VpnState
                $gateState.gate = @(1..20 | ForEach-Object { $now - 10 })
                Save-VpnState $gateState
                $Rest = @("-All", "-Auto")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "Arman rotation gate: 20 moves per 30 minutes, holding"
            }
            $state = Get-MockArmanState $mock
            Assert-Equal @($state.requests | Where-Object { $_.path -eq "/api/location" }).Count 0
            $hold = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "rotation.hold")
            Assert-Equal $hold.Count 1
            Assert-Equal $hold[0].data.reason "gate_20_per_30m"
            Assert-Equal $hold[0].data.run "abc12345"
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "watch -auto leaves the watcher active when rotation fails" {
        $tmp = New-TempDir "watch-auto-fail"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ refuseCodes = @("DE", "NL", "BG", "FR") } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $logFile = New-LogFile $userHome
            Add-LogLine $logFile "free usage limit reached" "abc12345"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-WatchEnv $userHome) -Body {
                function Restart-Service { param([int]$WaitSec = 25) throw "service must not be restarted on failed rotation" }
                $Rest = @("-All", "-Auto")
                $out = Capture-Output { Cmd-Watch }
                Assert-Contains $out "Arman rotation failed, the next limit line will try again"
            }
            $failed = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "vpn.rotate.failed")
            Assert-Equal $failed.Count 1
            Assert-Equal $failed[0].data.reason "no_location_accepted"
            Assert-Equal @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "stale_run.set").Count 0
            $done = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "watch.done")
            Assert-Equal $done[0].data.handled $false
            $gateState = Read-JsonFile (Join-Path $cfg "unlimited-vpn.json")
            Assert-Equal @($gateState.gate).Count 1
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Write-TestSuite "watch: live watcher process with fake opencode CLI"

    Run-Test "watch -follow -auto rotates on old run, ignores a repeated old-run line and rotates on a fresh run" {
        $tmp = New-TempDir "watch-follow"
        $proc = $null
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.60"; traceCountry = "DE" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            $userHome = Join-Path $tmp "home"
            $local = Join-Path $tmp "local"
            $appdata = Join-Path $tmp "appdata"
            $fakeState = Join-Path $tmp "fake-opencode"
            New-Item -ItemType Directory -Path $cfg, $data, $userHome, $local, $appdata, $fakeState -Force | Out-Null
            Write-JsonFile (Join-Path $fakeState "pid.txt") 1000
            $logFile = New-LogFile $userHome
            $timeline = Join-Path $cfg "unlimited-timeline.jsonl"

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "powershell.exe"
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $script:MainScript + '" watch -follow -auto'
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $psi.WorkingDirectory = $tmp
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_CONFIG_DIR"] = $cfg
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_DATA_DIR"] = $data
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_ARMAN_API"] = $mock.Url
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_ARMAN_DIR"] = $tokenDir
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_TRACE_URL"] = ($mock.Url + "/trace")
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_OPENCODE"] = $fakeOpenCode
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_FAKE_STATE"] = $fakeState
            $psi.EnvironmentVariables["OPENCODE_UNLIMITED_TIMELINE"] = "1"
            $psi.EnvironmentVariables["HOME"] = $userHome
            $psi.EnvironmentVariables["USERPROFILE"] = $userHome
            $psi.EnvironmentVariables["LOCALAPPDATA"] = $local
            $psi.EnvironmentVariables["APPDATA"] = $appdata
            $psi.EnvironmentVariables["OPENCODE_DATA_HOME"] = $data
            $proc = [System.Diagnostics.Process]::Start($psi)

            $started = Wait-Until { @(Find-TimelineEvents $timeline "watch.start").Count -ge 1 } 25 200
            if (-not $started) {
                $errText = ""
                try { $errText = $proc.StandardError.ReadToEnd() } catch { }
                throw ("watcher did not start; stderr: " + $errText)
            }

            Add-LogLine $logFile "free usage limit reached" "aaaa1111"
            $rotated1 = Wait-Until { @(Find-TimelineEvents $timeline "stale_run.set").Count -ge 1 } 25 200
            Assert-True $rotated1 "first rotation did not complete"
            $stale1 = @(Find-TimelineEvents $timeline "stale_run.set")[0]
            Assert-Equal $stale1.data.oldRun "aaaa1111"
            Assert-Equal ([int]$stale1.data.previousServicePid) 1000
            Assert-Equal ([int]$stale1.data.servicePid) 1001
            Assert-Equal ([string](Get-MockArmanState $mock).status.selection) "DE"
            $calls1 = [System.IO.File]::ReadAllText((Join-Path $fakeState "calls.log"))
            Assert-Contains $calls1 "restart 1001"

            Add-LogLine $logFile "free usage limit reached" "aaaa1111"
            $ignored = Wait-Until { @(Find-TimelineEvents $timeline "limit.ignored").Count -ge 1 } 20 200
            Assert-True $ignored "old-run line was not ignored"
            $ign = @(Find-TimelineEvents $timeline "limit.ignored")[0]
            Assert-Equal $ign.data.run "aaaa1111"
            Assert-Equal $ign.data.reason "old_server_run"
            Assert-Equal @(Find-TimelineEvents $timeline "vpn.rotate.ok").Count 1
            Assert-Equal ([string](Get-MockArmanState $mock).status.selection) "DE"

            Add-LogLine $logFile "free usage limit reached" "bbbb2222"
            $rotated2 = Wait-Until { @(Find-TimelineEvents $timeline "vpn.rotate.ok").Count -ge 2 } 25 200
            Assert-True $rotated2 "fresh-run rotation did not complete"
            $staleAll = @(Find-TimelineEvents $timeline "stale_run.set")
            Assert-Equal $staleAll.Count 2
            Assert-Equal $staleAll[1].data.oldRun "bbbb2222"
            Assert-Equal ([int]$staleAll[1].data.previousServicePid) 1001
            Assert-Equal ([int]$staleAll[1].data.servicePid) 1002
            $rotations = @(Find-TimelineEvents $timeline "vpn.rotate.ok" | ForEach-Object { [string]$_.data.code })
            Assert-ArrayEqual $rotations @("DE", "NL")
            Assert-Equal ([string](Get-MockArmanState $mock).status.selection) "NL"
            $calls2 = [System.IO.File]::ReadAllText((Join-Path $fakeState "calls.log"))
            Assert-Contains $calls2 "restart 1002"
            $restartEvents = @(Find-TimelineEvents $timeline "service.restart.ok")
            Assert-Equal $restartEvents.Count 2
            Assert-Equal ([int]$restartEvents[0].data.previousPid) 1000
            Assert-Equal ([int]$restartEvents[0].data.pid) 1001
            Assert-Equal ([int]$restartEvents[1].data.previousPid) 1001
            Assert-Equal ([int]$restartEvents[1].data.pid) 1002
            $detected = @(Find-TimelineEvents $timeline "limit.detected" | ForEach-Object { [string]$_.data.run })
            Assert-ArrayEqual $detected @("aaaa1111", "aaaa1111", "bbbb2222")
        } finally {
            if ($proc) {
                try {
                    if (-not $proc.HasExited) {
                        & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null
                        [void]$proc.WaitForExit(5000)
                    }
                } catch { }
            }
            Remove-TempDirSafe $tmp
        }
    }
} finally {
    Stop-MockArman $mock
    Remove-TempDirSafe $tokenDir
}

Complete-TestRun

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MockArman.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

$mock = Start-MockArman -Token "test-token"
$tokenDir = New-MockTokenDir "test-token"

function New-ArmanEnv([string]$TokenPath = $tokenDir, [string]$Api = $mock.Url) {
    return @{
        OPENCODE_UNLIMITED_ARMAN_API = $Api
        OPENCODE_UNLIMITED_ARMAN_DIR = $TokenPath
        OPENCODE_UNLIMITED_TRACE_URL = ($Api + "/trace")
        OPENCODE_UNLIMITED_ARMAN_EXE = "C:\nonexistent\arman-vpn.exe"
        OPENCODE_UNLIMITED_OPENCODE = "C:\nonexistent\opencode.cmd"
    }
}

function Count-ApiRequests($MockState, [string]$Path, [string]$Method = "") {
    return @($MockState.requests | Where-Object {
        [string]$_.path -eq $Path -and (-not $Method -or [string]$_.method -eq $Method)
    }).Count
}

try {
    Write-TestSuite "arman: token, API client, status, locations, ranking, gates"

    Run-Test "Get-ArmanToken reads local-api.token and tolerates a missing dir" {
        $tmp = New-TempDir "arman-token"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                Assert-Equal (Get-ArmanDataDir) $tokenDir
                Assert-Equal (Get-ArmanToken) "test-token"
            }
            $emptyDir = Join-Path $tmp "empty"
            New-Item -ItemType Directory -Path $emptyDir -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $emptyDir "local-api.token"), "   `n", (New-Object System.Text.UTF8Encoding($false)))
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -TokenPath $emptyDir) -Body {
                Assert-Equal (Get-ArmanToken) ""
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-ArmanRequest handles success, unauthorized and unreachable API" {
        $tmp = New-TempDir "arman-req"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $ok = Invoke-ArmanRequest "GET" "/api/status" $null 5
                Assert-True $ok.Ok
                Assert-Equal $ok.Status 200
                Assert-Equal $ok.Error ""
                Assert-Equal ([string]$ok.Data.state.phase) "running"
                $state = Get-MockArmanState $mock
                $req = @($state.requests | Where-Object { $_.path -eq "/api/status" })[-1]
                Assert-True $req.authorized
            }
            $badDir = New-MockTokenDir "wrong-token"
            try {
                Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -TokenPath $badDir) -Body {
                    $bad = Invoke-ArmanRequest "GET" "/api/status" $null 5
                    Assert-False $bad.Ok
                    Assert-Equal $bad.Status 401
                    Assert-Match $bad.Error '(?i)unauthorized'
                }
            } finally {
                Remove-TempDirSafe $badDir
            }
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -Api "http://127.0.0.1:1") -Body {
                $down = Invoke-ArmanRequest "GET" "/api/status" $null 2
                Assert-False $down.Ok
                Assert-Equal $down.Status 0
                Assert-True ($down.Error.Length -gt 0)
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Get-ArmanStatus returns status and null on errors" {
        $tmp = New-TempDir "arman-status"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $status = Get-ArmanStatus
                Assert-NotNull $status
                Assert-Equal ([string]$status.selection) "BG"
                Assert-Equal ([string]$status.exit.ipv4) "203.0.113.10"
            }
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -Api "http://127.0.0.1:1") -Body {
                Assert-Null (Get-ArmanStatus)
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Test-ArmanTunActive covers tun on, system proxy, stopped, off and unreachable" {
        $tmp = New-TempDir "arman-tun"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Reset-MockArman $mock
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                Assert-NotNull (Test-ArmanTunActive)
            }

            Reset-MockArman $mock
            Set-MockArman $mock @{ statusPatch = @{ tun = @{ state = "off" }; system_proxy = "tun" } } | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                Assert-NotNull (Test-ArmanTunActive)
            }

            Reset-MockArman $mock
            Set-MockArman $mock @{ statusPatch = @{ tun = @{ state = "off" }; system_proxy = "none" } } | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                Assert-Null (Test-ArmanTunActive)
            }

            Reset-MockArman $mock
            Set-MockArman $mock @{ statusPatch = @{ state = @{ phase = "stopped"; message = "Proxy stopped" }; tun = @{ state = "on" } } } | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                Assert-Null (Test-ArmanTunActive)
            }

            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -Api "http://127.0.0.1:1") -Body {
                Assert-Null (Test-ArmanTunActive)
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Enable-ArmanTun is a no-op when TUN is already active" {
        $tmp = New-TempDir "arman-enable-on"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $status = Enable-ArmanTun -StartWaitSec 2 -PowerWaitSec 2
                Assert-NotNull $status
                Assert-Equal ([string]$status.selection) "BG"
            }
            $state = Get-MockArmanState $mock
            Assert-Equal (Count-ApiRequests $state "/api/power" "POST") 0
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Enable-ArmanTun powers on a stopped proxy and waits for TUN" {
        $tmp = New-TempDir "arman-enable-off"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{
                statusPatch = @{
                    state = @{ phase = "stopped"; message = "Proxy stopped" }
                    tun = @{ state = "off" }
                    system_proxy = ""
                }
                powerDelayMs = 80
            } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $status = Enable-ArmanTun -StartWaitSec 2 -PowerWaitSec 6
                Assert-NotNull $status
                Assert-Equal ([string]$status.state.phase) "running"
                Assert-Equal ([string]$status.tun.state) "on"
            }
            $state = Get-MockArmanState $mock
            Assert-Equal (Count-ApiRequests $state "/api/power" "POST") 1
            $power = @($state.requests | Where-Object { $_.path -eq "/api/power" })[-1]
            Assert-Equal ([bool]$power.body.on) $true
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Enable-ArmanTun returns null when power on is ignored and when the API is unreachable" {
        $tmp = New-TempDir "arman-enable-fail"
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
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $status = Enable-ArmanTun -StartWaitSec 1 -PowerWaitSec 1
                Assert-Null $status
            }
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -Api "http://127.0.0.1:1") -Body {
                function Start-ArmanClient { param([int]$WaitSeconds = 30) return $null }
                $status = Enable-ArmanTun -StartWaitSec 1 -PowerWaitSec 1
                Assert-Null $status
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Get-ArmanLocations returns null when the API rejects the token" {
        $tmp = New-TempDir "arman-loc-denied"
        try {
            Reset-MockArman $mock
            $badDir = New-MockTokenDir "nope"
            try {
                $cfg = Join-Path $tmp "config"
                $data = Join-Path $tmp "data"
                Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv -TokenPath $badDir) -Body {
                    Assert-Null (Get-ArmanLocations)
                }
            } finally {
                Remove-TempDirSafe $badDir
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Update-ArmanLocations skips ping when fresh and complete" {
        $tmp = New-TempDir "arman-ping-fresh"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $loc = Update-ArmanLocations
                Assert-NotNull $loc
                Assert-Equal @($loc.locations).Count 5
            }
            $state = Get-MockArmanState $mock
            Assert-Equal ([int]$state.pingCalls) 0
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Update-ArmanLocations pings when pinged_at is stale, a ping is missing, or refresh is forced" {
        $tmp = New-TempDir "arman-ping-stale"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"

            Set-MockArman $mock @{ pinged_at = (Get-Date).ToUniversalTime().AddHours(-2).ToString("o") } | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $loc = Update-ArmanLocations -MaxAgeSeconds 300
                Assert-NotNull $loc
            }
            $state = Get-MockArmanState $mock
            Assert-Equal ([int]$state.pingCalls) 1
            $ping = @($state.requests | Where-Object { $_.path -eq "/api/locations/ping" })[-1]
            Assert-Equal @($ping.body.codes).Count 5

            Reset-MockArman $mock
            Set-MockArman $mock @{ locations = @(
                @{ code = "BG"; name = "Bulgaria"; ping_ms = 0 },
                @{ code = "DE"; name = "Germany"; ping_ms = 20 }
            ) } | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $loc = Update-ArmanLocations -MaxAgeSeconds 300
                Assert-NotNull $loc
            }
            $state = Get-MockArmanState $mock
            Assert-Equal ([int]$state.pingCalls) 1

            Reset-MockArman $mock
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $loc = Update-ArmanLocations -RefreshPing
                Assert-NotNull $loc
            }
            $state = Get-MockArmanState $mock
            Assert-Equal ([int]$state.pingCalls) 1
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Update-ArmanLocations keeps locations when the ping endpoint fails" {
        $tmp = New-TempDir "arman-ping-fail"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ pinged_at = "2000-01-01T00:00:00Z"; pingFail = $true } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $loc = Update-ArmanLocations
                Assert-NotNull $loc
                Assert-Equal @($loc.locations).Count 5
            }
            $state = Get-MockArmanState $mock
            Assert-Equal ([int]$state.pingCalls) 1
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Get-ArmanRankedLocations sorts by ping, drops invalid codes and puts missing pings last" {
        $tmp = New-TempDir "arman-rank"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
                $ranked = @(Get-ArmanRankedLocations ([pscustomobject]@{
                    locations = @(
                        [pscustomobject]@{ code = "FR"; name = "France"; ping_ms = 40 },
                        [pscustomobject]@{ code = "DE"; name = "Germany"; ping_ms = 20 },
                        [pscustomobject]@{ code = "NL"; name = "Netherlands"; ping_ms = $null },
                        [pscustomobject]@{ code = "BG"; name = "Bulgaria"; ping_ms = 20 },
                        [pscustomobject]@{ code = "bad"; name = "Invalid"; ping_ms = 1 },
                        [pscustomobject]@{ code = "US"; name = "United States"; ping_ms = 0 },
                        [pscustomobject]@{ code = "AT"; name = "Austria"; ping_ms = 50 }
                    )
                }))
                Assert-ArrayEqual @($ranked | ForEach-Object { $_.code }) @("BG", "DE", "FR", "AT", "NL", "US")
                Assert-Equal @(Get-ArmanRankedLocations $null).Count 0
                Assert-Equal @(Get-ArmanRankedLocations ([pscustomobject]@{ locations = @() })).Count 0
                Assert-Equal @(Get-ArmanRankedLocations ([pscustomobject]@{ locations = @([pscustomobject]@{ code = "x" }) })).Count 0
                Assert-Equal (Get-ArmanPingValue ([pscustomobject]@{ ping_ms = 17 })) 17
                Assert-Equal (Get-ArmanPingValue ([pscustomobject]@{ ping_ms = $null })) 0
                Assert-Equal (Get-ArmanPingValue $null) 0
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Select-NextArmanLocation follows ping order, skips current, excludes tries and advances past lastCode" {
        $tmp = New-TempDir "arman-select"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
                $ranked = @(
                    [pscustomobject]@{ code = "DE"; name = "Germany"; ping_ms = 20 },
                    [pscustomobject]@{ code = "NL"; name = "Netherlands"; ping_ms = 25 },
                    [pscustomobject]@{ code = "BG"; name = "Bulgaria"; ping_ms = 30 },
                    [pscustomobject]@{ code = "FR"; name = "France"; ping_ms = 40 }
                )
                $empty = [pscustomobject]@{ lastCode = "" }
                Assert-Equal (Select-NextArmanLocation $ranked "BG" $empty @()).code "DE"
                Assert-Equal (Select-NextArmanLocation $ranked "DE" $empty @()).code "NL"
                Assert-Equal (Select-NextArmanLocation $ranked "DE" ([pscustomobject]@{ lastCode = "DE" }) @()).code "NL"
                Assert-Equal (Select-NextArmanLocation $ranked "BG" ([pscustomobject]@{ lastCode = "BG" }) @()).code "FR"
                Assert-Equal (Select-NextArmanLocation $ranked "FR" ([pscustomobject]@{ lastCode = "DE" }) @()).code "DE"
                Assert-Equal (Select-NextArmanLocation $ranked "DE" $empty @("NL")).code "BG"
                Assert-Equal (Select-NextArmanLocation $ranked "DE" $empty @("DE", "NL", "BG")).code "FR"
                Assert-Null (Select-NextArmanLocation $ranked "DE" $empty @("DE", "NL", "BG", "FR"))
                Assert-Null (Select-NextArmanLocation @() "DE" $empty @())
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "vpn state round-trips and tolerates malformed json" {
        $tmp = New-TempDir "arman-state"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
                $state = Get-VpnState
                Assert-Equal $state.lastCode ""
                Assert-Equal @($state.gate).Count 0
                $state.lastCode = "DE"
                $state.lastName = "Germany"
                $state.lastIp = "203.0.113.20"
                $state.lastExitV4 = "203.0.113.20"
                $state.lastExitV6 = ""
                $state.lastAt = "2026-12-25T10:00:00Z"
                $state.gate = @(3, 1, 2)
                Save-VpnState $state
                $raw = Read-JsonFile $script:VpnStateFile
                Assert-ArrayEqual @($raw.gate) @("1", "2", "3")
                $loaded = Get-VpnState
                Assert-Equal $loaded.lastCode "DE"
                Assert-Equal $loaded.lastName "Germany"
                Assert-Equal $loaded.lastIp "203.0.113.20"
                Assert-Equal $loaded.lastAt "2026-12-25T10:00:00Z"
                Assert-ArrayEqual @($loaded.gate) @("1", "2", "3")

                [System.IO.File]::WriteAllText($script:VpnStateFile, "{not json", (New-Object System.Text.UTF8Encoding($false)))
                $reset = Get-VpnState
                Assert-Equal $reset.lastCode ""
                Assert-Equal @($reset.gate).Count 0
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Test-VpnRotateGate enforces max per window and prunes old stamps" {
        $tmp = New-TempDir "arman-gate"
        try {
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
                $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                $seed = Get-VpnState
                $seed.gate = @(($now - 4000), ($now - 100))
                Save-VpnState $seed
                Assert-True (Test-VpnRotateGate -Max 2 -WindowSeconds 1800)
                Assert-False (Test-VpnRotateGate -Max 2 -WindowSeconds 1800)
                $state = Get-VpnState
                Assert-Equal @($state.gate).Count 2
                Assert-True ([long]$state.gate[0] -ge ($now - 100))
                Assert-True ([long]$state.gate[1] -ge $now)
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Show-ArmanLocations prints ranked locations and the current selection" {
        $tmp = New-TempDir "arman-show-loc"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $out = Capture-Output { Show-ArmanLocations }
                Assert-Contains $out "Arman VPN locations"
                Assert-Contains $out "DE"
                Assert-Contains $out "Germany"
                Assert-Contains $out "20 ms"
                Assert-Contains $out "current"
                Assert-Contains $out "BG"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Show-VpnStatus reports state, exit, ping order, next pick, last move and plugin" {
        $tmp = New-TempDir "arman-show-status"
        try {
            Reset-MockArman $mock
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                function Get-WatcherPid { return 0 }
                function Get-AutoStartState { return "absent" }
                Assert-True (Install-Plugin)
                Write-JsonFile $script:PluginMarker ([ordered]@{ plugin = "unlimited-shield"; loaded = $true; version = "2.0.2"; appVersion = "9.9.9" })
                $seed = Get-VpnState
                $seed.lastCode = "NL"
                $seed.lastName = "Netherlands"
                $seed.lastExitV4 = "203.0.113.40"
                $seed.lastAt = "2026-12-25T09:00:00Z"
                Save-VpnState $seed
                $out = Capture-Output { Show-VpnStatus }
                Assert-Contains $out "state    : running, tun on, system tun"
                Assert-Contains $out "location : BG Bulgaria"
                Assert-Contains $out "exit v4  : 203.0.113.10"
                Assert-Contains $out "ping top : DE 20ms  NL 25ms  BG 30ms  FR 40ms"
                Assert-Contains $out "next     : DE Germany  [20 ms]"
                Assert-Contains $out "last move: NL Netherlands at 2026-12-25T09:00:00Z, exit 203.0.113.40"
                Assert-Contains $out "watcher  : stopped"
                Assert-Contains $out "autostart: absent"
                Assert-Contains $out "plugin   : loaded 2.0.2 in opencode 9.9.9"
                Assert-Contains $out "start auto: opencode-unlimited vpn on"

                Remove-Item $script:PluginMarker -Force
                $out2 = Capture-Output { Show-VpnStatus }
                Assert-Contains $out2 "plugin   : enabled (waiting for a server load)"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Write-TestSuite "arman: Invoke-VpnRotate with mock API and stubbed service"

    Run-Test "Invoke-VpnRotate switches exit, probes trace, refreshes service and records timeline" {
        $tmp = New-TempDir "arman-rotate-ok"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.7"; traceCountry = "DE" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $calls = New-Object System.Collections.ArrayList
                function Remove-StuckErrors { param([string]$Directory) [void]$calls.Add("clear"); return "cleared 2" }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return [pscustomobject]@{ PreviousPid = 100; Pid = 200; Version = "9.9.9"; Url = "http://127.0.0.1:4096"; Changed = $true } }
                Write-Timeline "vpn.rotate.ok" ([ordered]@{ sentinel = "previous" })
                $result = Invoke-VpnRotate -MaxTries 3 -TimeoutSec 8
                Assert-NotNull $result
                Assert-Equal $result.Code "DE"
                Assert-Equal $result.Name "Germany"
                Assert-Equal ([int]$result.PingMs) 20
                Assert-Equal $result.PreviousCode "BG"
                Assert-Equal $result.BeforeV4 "203.0.113.10"
                Assert-Equal $result.ExitV4 "203.0.113.20"
                Assert-Equal $result.TraceIp "198.51.100.7"
                Assert-Equal $result.TraceCountry "DE"
                Assert-Equal $result.PostRefreshIp "198.51.100.7"
                Assert-Equal $result.DbClear "cleared 2"
                Assert-True $result.ServiceRefreshed
                Assert-Equal $result.ServiceBeforePid 100
                Assert-Equal $result.ServicePid 200
                Assert-Equal $result.Attempts 1
                Assert-ArrayEqual @($calls) @("clear", "restart")

                $state = Get-VpnState
                Assert-Equal $state.lastCode "DE"
                Assert-Equal $state.lastName "Germany"
                Assert-Equal $state.lastIp "198.51.100.7"
                Assert-Equal $state.lastExitV4 "203.0.113.20"

                $mockState = Get-MockArmanState $mock
                Assert-Equal ([string]$mockState.status.selection) "DE"
                $switch = @($mockState.requests | Where-Object { $_.path -eq "/api/location" })[-1]
                Assert-Equal ([string]$switch.body.country) "DE"
                Assert-True ([int]$mockState.traceCalls -ge 2)

                $kinds = Get-TimelineKinds $script:TimelineFile
                foreach ($kind in @("vpn.rotate.begin", "vpn.switch.request", "vpn.rotate.ok")) {
                    Assert-True ($kinds -contains $kind) ("missing timeline kind " + $kind)
                }
                $okEvents = @(Find-TimelineEvents $script:TimelineFile "vpn.rotate.ok")
                Assert-Equal @($okEvents).Count 2
                $last = $okEvents[-1]
                Assert-Equal $last.data.code "DE"
                Assert-Equal $last.data.traceIp "198.51.100.7"
                Assert-Equal $last.data.serviceRefreshed $true
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate skips DB clear and service refresh with -NoClear -NoRefresh" {
        $tmp = New-TempDir "arman-rotate-norefresh"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.9"; traceCountry = "NL" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $calls = New-Object System.Collections.ArrayList
                function Remove-StuckErrors { param([string]$Directory) [void]$calls.Add("clear"); return "cleared" }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return $null }
                $result = Invoke-VpnRotate -NoClear -NoRefresh -MaxTries 1 -TimeoutSec 8
                Assert-NotNull $result
                Assert-Equal $result.Code "DE"
                Assert-Equal $result.DbClear ""
                Assert-False $result.ServiceRefreshed
                Assert-Equal $result.ServicePid 0
                Assert-Equal $result.PostRefreshIp ""
                Assert-Equal @($calls).Count 0
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate skips clear but refreshes service" {
        $tmp = New-TempDir "arman-rotate-noclear"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.9"; traceCountry = "DE" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $calls = New-Object System.Collections.ArrayList
                function Remove-StuckErrors { param([string]$Directory) [void]$calls.Add("clear"); return "cleared" }
                function Restart-Service { param([int]$WaitSec = 25) [void]$calls.Add("restart"); return [pscustomobject]@{ PreviousPid = 10; Pid = 11; Version = "9.9.9"; Url = ""; Changed = $true } }
                $result = Invoke-VpnRotate -NoClear -MaxTries 1 -TimeoutSec 8
                Assert-NotNull $result
                Assert-Equal $result.DbClear ""
                Assert-True $result.ServiceRefreshed
                Assert-ArrayEqual @($calls) @("restart")
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate retries a refused location and succeeds on the next pick" {
        $tmp = New-TempDir "arman-rotate-refused"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ refuseCodes = @("DE"); switchDelayMs = 60; traceIp = "198.51.100.25"; traceCountry = "NL" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                function Remove-StuckErrors { param([string]$Directory) return "" }
                function Restart-Service { param([int]$WaitSec = 25) return $null }
                $result = Invoke-VpnRotate -NoClear -NoRefresh -MaxTries 3 -TimeoutSec 8
                Assert-NotNull $result
                Assert-Equal $result.Code "NL"
                Assert-Equal $result.Attempts 2
                Assert-Equal $result.ExitV4 "203.0.113.40"
                $events = @(Find-TimelineEvents $script:TimelineFile "vpn.switch.refused")
                Assert-Equal $events.Count 1
                Assert-Equal $events[0].data.code "DE"
                Assert-True (([string]$events[0].data.error).Length -gt 0) "refused event should record the error"
                Assert-Match ([string]$events[0].data.error) '400|Bad Request'
            }
            $state = Get-MockArmanState $mock
            $posts = @($state.requests | Where-Object { $_.path -eq "/api/location" } | ForEach-Object { [string]$_.body.country })
            Assert-ArrayEqual $posts @("DE", "NL")
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate reports failure when every location is refused or TUN is inactive" {
        $tmp = New-TempDir "arman-rotate-fail"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ refuseCodes = @("DE", "NL", "BG", "FR") } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $result = Invoke-VpnRotate -NoClear -NoRefresh -MaxTries 2 -TimeoutSec 4
                Assert-Null $result
                $events = @(Find-TimelineEvents $script:TimelineFile "vpn.rotate.failed")
                Assert-Equal $events.Count 1
                Assert-Equal $events[0].data.reason "no_location_accepted"
            }

            Reset-MockArman $mock
            Set-MockArman $mock @{ statusPatch = @{ tun = @{ state = "off" }; system_proxy = "" } } | Out-Null
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $result = Invoke-VpnRotate -NoClear -NoRefresh -MaxTries 2 -TimeoutSec 4
                Assert-Null $result
                $events = @(Find-TimelineEvents $script:TimelineFile "vpn.rotate.failed")
                Assert-Equal $events[-1].data.reason "tun_not_active"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate fails cleanly when there are fewer than two valid locations" {
        $tmp = New-TempDir "arman-rotate-few"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ locations = @(
                @{ code = "BG"; name = "Bulgaria"; ping_ms = 30 },
                @{ code = "bad"; name = "Invalid"; ping_ms = 1 }
            ); pinged_at = (Get-Date).ToUniversalTime().ToString("o") } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                $result = Invoke-VpnRotate -NoClear -NoRefresh -MaxTries 2 -TimeoutSec 4
                Assert-Null $result
                $events = @(Find-TimelineEvents $script:TimelineFile "vpn.rotate.failed")
                Assert-Equal $events.Count 1
                Assert-Equal $events[0].data.reason "not_enough_locations"
                Assert-Equal ([int]$events[0].data.count) 1
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate handles trace missing and a TUN drop after service restart" {
        $tmp = New-TempDir "arman-rotate-trace"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceFail = $true } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                function Remove-StuckErrors { param([string]$Directory) return "" }
                function Restart-Service {
                    param([int]$WaitSec = 25)
                    Set-MockArman $mock @{ statusPatch = @{ tun = @{ state = "off" }; system_proxy = "" } } | Out-Null
                    return [pscustomobject]@{ PreviousPid = 10; Pid = 11; Version = "9.9.9"; Url = ""; Changed = $true }
                }
                $result = Invoke-VpnRotate -NoClear -MaxTries 1 -TimeoutSec 8
                Assert-NotNull $result
                Assert-Equal $result.Code "DE"
                Assert-Equal $result.TraceIp ""
                Assert-Equal $result.PostRefreshIp ""
                Assert-Equal $result.ExitV4 "203.0.113.20"
                Assert-False $result.ServiceRefreshed
                $state = Get-VpnState
                Assert-Equal $state.lastIp "203.0.113.20"
                $types = @(Get-TimelineEvents $script:TimelineFile)
                $missing = @($types | Where-Object { $_.kind -eq "vpn.trace_missing" })
                $postFail = @($types | Where-Object { $_.kind -eq "vpn.post_restart_failed" })
                Assert-Equal $missing.Count 1
                Assert-Equal $missing[0].data.stage "after_switch"
                Assert-Equal $postFail.Count 1
                Assert-Equal $postFail[0].data.reason "tun_not_active"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate records a route change after service restart" {
        $tmp = New-TempDir "arman-rotate-route"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ switchDelayMs = 60; traceIp = "198.51.100.40"; traceCountry = "DE" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                function Remove-StuckErrors { param([string]$Directory) return "" }
                function Restart-Service {
                    param([int]$WaitSec = 25)
                    Set-MockArman $mock @{ traceIp = "198.51.100.99"; traceCountry = "DE" } | Out-Null
                    return [pscustomobject]@{ PreviousPid = 10; Pid = 11; Version = "9.9.9"; Url = ""; Changed = $true }
                }
                $result = Invoke-VpnRotate -NoClear -MaxTries 1 -TimeoutSec 8
                Assert-NotNull $result
                Assert-Equal $result.TraceIp "198.51.100.40"
                Assert-Equal $result.PostRefreshIp "198.51.100.99"
                Assert-True $result.ServiceRefreshed
                $state = Get-VpnState
                Assert-Equal $state.lastIp "198.51.100.99"
                $changed = @(Find-TimelineEvents $script:TimelineFile "vpn.route_changed")
                Assert-Equal $changed.Count 1
                Assert-Equal $changed[0].data.before "198.51.100.40"
                Assert-Equal $changed[0].data.after "198.51.100.99"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-VpnRotate waits for a switch timeout and retries the next location" {
        $tmp = New-TempDir "arman-rotate-timeout"
        try {
            Reset-MockArman $mock
            Set-MockArman $mock @{ freezeCodes = @("DE"); switchDelayMs = 60; traceIp = "198.51.100.25"; traceCountry = "NL" } | Out-Null
            $cfg = Join-Path $tmp "config"
            $data = Join-Path $tmp "data"
            Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env (New-ArmanEnv) -Body {
                function Remove-StuckErrors { param([string]$Directory) return "" }
                function Restart-Service { param([int]$WaitSec = 25) return $null }
                $result = Invoke-VpnRotate -NoClear -NoRefresh -MaxTries 2 -TimeoutSec 1
                Assert-NotNull $result
                Assert-Equal $result.Code "NL"
                $timeouts = @(Find-TimelineEvents $script:TimelineFile "vpn.switch.timeout")
                Assert-Equal $timeouts.Count 1
                Assert-Equal $timeouts[0].data.code "DE"
                Assert-Equal ([int]$timeouts[0].data.timeoutSec) 1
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

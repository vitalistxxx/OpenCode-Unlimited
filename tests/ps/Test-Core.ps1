$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

Write-TestSuite "core: timeline, opencode resolver, uninstall cleanup"

Run-Test "timeline writes jsonl events and rotates at the size limit" {
    $tmp = New-TempDir "core-timeline"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Write-Timeline "unit.first" ([ordered]@{ run = "abc"; count = 2 })
            Write-Timeline "unit.second"
            $events = @(Get-TimelineEvents $script:TimelineFile)
            Assert-Equal $events.Count 2
            Assert-Equal $events[0].kind "unit.first"
            Assert-Equal $events[0].data.run "abc"
            Assert-Equal ([int]$events[0].data.count) 2
            Assert-Equal ([int]$events[0].pid) $PID
            Assert-True ($events[0].at -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$')
            Assert-Equal $events[1].kind "unit.second"
            Assert-Null $events[1].data
            $raw = [System.IO.File]::ReadAllText($script:TimelineFile)
            Assert-Equal ([System.IO.File]::ReadAllLines($script:TimelineFile).Count) 2
            Assert-True ($raw.EndsWith("`n"))
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "timeline rotates to .prev at the size limit and keeps both files readable" {
    $tmp = New-TempDir "core-timeline-rot"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $script:TimelineMaxBytes = 120
            Write-Timeline "unit.before" ([ordered]@{ text = ("x" * 150) })
            Assert-FileExists $script:TimelineFile
            Assert-PathMissing $script:TimelinePrevFile
            Write-Timeline "unit.after" ([ordered]@{ text = "small" })
            Assert-FileExists $script:TimelinePrevFile
            $prev = @(Get-TimelineEvents $script:TimelinePrevFile)
            Assert-Equal $prev.Count 1
            Assert-Equal $prev[0].kind "unit.before"
            $current = @(Get-TimelineEvents $script:TimelineFile)
            Assert-Equal $current.Count 1
            Assert-Equal $current[0].kind "unit.after"
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "timeline can be disabled with the environment flag" {
    $tmp = New-TempDir "core-timeline-off"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $env:OPENCODE_UNLIMITED_TIMELINE = "0"
            Write-Timeline "unit.hidden" ([ordered]@{ a = 1 })
            Assert-PathMissing $script:TimelineFile
            $env:OPENCODE_UNLIMITED_TIMELINE = "1"
            Write-Timeline "unit.shown"
            Assert-FileExists $script:TimelineFile
            Assert-Equal @(Get-TimelineEvents $script:TimelineFile).Count 1
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "Resolve-OpenCode honors the override when set" {
    $tmp = New-TempDir "core-oc"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Env @{ OPENCODE_UNLIMITED_OPENCODE = "C:\fake\opencode.exe" } -Body {
            Assert-Equal (Resolve-OpenCode) "C:\fake\opencode.exe"
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "uninstall removes legacy plugin files, state and config entries without touching other keys" {
    $tmp = New-TempDir "core-uninstall"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        $pluginDir = Join-Path $cfg "plugins\unlimited-shield"
        New-Item -ItemType Directory -Path $pluginDir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $pluginDir "index.js"), "// legacy", (New-Object System.Text.UTF8Encoding($false)))
        Write-JsonFile (Join-Path $cfg "unlimited.json") ([ordered]@{ proxy = "http://127.0.0.1:9" })
        Write-JsonFile (Join-Path $cfg "unlimited-shield.state.json") ([ordered]@{ loaded = $true })
        Write-JsonFile (Join-Path $cfg "unlimited-identity.json") ([ordered]@{ generation = 3 })
        Write-JsonFile (Join-Path $cfg "unlimited-watch.json") ([ordered]@{ file = "x"; offset = 5 })
        Write-JsonFile (Join-Path $cfg "unlimited-vpn.json") ([ordered]@{ lastCode = "DE"; gate = @(1) })
        [System.IO.File]::WriteAllText((Join-Path $cfg "unlimited-watch.pid"), "1234", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $cfg "unlimited-watch.log"), "log", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $cfg "unlimited-watch.log.prev"), "prev", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $cfg "unlimited-watch.log.err"), "err", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $cfg "unlimited-timeline.jsonl"), "{`"kind`":`"x`"}`n", (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $cfg "unlimited-timeline.jsonl.prev"), "{`"kind`":`"y`"}`n", (New-Object System.Text.UTF8Encoding($false)))
        Write-JsonFile (Join-Path $cfg "opencode.json") ([ordered]@{
            theme = "dark"
            plugins = @("other-plugin", "./plugins/unlimited-shield")
            commands = [ordered]@{
                "opencode-unlimited" = @{ template = "x" }
                "opencode-unlimited:reset" = @{ template = "y" }
                keep = @{ template = "z" }
            }
            mcp = @{ servers = @{ demo = @{ enabled = $true } } }
        })
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            function Stop-WatcherDaemon { }
            function Remove-AutoStart { }
            function Test-ServiceProxyEnv { return $false }
            $out = Capture-Output { Cmd-Uninstall }
            Assert-Contains $out "legacy plugin and state files removed"
            Assert-Contains $out "legacy plugin and slash commands removed from config"
        }
        $saved = Read-JsonFile (Join-Path $cfg "opencode.json")
        Assert-Equal $saved.theme "dark"
        Assert-ArrayEqual @($saved.plugins) @("other-plugin")
        Assert-Null $saved.commands.PSObject.Properties["opencode-unlimited"]
        Assert-Null $saved.commands.PSObject.Properties["opencode-unlimited:reset"]
        Assert-NotNull $saved.commands.PSObject.Properties["keep"]
        Assert-True $saved.mcp.servers.demo.enabled
        Assert-PathMissing $pluginDir
        Assert-PathMissing (Join-Path $cfg "unlimited.json")
        Assert-PathMissing (Join-Path $cfg "unlimited-shield.state.json")
        Assert-PathMissing (Join-Path $cfg "unlimited-identity.json")
        Assert-PathMissing (Join-Path $cfg "unlimited-watch.json")
        Assert-PathMissing (Join-Path $cfg "unlimited-vpn.json")
        Assert-PathMissing (Join-Path $cfg "unlimited-watch.pid")
        Assert-PathMissing (Join-Path $cfg "unlimited-watch.log")
        Assert-PathMissing (Join-Path $cfg "unlimited-watch.log.prev")
        Assert-PathMissing (Join-Path $cfg "unlimited-watch.log.err")
        Assert-PathMissing (Join-Path $cfg "unlimited-timeline.jsonl")
        Assert-PathMissing (Join-Path $cfg "unlimited-timeline.jsonl.prev")
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "uninstall drops the plugins key when the legacy shield was its only entry" {
    $tmp = New-TempDir "core-uninstall-plugins"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Write-JsonFile (Join-Path $cfg "opencode.json") ([ordered]@{
            plugins = @("./plugins/unlimited-shield")
            skills = @("keep-me")
        })
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            function Stop-WatcherDaemon { }
            function Remove-AutoStart { }
            function Test-ServiceProxyEnv { return $false }
            Capture-Output { Cmd-Uninstall } | Out-Null
        }
        $saved = Read-JsonFile (Join-Path $cfg "opencode.json")
        Assert-Null $saved.PSObject.Properties["plugins"]
        Assert-ArrayEqual @($saved.skills) @("keep-me")
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "off stops the watcher, removes autostart and clears stale service proxy env" {
    $tmp = New-TempDir "core-off"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $calls = New-Object System.Collections.ArrayList
            function Stop-WatcherDaemon { [void]$calls.Add("stop-watcher") }
            function Remove-AutoStart { [void]$calls.Add("remove-autostart") }
            function Test-ServiceProxyEnv { [void]$calls.Add("check-proxy"); return $true }
            function Clear-ServiceProxyEnv { [void]$calls.Add("clear-proxy"); return $true }
            function Restart-Service { [void]$calls.Add("restart"); return $null }
            function Test-ArmanTunActive { return [pscustomobject]@{ selection = "BG" } }
            $out = Capture-Output { Cmd-Off }
            Assert-Contains $out "watcher stopped, autostart removed, opencode proxy cleared"
            Assert-Contains $out "Arman TUN is still on; turn the proxy off in Arman for direct egress"
            Assert-ArrayEqual @($calls) @("stop-watcher", "remove-autostart", "check-proxy", "clear-proxy", "restart")
            $done = @(Find-TimelineEvents $script:TimelineFile "off.done")
            Assert-Equal $done.Count 1
            Assert-Equal $done[0].data.armanTun $true
            Assert-Equal $done[0].data.proxyWasSet $true
            Assert-Equal $done[0].data.proxyCleared $true
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "service proxy env is detected even when service.json has duplicate legacy no_proxy keys" {
    $tmp = New-TempDir "core-service-env"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        New-Item -ItemType Directory -Path $cfg -Force | Out-Null
        $raw = '{"remote":{},"env":{"NO_PROXY":"localhost,127.0.0.1,::1","no_proxy":"localhost,127.0.0.1,::1","HTTPS_PROXY":"http://127.0.0.1:7890","https_proxy":""}}'
        [System.IO.File]::WriteAllText((Join-Path $cfg "service.json"), $raw, (New-Object System.Text.UTF8Encoding($false)))
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $calls = New-Object System.Collections.ArrayList
            function Set-ServiceEnv {
                param([string]$Name, [string]$Value)
                [void]$calls.Add([string]$Name + "=" + [string]$Value)
                $path = Join-Path $script:ConfigDir "service.json"
                $text = [System.IO.File]::ReadAllText($path)
                $text = [regex]::Replace($text, '"' + [regex]::Escape($Name) + '"\s*:\s*"[^"]*"', '"' + $Name + '":"' + $Value + '"')
                [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
            }
            Assert-True (Test-ServiceProxyEnv)
            Assert-True (Clear-ServiceProxyEnv)
            Assert-ArrayEqual @($calls) @("HTTPS_PROXY=")
            Assert-False (Test-ServiceProxyEnv)
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "service proxy env is ignored when only NO_PROXY keys are present" {
    $tmp = New-TempDir "core-service-env-clean"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        New-Item -ItemType Directory -Path $cfg -Force | Out-Null
        $raw = '{"remote":{},"env":{"NO_PROXY":"localhost,127.0.0.1,::1","no_proxy":"localhost,127.0.0.1,::1"}}'
        [System.IO.File]::WriteAllText((Join-Path $cfg "service.json"), $raw, (New-Object System.Text.UTF8Encoding($false)))
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            function Set-ServiceEnv { throw "proxy env must not be changed" }
            Assert-False (Test-ServiceProxyEnv)
            Assert-False (Clear-ServiceProxyEnv)
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "Clear-ServiceProxyEnv reports false when the proxy key cannot be removed" {
    $tmp = New-TempDir "core-service-env-stuck"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        New-Item -ItemType Directory -Path $cfg -Force | Out-Null
        $raw = '{"remote":{},"env":{"HTTPS_PROXY":"http://127.0.0.1:7890"}}'
        [System.IO.File]::WriteAllText((Join-Path $cfg "service.json"), $raw, (New-Object System.Text.UTF8Encoding($false)))
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            function Set-ServiceEnv { param([string]$Name, [string]$Value) }
            Assert-True (Test-ServiceProxyEnv)
            Assert-False (Clear-ServiceProxyEnv)
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "Get-RestInt rejects missing or non-positive values and keeps positive ones" {
    $tmp = New-TempDir "core-rest-int"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $Rest = @("next", "-Tries", "2")
            Assert-Equal (Get-RestInt @("-Tries", "--tries") 3) 2
            $Rest = @("next", "-Tries", "0")
            Assert-Equal (Get-RestInt @("-Tries", "--tries") 3) 3
            $Rest = @("next", "-Tries", "-4")
            Assert-Equal (Get-RestInt @("-Tries", "--tries") 3) 3
            $Rest = @("next", "-Tries", "abc")
            Assert-Equal (Get-RestInt @("-Tries", "--tries") 3) 3
            $Rest = @("next", "-Tries")
            Assert-Equal (Get-RestInt @("-Tries", "--tries") 3) 3
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "watcher command line detection accepts both flag orders and quoted paths" {
    $tmp = New-TempDir "core-watcher-cmdline"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $entry = Join-Path $script:ScriptDir "opencode-unlimited.ps1"
            Assert-True (Test-WatcherCommandLine ('powershell.exe -NoProfile -File "' + $entry + '" watch -follow -auto'))
            Assert-True (Test-WatcherCommandLine ('powershell.exe -File ' + $entry + ' watch -auto -follow'))
            Assert-False (Test-WatcherCommandLine ('powershell.exe -File "' + $entry + '" watch -auto'))
            Assert-False (Test-WatcherCommandLine ('powershell.exe -File "' + $entry + '" watch -follow'))
            Assert-False (Test-WatcherCommandLine ('powershell.exe -File "' + $entry + '" vpn on'))
            Assert-False (Test-WatcherCommandLine '')
            $spaced = 'C:\Some Folder\OpenCode-Unlimited\bin\opencode-unlimited.ps1'
            $line = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $spaced + '" watch -follow -auto'
            Assert-True (Test-WatcherCommandLine $line $spaced)
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "vpn next and unknown commands set a failing exit code" {
    $tmp = New-TempDir "core-exit-codes"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            function Invoke-VpnRotate { return $null }
            $Rest = @("next")
            Capture-Output { Cmd-Vpn } | Out-Null
            Assert-Equal $script:CommandExit 1
            $script:CommandExit = 0
            $Rest = @("bogus")
            Capture-Output { Cmd-Vpn } | Out-Null
            Assert-Equal $script:CommandExit 1
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "cli --version prints the tool version through powershell -File" {
    $tmp = New-TempDir "core-cli-version"
    try {
        $names = @("OPENCODE_UNLIMITED_CONFIG_DIR", "OPENCODE_UNLIMITED_DATA_DIR", "OPENCODE_UNLIMITED_TIMELINE", "OPENCODE_UNLIMITED_OPENCODE")
        $saved = @{}
        foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, "Process") }
        try {
            $env:OPENCODE_UNLIMITED_CONFIG_DIR = Join-Path $tmp "config"
            $env:OPENCODE_UNLIMITED_DATA_DIR = Join-Path $tmp "data"
            $env:OPENCODE_UNLIMITED_TIMELINE = "0"
            $env:OPENCODE_UNLIMITED_OPENCODE = Join-Path $tmp "missing-opencode.exe"
            $out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:MainScript --version 2>&1 | Out-String)
            Assert-Contains $out "opencode-unlimited 2.0.0"
            Assert-Contains $out "opencode   : not detected"
        } finally {
            foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name], "Process") }
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Complete-TestRun

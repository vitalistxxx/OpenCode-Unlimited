$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

Write-TestSuite "core: timeline, config, plugin registration"

Run-Test "timeline writes jsonl events, reads them back and formats them" {
    $tmp = New-TempDir "core-timeline"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Write-Timeline "unit.first" ([ordered]@{ run = "abc"; count = 2 })
            Write-Timeline "unit.second"
            $events = @(Read-TimelineEvents)
            Assert-Equal $events.Count 2
            Assert-Equal $events[0].kind "unit.first"
            Assert-Equal $events[0].data.run "abc"
            Assert-Equal ([int]$events[0].data.count) 2
            Assert-Equal ([int]$events[0].pid) $PID
            Assert-True ($events[0].at -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$')
            Assert-Equal $events[1].kind "unit.second"
            Assert-Null $events[1].data
            $line = Format-TimelineEvent $events[0]
            Assert-Contains $line "[unit.first]"
            Assert-Contains $line '"run":"abc"'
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
            $prev = Get-TimelineEvents $script:TimelinePrevFile
            Assert-Equal @($prev).Count 1
            Assert-Equal $prev[0].kind "unit.before"
            $current = Get-TimelineEvents $script:TimelineFile
            Assert-Equal @($current).Count 1
            Assert-Equal $current[0].kind "unit.after"
            $all = @(Read-TimelineEvents)
            Assert-Equal $all.Count 2
            Assert-Equal $all[0].kind "unit.before"
            Assert-Equal $all[1].kind "unit.after"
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

Run-Test "config defaults, merge, updatedAt and malformed state" {
    $tmp = New-TempDir "core-config"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            $defaults = Get-Config
            Assert-Equal $defaults.model "deepseek-v4.1-flash-free"
            Assert-Equal $defaults.ipMode "manual"
            Assert-Equal $defaults.egressProvider "auto"
            Assert-Equal $defaults.autoTries 12
            Assert-Equal $defaults.bridgePort 8899
            Assert-Equal ([int]$defaults.bridgePort) 8899
            Assert-False ([bool]$defaults.autoMode)
            Assert-Equal $defaults.pluginPath $script:PluginFile

            Write-JsonFile $script:StateFile ([ordered]@{
                model = "custom-model"
                autoMode = $true
                egressProvider = "arman"
                proxyPool = @("http://a:1", "http://b:2")
                customFlag = "kept"
            })
            $loaded = Get-Config
            Assert-Equal $loaded.model "custom-model"
            Assert-Equal $loaded.autoMode $true
            Assert-Equal $loaded.egressProvider "arman"
            Assert-Equal @($loaded.proxyPool).Count 2
            Assert-Equal $loaded.customFlag "kept"
            Assert-Equal $loaded.autoTries 12

            Save-Config $loaded
            $saved = Read-JsonFile $script:StateFile
            Assert-True ($saved.updatedAt -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')
            Assert-Equal $saved.model "custom-model"
            Assert-Equal $saved.customFlag "kept"

            [System.IO.File]::WriteAllText($script:StateFile, "{broken json", (New-Object System.Text.UTF8Encoding($false)))
            $fallback = Get-Config
            Assert-Equal $fallback.model "deepseek-v4.1-flash-free"
            Assert-Equal $fallback.egressProvider "auto"
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "plugin registration: missing config, add, keep others, disable and object entries" {
    $tmp = New-TempDir "core-plugin-reg"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Assert-False (Test-PluginRegistered)
            Assert-Equal @(Get-RegisteredPlugins $null).Count 0
            Assert-Equal @(Get-RegisteredPlugins ([pscustomobject]@{})).Count 0

            Write-JsonFile $script:StateFile ([ordered]@{})
            Assert-True (Register-PluginEntry $true)
            Assert-True (Test-PluginRegistered)
            $saved = Read-JsonFile (Join-Path $cfg "opencode.json")
            Assert-ArrayEqual @($saved.plugins) @("./plugins/unlimited-shield")

            Write-JsonFile (Join-Path $cfg "opencode.json") ([ordered]@{
                theme = "dark"
                plugins = @("other-plugin", [ordered]@{ package = "object-plugin" })
            })
            $list = @(Get-RegisteredPlugins (Read-GlobalConfig))
            Assert-ArrayEqual $list @("other-plugin", "object-plugin")
            Assert-True (Register-PluginEntry $true)
            $saved = Read-JsonFile (Join-Path $cfg "opencode.json")
            Assert-Equal $saved.theme "dark"
            Assert-ArrayEqual @($saved.plugins) @("other-plugin", "object-plugin", "./plugins/unlimited-shield")

            Assert-True (Register-PluginEntry $false)
            Assert-False (Test-PluginRegistered)
            $saved = Read-JsonFile (Join-Path $cfg "opencode.json")
            Assert-ArrayEqual @($saved.plugins) @("other-plugin", "object-plugin")
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "plugin registration: string plugins entry is preserved and converted" {
    $tmp = New-TempDir "core-plugin-str"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Write-JsonFile (Join-Path $cfg "opencode.json") ([ordered]@{ model = "m"; plugins = "./single-plugin" })
            $list = @(Get-RegisteredPlugins (Read-GlobalConfig))
            Assert-ArrayEqual $list @("./single-plugin")
            Assert-True (Register-PluginEntry $true)
            $saved = Read-JsonFile (Join-Path $cfg "opencode.json")
            Assert-Equal $saved.model "m"
            Assert-ArrayEqual @($saved.plugins) @("./single-plugin", "./plugins/unlimited-shield")
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "plugin registration prefers opencode.jsonc over opencode.json" {
    $tmp = New-TempDir "core-plugin-jsonc"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Write-JsonFile (Join-Path $cfg "opencode.json") ([ordered]@{ marker = "json" })
            Write-JsonFile (Join-Path $cfg "opencode.jsonc") ([ordered]@{ marker = "jsonc" })
            Assert-Equal (Get-GlobalConfigPath) (Join-Path $cfg "opencode.jsonc")
            Assert-True (Register-PluginEntry $true)
            Assert-Equal (Read-JsonFile (Join-Path $cfg "opencode.json")).marker "json"
            $jsonc = Read-JsonFile (Join-Path $cfg "opencode.jsonc")
            Assert-Equal $jsonc.marker "jsonc"
            Assert-ArrayEqual @($jsonc.plugins) @("./plugins/unlimited-shield")
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "plugin install, state transitions, park and restore" {
    $tmp = New-TempDir "core-plugin-state"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Assert-Equal (Get-PluginState) "not installed"
            Assert-PathMissing $script:PluginFile
            Assert-Equal (Get-InstalledPluginVersion) ""

            Assert-True (Install-Plugin)
            Assert-FileExists $script:PluginFile
            Assert-Equal (Get-InstalledPluginVersion) "2.0.2"
            Assert-Equal (Get-PluginState) "enabled (waiting for a server load)"
            Assert-Null (Test-PluginLive)

            Write-JsonFile $script:PluginMarker ([ordered]@{
                plugin = "unlimited-shield"; loaded = $true; version = "2.0.2"; appVersion = "1.2.3"
                at = [DateTime]::UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
            })
            Assert-Equal (Get-PluginState) "loaded"
            $live = Test-PluginLive
            Assert-NotNull $live
            Assert-Equal $live.version "2.0.2"
            Assert-Equal $live.appVersion "1.2.3"

            Set-PluginEnabled $false
            Assert-PathMissing $script:PluginFile
            Assert-FileExists ($script:PluginFile + ".off")
            Assert-False (Test-PluginRegistered)
            Assert-Equal (Get-PluginState) "off (parked as index.js.off)"
            Assert-Null (Test-PluginLive)

            Set-PluginEnabled $true
            Assert-FileExists $script:PluginFile
            Assert-PathMissing ($script:PluginFile + ".off")
            Assert-True (Test-PluginRegistered)
            Assert-Equal (Get-PluginState) "loaded"

            Remove-Item $script:PluginFile -Force
            Assert-Equal (Get-PluginState) "listed in config, file missing"
            Write-JsonFile (Join-Path $cfg "opencode.json") ([ordered]@{ plugins = @() })
            [System.IO.File]::WriteAllText($script:PluginFile, "// placeholder", (New-Object System.Text.UTF8Encoding($false)))
            Assert-Equal (Get-PluginState) "installed, not listed in config"
            Assert-Null (Test-PluginLive)
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Run-Test "plugin live rejects a stale marker from another plugin or unloaded state" {
    $tmp = New-TempDir "core-plugin-stale"
    try {
        $cfg = Join-Path $tmp "config"
        $data = Join-Path $tmp "data"
        Invoke-MainLib -ConfigDir $cfg -DataDir $data -Body {
            Assert-True (Install-Plugin)
            Write-JsonFile $script:PluginMarker ([ordered]@{ plugin = "other"; loaded = $true; version = "2.0.2" })
            Assert-Null (Test-PluginLive)
            Write-JsonFile $script:PluginMarker ([ordered]@{ plugin = "unlimited-shield"; loaded = $false; version = "2.0.2" })
            Assert-Null (Test-PluginLive)
            Assert-Equal (Get-PluginState) "enabled (waiting for a server load)"
            Write-JsonFile $script:PluginMarker ([ordered]@{ plugin = "unlimited-shield"; loaded = $true; version = "2.0.2" })
            Assert-NotNull (Test-PluginLive)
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

Run-Test "capture settings and path variables follow the isolated config dir" {
    $tmp = New-TempDir "core-capture-lib"
    try {
        $cfg = Join-Path $tmp "config"
        Invoke-CaptureLib -ConfigDir $cfg -Body {
            Assert-Equal $ConfigDir $cfg
            Assert-Equal $CaptureDir (Join-Path $cfg "limit-captures")
            Assert-Equal $RingDir (Join-Path $cfg "limit-captures\ring")
            Assert-Equal $StateFile (Join-Path $cfg "unlimited-capture.json")
            Assert-Equal $TimelineFile (Join-Path $cfg "unlimited-timeline.jsonl")
            Assert-Equal $PostSec 90
            Assert-Equal $PreFileKb 1024
            Assert-Equal $RingFiles 20
            Assert-Equal $RingSeconds 30
            Assert-Equal $SnapLen 512
        }
    } finally {
        Remove-TempDirSafe $tmp
    }
}

Complete-TestRun

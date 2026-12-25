function Invoke-MainLib {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigDir,
        [Parameter(Mandatory = $true)][string]$DataDir,
        [hashtable]$Env = @{},
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($name in @(
        "OPENCODE_UNLIMITED_LIB_ONLY",
        "OPENCODE_UNLIMITED_CONFIG_DIR",
        "OPENCODE_UNLIMITED_DATA_DIR",
        "OPENCODE_UNLIMITED_ARMAN_API",
        "OPENCODE_UNLIMITED_TRACE_URL",
        "OPENCODE_UNLIMITED_ARMAN_DIR",
        "OPENCODE_UNLIMITED_ARMAN_EXE",
        "OPENCODE_UNLIMITED_OPENCODE",
        "OPENCODE_UNLIMITED_CAPTURE_HELPER",
        "OPENCODE_UNLIMITED_TIMELINE",
        "OPENCODE_UNLIMITED_INFO_TTL",
        "HOME",
        "USERPROFILE",
        "LOCALAPPDATA",
        "APPDATA",
        "XDG_CONFIG_HOME",
        "OPENCODE_CONFIG_HOME",
        "OPENCODE_CONFIG_DIR",
        "OPENCODE_DATA_HOME",
        "OPENCODE_DATA_DIR"
    )) {
        if (-not $names.Contains($name)) { $names.Add($name) }
    }
    foreach ($key in $Env.Keys) {
        if (-not $names.Contains([string]$key)) { $names.Add([string]$key) }
    }
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
    }
    try {
        $base = @{
            OPENCODE_UNLIMITED_LIB_ONLY = "1"
            OPENCODE_UNLIMITED_CONFIG_DIR = $ConfigDir
            OPENCODE_UNLIMITED_DATA_DIR = $DataDir
            OPENCODE_UNLIMITED_TIMELINE = "1"
            HOME = (Join-Path $DataDir "home")
            USERPROFILE = (Join-Path $DataDir "home")
            LOCALAPPDATA = (Join-Path $DataDir "LocalAppData")
            APPDATA = (Join-Path $DataDir "AppData")
        }
        foreach ($name in $base.Keys) {
            if (-not $Env.ContainsKey($name)) {
                [Environment]::SetEnvironmentVariable($name, [string]$base[$name], "Process")
            }
        }
        foreach ($key in $Env.Keys) {
            if ($null -eq $Env[$key]) {
                [Environment]::SetEnvironmentVariable([string]$key, $null, "Process")
            } else {
                [Environment]::SetEnvironmentVariable([string]$key, [string]$Env[$key], "Process")
            }
        }
        . $script:MainScript -Command help
        & $Body
    } finally {
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name], "Process")
        }
    }
}

function Invoke-CaptureLib {
    param(
        [Parameter(Mandatory = $true)][string]$ConfigDir,
        [hashtable]$Env = @{},
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($name in @(
        "OPENCODE_UNLIMITED_CAPTURE_LIB_ONLY",
        "OPENCODE_UNLIMITED_CONFIG_DIR",
        "OPENCODE_UNLIMITED_DUMPCAP",
        "OPENCODE_UNLIMITED_MERGECAP",
        "OPENCODE_UNLIMITED_TIMELINE",
        "OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL",
        "OPENCODE_UNLIMITED_CAPTURE_ACTIVE_ADAPTERS"
    )) {
        if (-not $names.Contains($name)) { $names.Add($name) }
    }
    foreach ($key in $Env.Keys) {
        if (-not $names.Contains([string]$key)) { $names.Add([string]$key) }
    }
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
    }
    try {
        [Environment]::SetEnvironmentVariable("OPENCODE_UNLIMITED_CAPTURE_LIB_ONLY", "1", "Process")
        [Environment]::SetEnvironmentVariable("OPENCODE_UNLIMITED_TIMELINE", "1", "Process")
        foreach ($key in $Env.Keys) {
            if ($null -eq $Env[$key]) {
                [Environment]::SetEnvironmentVariable([string]$key, $null, "Process")
            } else {
                [Environment]::SetEnvironmentVariable([string]$key, [string]$Env[$key], "Process")
            }
        }
        . $script:CaptureScript -ConfigDir $ConfigDir
        & $Body
    } finally {
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name], "Process")
        }
    }
}

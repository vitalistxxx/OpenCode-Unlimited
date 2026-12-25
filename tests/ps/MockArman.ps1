function Start-MockArman([string]$Token = "test-token") {
    $node = Get-Command node -ErrorAction Stop
    $server = Join-Path $script:TestsDir "mock-arman.mjs"
    if (-not (Test-Path -LiteralPath $server)) { throw ("missing mock server: " + $server) }
    $dir = New-TempDir "mock-arman"
    $portFile = Join-Path $dir "port.json"
    $out = Join-Path $dir "server.out"
    $err = Join-Path $dir "server.err"
    $argList = @(
        ('"' + $server + '"'),
        "--port", "0",
        "--token", $Token,
        "--portfile", ('"' + $portFile + '"')
    )
    $proc = Start-Process -FilePath $node.Source -ArgumentList $argList -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err
    $deadline = (Get-Date).AddSeconds(10)
    while (-not (Test-Path -LiteralPath $portFile)) {
        if ($proc.HasExited) {
            $detail = ""
            try { $detail = (Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue) + " " + (Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue) } catch { }
            throw ("mock Arman exited early: " + $detail)
        }
        if ((Get-Date) -ge $deadline) {
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { }
            throw "mock Arman did not write its port file in time"
        }
        Start-Sleep -Milliseconds 40
    }
    Start-Sleep -Milliseconds 60
    $info = Get-Content -LiteralPath $portFile -Raw | ConvertFrom-Json
    return [pscustomobject]@{
        Process  = $proc
        Pid      = [int]$proc.Id
        Url      = [string]$info.url
        Port     = [int]$info.port
        Token    = $Token
        Dir      = $dir
        PortFile = $portFile
    }
}

function Stop-MockArman($Mock) {
    if (-not $Mock) { return }
    try {
        if ($Mock.Process -and -not $Mock.Process.HasExited) {
            Stop-Process -Id ([int]$Mock.Process.Id) -Force -ErrorAction SilentlyContinue
        }
    } catch { }
    Start-Sleep -Milliseconds 120
    Remove-TempDirSafe $Mock.Dir
}

function Invoke-MockArman($Mock, [string]$Method, [string]$Path, $Body = $null) {
    $params = @{
        Uri             = ([string]$Mock.Url + $Path)
        Method          = $Method
        UseBasicParsing = $true
        TimeoutSec      = 8
    }
    if ($null -ne $Body) {
        $params["ContentType"] = "application/json"
        $params["Body"] = ($Body | ConvertTo-Json -Depth 12 -Compress)
    }
    $resp = Invoke-WebRequest @params
    if ($resp.Content) { return ($resp.Content | ConvertFrom-Json) }
    return $null
}

function Set-MockArman($Mock, $Config) {
    Invoke-MockArman $Mock "POST" "/__config" $Config | Out-Null
}

function Get-MockArmanState($Mock) {
    return (Invoke-MockArman $Mock "GET" "/__state")
}

function Reset-MockArman($Mock) {
    Invoke-MockArman $Mock "POST" "/__reset" | Out-Null
}

function New-MockTokenDir([string]$Token = "test-token") {
    $dir = New-TempDir "arman-data"
    [System.IO.File]::WriteAllText((Join-Path $dir "local-api.token"), ($Token + "`n"), (New-Object System.Text.UTF8Encoding($false)))
    return $dir
}

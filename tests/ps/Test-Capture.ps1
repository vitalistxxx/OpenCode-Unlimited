$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "Common.ps1")
. (Join-Path $PSScriptRoot "MainLib.ps1")

$mergecap = Join-Path $script:TestsDir "fake-mergecap.cmd"

function Invoke-ProcessCapture {
    param(
        [Parameter(Mandatory = $true)][string]$FileName,
        [string]$Arguments = "",
        [hashtable]$Env = @{},
        [int]$TimeoutMs = 30000,
        [string]$WorkingDirectory = ""
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    foreach ($key in $Env.Keys) {
        if ($null -eq $Env[$key]) {
            [void]$psi.EnvironmentVariables.Remove([string]$key)
        } else {
            $psi.EnvironmentVariables[[string]$key] = [string]$Env[$key]
        }
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($TimeoutMs)
    if (-not $exited) {
        try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
        [void]$proc.WaitForExit(5000)
    }
    $result = [pscustomobject]@{
        ExitCode = if ($exited) { $proc.ExitCode } else { -1 }
        TimedOut = (-not $exited)
        StdOut = [string]$stdoutTask.Result
        StdErr = [string]$stderrTask.Result
    }
    $proc.Dispose()
    return $result
}

function Add-TimelineEvent([string]$Path, [string]$Kind, $Data) {
    $entry = [ordered]@{
        at   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
        kind = $Kind
        pid  = $PID
    }
    if ($null -ne $Data) { $entry.data = $Data }
    $line = ($entry | ConvertTo-Json -Depth 8 -Compress) + "`n"
    [System.IO.File]::AppendAllText($Path, $line, (New-Object System.Text.UTF8Encoding($false)))
}

$tmpRoot = New-TempDir "capture"
$fakeExe = $null

try {
    $fakeDir = Join-Path $tmpRoot "fakebin"
    New-Item -ItemType Directory -Path $fakeDir -Force | Out-Null
    $fakeExe = Join-Path $fakeDir "dumpcap.exe"
    $dumpcapSource = @'
using System;
using System.IO;
using System.Threading;

class FakeDumpcap {
    static string Ctl = Environment.GetEnvironmentVariable("OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL") ?? "";

    static void Log(string line) {
        if (Ctl == "") return;
        try {
            Directory.CreateDirectory(Ctl);
            File.AppendAllText(Path.Combine(Ctl, "invocations.log"), line + "\n");
        } catch { }
    }

    static int Main(string[] args) {
        Log("args " + string.Join(" ", args));
        bool listOnly = Array.IndexOf(args, "-D") >= 0;
        if (listOnly) {
            if (Ctl != "") {
                string failFlag = Path.Combine(Ctl, "list-fail.txt");
                if (File.Exists(failFlag)) {
                    string msg = File.ReadAllText(failFlag).Trim();
                    if (msg == "") msg = "No interfaces found! Make sure Npcap is installed.";
                    Console.Error.WriteLine(msg);
                    return 1;
                }
                string listFile = Path.Combine(Ctl, "interfaces.txt");
                if (File.Exists(listFile)) {
                    Console.WriteLine(File.ReadAllText(listFile).TrimEnd('\r', '\n'));
                    return 0;
                }
            }
            Console.WriteLine("1. \\Device\\NPF_{ARM} (Arman VPN)");
            Console.WriteLine("2. \\Device\\NPF_{ETH} (Ethernet)");
            Console.WriteLine("3. \\Device\\NPF_{LOOP} (Loopback Adapter)");
            return 0;
        }
        if (Ctl != "") {
            string starts = Path.Combine(Ctl, "start-errors.txt");
            if (File.Exists(starts)) {
                string[] lines = File.ReadAllLines(starts);
                string first = lines.Length > 0 ? lines[0] : "";
                string[] rest = new string[Math.Max(0, lines.Length - 1)];
                if (rest.Length > 0) Array.Copy(lines, 1, rest, 0, rest.Length);
                if (rest.Length == 0) File.Delete(starts);
                else File.WriteAllLines(starts, rest);
                if (!string.IsNullOrWhiteSpace(first)) {
                    string[] parts = first.Split(new char[] { '|' }, 2);
                    if (parts.Length == 2) {
                        int code = 1;
                        int.TryParse(parts[0], out code);
                        if (code == 0) code = 1;
                        Console.Error.WriteLine(parts[1]);
                        return code;
                    }
                }
            }
        }
        string outPath = "";
        for (int i = 0; i < args.Length - 1; i++) {
            if (args[i] == "-w") outPath = args[i + 1];
        }
        if (outPath == "") return 0;
        try {
            string dir = Path.GetDirectoryName(outPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            FileStream fs = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
            byte[] header = new byte[] { 0x0A, 0x0D, 0x0D, 0x0A };
            fs.Write(header, 0, header.Length);
            fs.Flush();
            for (int n = 1; n <= 3000; n++) {
                Thread.Sleep(200);
                byte[] chunk = System.Text.Encoding.ASCII.GetBytes("fake-packet-" + n + "|");
                fs.Write(chunk, 0, chunk.Length);
                fs.Flush();
            }
            fs.Dispose();
        } catch { }
        return 0;
    }
}
'@
    Add-Type -TypeDefinition $dumpcapSource -OutputType ConsoleApplication -OutputAssembly $fakeExe -ErrorAction Stop

    Write-TestSuite "capture: interface selection and filter resolution"

    Run-Test "Select-CaptureInterface picks by index, name, device, substring and auto order" {
        $tmp = New-TempDir "cap-select"
        try {
            $cfg = Join-Path $tmp "config"
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                $ifaces = @(
                    [pscustomobject]@{ Index = 1; Device = "\Device\NPF_{ARM}"; Name = "Arman VPN" },
                    [pscustomobject]@{ Index = 2; Device = "\Device\NPF_{ETH}"; Name = "Ethernet" },
                    [pscustomobject]@{ Index = 3; Device = "\Device\NPF_{WIFI}"; Name = "Wi-Fi" }
                )
                Assert-Null (Select-CaptureInterface @() "")
                Assert-Equal (Select-CaptureInterface $ifaces "2").Name "Ethernet"
                Assert-Equal (Select-CaptureInterface $ifaces "Ethernet").Index 2
                Assert-Equal (Select-CaptureInterface $ifaces "\Device\NPF_{WIFI}").Index 3
                Assert-Equal (Select-CaptureInterface $ifaces "Wi").Index 3
                Assert-Null (Select-CaptureInterface $ifaces "9")
                Assert-Null (Select-CaptureInterface $ifaces "Mystery")

                function Get-NetRoute { param([string]$DestinationPrefix) return @() }
                function Get-ActiveAdapterNames { return @() }
                Assert-Equal (Select-CaptureInterface $ifaces "").Name "Arman VPN"

                function Get-ActiveAdapterNames { return @("Ethernet", "Arman VPN") }
                Assert-Equal (Select-CaptureInterface $ifaces "").Name "Arman VPN"

                function Get-ActiveAdapterNames { return @("Ethernet") }
                Assert-Equal (Select-CaptureInterface $ifaces "").Name "Ethernet"

                $noArman = @(
                    [pscustomobject]@{ Index = 2; Device = "\Device\NPF_{ETH}"; Name = "Ethernet" },
                    [pscustomobject]@{ Index = 3; Device = "\Device\NPF_{WIFI}"; Name = "Wi-Fi" }
                )
                function Get-NetRoute {
                    param([string]$DestinationPrefix)
                    return @([pscustomobject]@{ InterfaceIndex = 7; RouteMetric = 0; InterfaceMetric = 10 })
                }
                function Get-NetAdapter {
                    param([int]$InterfaceIndex, [switch]$ErrorAction)
                    return [pscustomobject]@{ Name = "Wi-Fi"; InterfaceDescription = "Intel Wi-Fi"; Status = "Up" }
                }
                Assert-Equal (Select-CaptureInterface $noArman "").Name "Wi-Fi"

                function Get-NetRoute { param([string]$DestinationPrefix) return @() }
                function Get-ActiveAdapterNames { return @("Ethernet", "Wi-Fi") }
                Assert-Null (Select-CaptureInterface $noArman "")

                $onlyEth = @([pscustomobject]@{ Index = 2; Device = "\Device\NPF_{ETH}"; Name = "Ethernet" })
                function Get-ActiveAdapterNames { return @("Ethernet") }
                Assert-Equal (Select-CaptureInterface $onlyEth "").Name "Ethernet"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Resolve-CaptureFilter keeps custom filters and builds a bounded OpenCode filter by default" {
        $tmp = New-TempDir "cap-filter"
        try {
            $cfg = Join-Path $tmp "config"
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                Assert-Equal (Resolve-CaptureFilter "  tcp port 443 and host example.com  ") "tcp port 443 and host example.com"
                $auto = Resolve-CaptureFilter ""
                Assert-True ($auto.StartsWith("tcp port 443 and (")) $auto
                Assert-True ($auto.EndsWith(")")) $auto
                Assert-True ($auto.Length -lt 400) "filter should stay bounded"
                Assert-True ($auto -match 'opencode\.ai' -or $auto -match 'ip6? host ') $auto
                Assert-Equal (Resolve-CaptureFilter "   ") (Resolve-CaptureFilter "")
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Write-TestSuite "capture: Find-LimitTrigger"

    Run-Test "Find-LimitTrigger reads complete lines, skips old triggers and keeps partial lines for later" {
        $tmp = New-TempDir "cap-find"
        try {
            $cfg = Join-Path $tmp "config"
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                $file = Join-Path $cfg "timeline.jsonl"
                $old = (Get-Date).ToUniversalTime().AddMinutes(-10).ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
                $fresh = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
                $armAt = (Get-Date).ToUniversalTime()
                $off = [long]0
                Assert-Null (Find-LimitTrigger $file ([ref]$off) $armAt)

                Write-TextFile $file ('{"at":"' + $old + '","kind":"limit.detected","data":{"run":"old"}}' + "`n")
                Write-TextFile $file ('{"at":"' + $fresh + '","kind":"limit.detected","data":{"run":"first"}}' + "`n")
                $hit = Find-LimitTrigger $file ([ref]$off) $armAt
                Assert-NotNull $hit
                Assert-Equal $hit.kind "limit.detected"
                Assert-Equal $hit.data.run "first"
                Assert-Equal $off ([long](Get-Item -LiteralPath $file).Length)
                Assert-Null (Find-LimitTrigger $file ([ref]$off) $armAt)

                $before = $off
                [System.IO.File]::AppendAllText($file, '{"at":"' + $fresh + '","kind":"limit.detected","data":{"run":"partial"}}', (New-Object System.Text.UTF8Encoding($false)))
                Assert-Null (Find-LimitTrigger $file ([ref]$off) $armAt)
                Assert-Equal $off $before
                [System.IO.File]::AppendAllText($file, "`n", (New-Object System.Text.UTF8Encoding($false)))
                $hit2 = Find-LimitTrigger $file ([ref]$off) $armAt
                Assert-NotNull $hit2
                Assert-Equal $hit2.data.run "partial"

                [System.IO.File]::AppendAllText($file, "not json`n" + '{"kind":"vpn.rotate.ok"}' + "`n" + '{"at":"' + $fresh + '","kind":"limit.detected","data":{"run":"after-noise"}}' + "`n", (New-Object System.Text.UTF8Encoding($false)))
                $hit3 = Find-LimitTrigger $file ([ref]$off) $armAt
                Assert-NotNull $hit3
                Assert-Equal $hit3.data.run "after-noise"

                Write-TextFile $file ('{"at":"' + $fresh + '","kind":"limit.detected","data":{"run":"truncated-log"}}' + "`n")
                $off = [long]999999
                $hit4 = Find-LimitTrigger $file ([ref]$off) $armAt
                Assert-NotNull $hit4
                Assert-Equal $hit4.data.run "truncated-log"
                Assert-Equal $off ([long](Get-Item -LiteralPath $file).Length)
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Write-TestSuite "capture: Save-CaptureIncident"

    Run-Test "Save-CaptureIncident keeps a single file as packets.pcapng and writes metadata" {
        $tmp = New-TempDir "cap-save-single"
        try {
            $cfg = Join-Path $tmp "config"
            $work = Join-Path $cfg "limit-captures\work"
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            $pcap = Join-Path $work "ocu-ring_00001.pcapng"
            [System.IO.File]::WriteAllBytes($pcap, [byte[]](1, 2, 3, 4, 5, 6, 7, 8))
            $triggered = [DateTime]::Parse("2026-12-25T10:11:12Z").ToUniversalTime()
            $armAt = $triggered.AddMinutes(-2)
            $trigger = [pscustomobject]@{ at = "2026-12-25T10:11:11.000Z"; kind = "limit.detected"; data = [pscustomobject]@{ run = "run12345"; reason = "free usage limit" } }
            $iface = [pscustomobject]@{ Index = 1; Name = "Arman VPN"; Device = "\Device\NPF_{ARM}" }
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                $out = Capture-Output {
                    $res = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered -ArmAt $armAt -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap "C:\fake\dumpcap.exe" -DumpExitCode 0 -DumpExitedEarly $false -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir $work -Restarts 0
                    Write-Output ("RESULT " + $res.MergeStatus + " " + $res.Path)
                }
                Assert-Contains $out "capture saved"
                Assert-Contains $out "RESULT single"
                $dir = @(Get-ChildItem -LiteralPath (Join-Path $cfg "limit-captures") -Directory -Filter "incident-*")[0]
                Assert-Equal $dir.Name "incident-20261225-101112"
                $packets = Join-Path $dir.FullName "packets.pcapng"
                Assert-FileExists $packets
                Assert-PathMissing (Join-Path $dir.FullName "parts")
                $meta = Read-JsonFile (Join-Path $dir.FullName "incident.json")
                Assert-Equal $meta.schema 1
                Assert-Equal $meta.interface.name "Arman VPN"
                Assert-Equal $meta.interface.index 1
                Assert-Equal $meta.filter "tcp port 443"
                Assert-Equal $meta.triggerEvent.kind "limit.detected"
                Assert-Equal $meta.triggerEvent.data.run "run12345"
                Assert-Equal $meta.mergeStatus "single"
                Assert-Equal $meta.packets "packets.pcapng"
                Assert-ArrayEqual @($meta.files) @("packets.pcapng")
                Assert-Equal ([long]$meta.bytes) 8
                Assert-Equal $meta.dumpcapExitedEarly $false
                $saved = @(Find-TimelineEvents (Join-Path $cfg "unlimited-timeline.jsonl") "capture.saved")
                Assert-Equal $saved.Count 1
                Assert-Equal $saved[0].data.mergeStatus "single"
                Assert-Equal $saved[0].data.triggerRun "run12345"
                Assert-Equal ([long]$saved[0].data.bytes) 8
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Save-CaptureIncident merges multiple files with mergecap, including ring and work segments" {
        $tmp = New-TempDir "cap-save-merge"
        try {
            $cfg = Join-Path $tmp "config"
            $capDir = Join-Path $cfg "limit-captures"
            $work = Join-Path $capDir "work\seg-01"
            $ring = Join-Path $capDir "ring"
            New-Item -ItemType Directory -Path $work, $ring -Force | Out-Null
            $a = Join-Path $work "ocu-ring_00001.pcapng"
            $b = Join-Path $ring "ocu-ring_00002.pcapng"
            [System.IO.File]::WriteAllBytes($a, [System.Text.Encoding]::ASCII.GetBytes("AAA"))
            [System.IO.File]::WriteAllBytes($b, [System.Text.Encoding]::ASCII.GetBytes("BBBB"))
            [System.IO.File]::SetLastWriteTimeUtc($a, [DateTime]::UtcNow.AddSeconds(-5))
            [System.IO.File]::SetLastWriteTimeUtc($b, [DateTime]::UtcNow)
            $triggered = [DateTime]::Parse("2026-12-25T10:20:00Z").ToUniversalTime()
            $trigger = [pscustomobject]@{ at = "2026-12-25T10:19:59Z"; kind = "limit.detected"; data = [pscustomobject]@{ run = "run99999" } }
            $iface = [pscustomobject]@{ Index = 2; Name = "Ethernet"; Device = "\Device\NPF_{ETH}" }
            $mergeLog = Join-Path $tmp "merge.log"
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_MERGECAP = $mergecap; OPENCODE_UNLIMITED_FAKE_MERGE_LOG = $mergeLog } -Body {
                $out = Capture-Output {
                    $res = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered -ArmAt $triggered.AddMinutes(-1) -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap "C:\fake\dumpcap.exe" -DumpExitCode 0 -DumpExitedEarly $false -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir (Join-Path $cfg "limit-captures\work") -Restarts 1
                    Write-Output ("RESULT " + $res.MergeStatus + " " + $res.Files.Count + " " + $res.Bytes)
                }
                Assert-Contains $out "RESULT merged 1 7"
            }
            $dir = @(Get-ChildItem -LiteralPath $capDir -Directory | Where-Object { $_.Name -like "incident-*" }) | Select-Object -First 1
            $bytes = [System.IO.File]::ReadAllBytes((Join-Path $dir.FullName "packets.pcapng"))
            Assert-Equal ([System.Text.Encoding]::ASCII.GetString($bytes)) "AAABBBB"
            Assert-PathMissing (Join-Path $dir.FullName "parts")
            $meta = Read-JsonFile (Join-Path $dir.FullName "incident.json")
            Assert-Equal $meta.mergeStatus "merged"
            Assert-Equal ([int]$meta.restarts) 1
            Assert-Equal @($meta.files).Count 1
            $logText = [System.IO.File]::ReadAllText($mergeLog)
            Assert-Contains $logText "001-ocu-ring_00001.pcapng"
            Assert-Contains $logText "002-ocu-ring_00002.pcapng"
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Save-CaptureIncident keeps parts when mergecap is missing or fails" {
        $tmp = New-TempDir "cap-save-nomerge"
        try {
            $cfg = Join-Path $tmp "config"
            $work = Join-Path $cfg "limit-captures\work"
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $work "a.pcapng"), [byte[]](1, 1))
            [System.IO.File]::WriteAllBytes((Join-Path $work "b.pcapng"), [byte[]](2, 2, 2))
            $triggered = [DateTime]::Parse("2026-12-25T10:30:00Z").ToUniversalTime()
            $trigger = [pscustomobject]@{ at = "2026-12-25T10:29:59Z"; kind = "limit.detected"; data = [pscustomobject]@{ run = "run00001" } }
            $iface = [pscustomobject]@{ Index = 2; Name = "Ethernet"; Device = "\Device\NPF_{ETH}" }
            $noMergeDumpcap = Join-Path $tmp "bin\dumpcap.exe"
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_MERGECAP = (Join-Path $tmp "does-not-exist.exe") } -Body {
                $res = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered -ArmAt $triggered.AddMinutes(-1) -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap $noMergeDumpcap -DumpExitCode 0 -DumpExitedEarly $false -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir $work -Restarts 0
                Assert-Equal $res.MergeStatus "mergecap_not_found_parts_kept"
                Assert-Equal @($res.Files).Count 2
                Assert-Equal $res.Bytes 5
            }
            $first = @(Get-ChildItem -LiteralPath (Join-Path $cfg "limit-captures") -Directory -Filter "incident-*")[0]
            Assert-Equal @(Get-ChildItem -LiteralPath (Join-Path $first.FullName "parts") -File).Count 2
            $meta1 = Read-JsonFile (Join-Path $first.FullName "incident.json")
            Assert-Equal $meta1.mergeStatus "mergecap_not_found_parts_kept"
            Assert-Equal $meta1.packets ""

            $work2 = Join-Path $cfg "limit-captures\work2"
            New-Item -ItemType Directory -Path $work2 -Force | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $work2 "c.pcapng"), [byte[]](9, 9, 9))
            [System.IO.File]::WriteAllBytes((Join-Path $work2 "d.pcapng"), [byte[]](8, 8))
            $triggered2 = $triggered.AddSeconds(5)
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_MERGECAP = $mergecap; OPENCODE_UNLIMITED_FAKE_MERGE_FAIL = "1" } -Body {
                $res2 = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered2 -ArmAt $triggered2.AddMinutes(-1) -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap "C:\fake\dumpcap.exe" -DumpExitCode 0 -DumpExitedEarly $false -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir $work2 -Restarts 0
                Assert-Equal $res2.MergeStatus "merge_failed_parts_kept"
                Assert-Equal @($res2.Files).Count 2
                Assert-Equal $res2.Bytes 5
            }
            $dirs = @(Get-ChildItem -LiteralPath (Join-Path $cfg "limit-captures") -Directory -Filter "incident-*" | Sort-Object Name)
            Assert-Equal $dirs.Count 2
            $meta2 = Read-JsonFile (Join-Path $dirs[1].FullName "incident.json")
            Assert-Equal $meta2.mergeStatus "merge_failed_parts_kept"
            Assert-Contains ([string]$meta2.mergeError) "fake mergecap failure"
            Assert-PathMissing (Join-Path $dirs[1].FullName "packets.pcapng")
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Save-CaptureIncident handles no packets, zero-byte files and name collisions" {
        $tmp = New-TempDir "cap-save-empty"
        try {
            $cfg = Join-Path $tmp "config"
            $work = Join-Path $cfg "limit-captures\work"
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            $triggered = [DateTime]::Parse("2026-12-25T10:40:00Z").ToUniversalTime()
            $trigger = [pscustomobject]@{ at = "2026-12-25T10:39:59Z"; kind = "limit.detected"; data = [pscustomobject]@{ run = "run00002" } }
            $iface = [pscustomobject]@{ Index = 2; Name = "Ethernet"; Device = "\Device\NPF_{ETH}" }
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                $empty = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered -ArmAt $triggered.AddMinutes(-1) -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap "C:\fake\dumpcap.exe" -DumpExitCode 0 -DumpExitedEarly $true -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir $work -Restarts 0
                Assert-Equal $empty.MergeStatus "no_packets"
                Assert-Equal $empty.Packets ""
                Assert-Equal $empty.Bytes 0
                Assert-Equal $empty.Path (Join-Path $cfg "limit-captures\incident-20261225-104000")

                [System.IO.File]::WriteAllBytes((Join-Path $work "zero.pcapng"), (New-Object byte[] 0))
                $again = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered -ArmAt $triggered.AddMinutes(-1) -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap "C:\fake\dumpcap.exe" -DumpExitCode 0 -DumpExitedEarly $true -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir $work -Restarts 0
                Assert-Equal $again.MergeStatus "no_packets"
                Assert-Equal $again.Path (Join-Path $cfg "limit-captures\incident-20261225-104000-2")

                [System.IO.File]::WriteAllBytes((Join-Path $work "zero.pcapng"), [byte[]](7))
                $third = Save-CaptureIncident -Trigger $trigger -TriggeredAt $triggered -ArmAt $triggered.AddMinutes(-1) -InterfaceInfo $iface -FilterText "tcp port 443" -Dumpcap "C:\fake\dumpcap.exe" -DumpExitCode 0 -DumpExitedEarly $true -DumpErrPath (Join-Path $cfg "missing.err") -WorkDir $work -Restarts 0
                Assert-Equal $third.Path (Join-Path $cfg "limit-captures\incident-20261225-104000-3")
                Assert-Equal $third.MergeStatus "single"
                $meta = Read-JsonFile (Join-Path $third.Path "incident.json")
                Assert-Equal $meta.dumpcapExitedEarly $true
                Assert-Equal $meta.mergeStatus "single"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Write-TestSuite "capture: arm failures, status and list with the fake dumpcap"

    Run-Test "Invoke-CaptureArm reports missing dumpcap, unusable Npcap and unknown interface" {
        $tmp = New-TempDir "cap-arm-fail"
        try {
            $cfg = Join-Path $tmp "config"
            $ctl = Join-Path $tmp "ctl"
            New-Item -ItemType Directory -Path $ctl -Force | Out-Null
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                function Get-DumpcapPath { param([string]$Override) return $null }
                $out = Capture-Output { $r = Invoke-CaptureArm; Write-Output ("RET " + $r) }
                Assert-Contains $out "dumpcap.exe not found"
                Assert-Contains $out "RET False"
                $failed = @(Find-TimelineEvents $TimelineFile "capture.arm_failed")
                Assert-Equal $failed[-1].data.reason "dumpcap_not_found"
            }
            [System.IO.File]::WriteAllText((Join-Path $ctl "list-fail.txt"), "No interfaces found! Make sure Npcap is installed.", (New-Object System.Text.UTF8Encoding($false)))
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_DUMPCAP = $fakeExe; OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL = $ctl } -Body {
                $out = Capture-Output { $r = Invoke-CaptureArm; Write-Output ("RET " + $r) }
                Assert-Contains $out "Npcap is missing or not usable by dumpcap"
                Assert-Contains $out "dumpcap exit 1"
                Assert-Contains $out "RET False"
                $failed = @(Find-TimelineEvents $TimelineFile "capture.arm_failed")
                Assert-Equal $failed[-1].data.reason "npcap_unavailable"
            }
            Remove-Item -LiteralPath (Join-Path $ctl "list-fail.txt") -Force
            [System.IO.File]::WriteAllText((Join-Path $ctl "interfaces.txt"), "1. \Device\NPF_{ETH} (Ethernet)`n", (New-Object System.Text.UTF8Encoding($false)))
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_DUMPCAP = $fakeExe; OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL = $ctl } -Body {
                $Interface = "Missing Adapter"
                $out = Capture-Output { $r = Invoke-CaptureArm; Write-Output ("RET " + $r) }
                Assert-Contains $out "capture interface not found or ambiguous"
                Assert-Contains $out "available: 1 Ethernet"
                Assert-Contains $out "RET False"
                $failed = @(Find-TimelineEvents $TimelineFile "capture.arm_failed")
                Assert-Equal $failed[-1].data.reason "interface_not_found"
                Assert-Equal $failed[-1].data.preferred "Missing Adapter"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "arm, status, list, adapter rotation, trigger capture, save and cleanup end to end" {
        $tmp = New-TempDir "cap-e2e"
        $agentPid = 0
        $dumpPid = 0
        try {
            $cfg = Join-Path $tmp "config"
            $ctl = Join-Path $tmp "ctl"
            New-Item -ItemType Directory -Path $cfg, $ctl -Force | Out-Null
            $ifaceList = "1. \Device\NPF_{ARM} (Arman VPN)`n2. \Device\NPF_{ETH} (Ethernet)`n"
            [System.IO.File]::WriteAllText((Join-Path $ctl "interfaces.txt"), $ifaceList, (New-Object System.Text.UTF8Encoding($false)))
            $env = @{
                OPENCODE_UNLIMITED_CONFIG_DIR = $cfg
                OPENCODE_UNLIMITED_DATA_DIR = (Join-Path $tmp "data")
                OPENCODE_UNLIMITED_DUMPCAP = $fakeExe
                OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL = $ctl
                OPENCODE_UNLIMITED_TIMELINE = "1"
                OPENCODE_UNLIMITED_CAPTURE_ACTIVE_ADAPTERS = "Arman VPN;Arman VPN 2;Ethernet"
            }
            $arm = Invoke-ProcessCapture -FileName "powershell.exe" -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $script:CaptureScript + '" -Action arm -ConfigDir "' + $cfg + '" -PostSec 5 -RingSeconds 10') -Env $env -TimeoutMs 40000
            $armText = $arm.StdOut + "`n" + $arm.StdErr
            Assert-Equal $arm.ExitCode 0 ("arm failed: " + $armText)
            Assert-Contains $armText "armed (agent pid"

            $statePath = Join-Path $cfg "unlimited-capture.json"
            $timeline = Join-Path $cfg "unlimited-timeline.jsonl"
            $armed = Wait-Until { (Test-Path -LiteralPath $statePath) -and ((Read-JsonFile $statePath).status -eq "armed") } 10 200
            Assert-True $armed "armed state missing"
            $state = Read-JsonFile $statePath
            $agentPid = [int]$state.agentPid
            $dumpPid = [int]$state.dumpcapPid
            Assert-True ($agentPid -gt 0) "agent pid not recorded"
            Assert-True ($dumpPid -gt 0) "dumpcap pid not recorded"
            Assert-Equal $state.interfaceName "Arman VPN"
            Assert-True ([string]$state.filter -like "tcp port 443 and (*") ([string]$state.filter)
            Assert-Equal ([int]$state.postSec) 5
            Assert-FileExists (Join-Path $cfg "unlimited-capture.pid")
            Assert-True (@(Get-ChildItem -LiteralPath (Join-Path $cfg "limit-captures\ring") -File -Filter "*.pcapng").Count -ge 1) "no pre-roll ring file"

            $status = Invoke-ProcessCapture -FileName "powershell.exe" -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $script:CaptureScript + '" -Action status -ConfigDir "' + $cfg + '"') -Env $env -TimeoutMs 20000
            $statusText = $status.StdOut + "`n" + $status.StdErr
            Assert-Equal $status.ExitCode 0 ("status failed: " + $statusText)
            Assert-Contains $statusText "Npcap    : ready (2 capture interfaces)"
            Assert-Contains $statusText "auto if  : 1 Arman VPN"
            Assert-Contains $statusText "armed    : yes"
            Assert-Contains $statusText "capturing: yes"

            # Simulate a VPN adapter rename/rotation while the agent is armed.
            & taskkill.exe /PID $dumpPid /T /F 2>$null | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $ctl "interfaces.txt"), "1. \Device\NPF_{ARM2} (Arman VPN 2)`n2. \Device\NPF_{ETH} (Ethernet)`n", (New-Object System.Text.UTF8Encoding($false)))
            $restarted = Wait-Until { @(Find-TimelineEvents $timeline "capture.restart").Count -ge 1 } 20 200
            Assert-True $restarted "agent did not restart dumpcap after the adapter changed"
            $restartEvent = @(Find-TimelineEvents $timeline "capture.restart")[0]
            Assert-Equal $restartEvent.data.interface "Arman VPN 2"
            Assert-Equal ([int]$restartEvent.data.restartCount) 1
            $state2 = Read-JsonFile $statePath
            Assert-Equal $state2.interfaceName "Arman VPN 2"
            $dumpPid = [int]$state2.dumpcapPid
            Assert-True ($dumpPid -gt 0)
            $procAlive = Get-Process -Id $dumpPid -ErrorAction SilentlyContinue
            Assert-NotNull $procAlive

            Add-TimelineEvent $timeline "limit.detected" ([ordered]@{
                at = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ")
                run = "feed1234"
                message = "free usage limit reached"
                reason = "free usage limit"
                log = "C:\fake\opencode.log"
            })

            $saved = Wait-Until {
                @(Get-ChildItem -LiteralPath (Join-Path $cfg "limit-captures") -Directory -Filter "incident-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName "incident.json") }).Count -ge 1
            } 25 250
            if (-not $saved) {
                $dbgLog = if (Test-Path (Join-Path $cfg "unlimited-capture.log")) { [System.IO.File]::ReadAllText((Join-Path $cfg "unlimited-capture.log")) } else { "<no log>" }
                $dbgErr = if (Test-Path (Join-Path $cfg "unlimited-capture.err")) { [System.IO.File]::ReadAllText((Join-Path $cfg "unlimited-capture.err")) } else { "<no err>" }
                $dbgKinds = (Get-TimelineKinds $timeline) -join ","
                $dbgAgent = if (Get-Process -Id $agentPid -ErrorAction SilentlyContinue) { "alive" } else { "dead" }
                $dbgState = if (Test-Path $statePath) { [System.IO.File]::ReadAllText($statePath) } else { "<no state>" }
                throw ("incident not saved; agent=$dbgAgent state=$dbgState kinds=$dbgKinds log=$dbgLog err=$dbgErr")
            }
            $cleaned = Wait-Until { -not (Test-Path -LiteralPath $statePath) -and -not (Test-Path -LiteralPath (Join-Path $cfg "unlimited-capture.pid")) } 15 200
            Assert-True $cleaned "agent did not clean up its state files"
            Assert-True (Wait-Until { -not (Get-Process -Id $agentPid -ErrorAction SilentlyContinue) } 10 200) "agent process still running"
            Assert-True (Wait-Until { -not (Get-Process -Id $dumpPid -ErrorAction SilentlyContinue) } 10 200) "dumpcap process still running"
            Assert-PathMissing (Join-Path $cfg "limit-captures\ring")
            Assert-PathMissing (Join-Path $cfg "limit-captures\work")

            $dir = @(Get-ChildItem -LiteralPath (Join-Path $cfg "limit-captures") -Directory -Filter "incident-*")[0]
            $meta = Read-JsonFile (Join-Path $dir.FullName "incident.json")
            Assert-Equal $meta.mergeStatus "single"
            Assert-Equal $meta.packets "packets.pcapng"
            Assert-True ([long]$meta.bytes -gt 4) "packets file should not be empty"
            Assert-Equal ([int]$meta.restarts) 1
            Assert-Equal $meta.interface.name "Arman VPN 2"
            Assert-Equal ([int]$meta.interface.index) 1
            Assert-Equal $meta.triggerEvent.kind "limit.detected"
            Assert-Equal $meta.triggerEvent.data.run "feed1234"
            Assert-Equal $meta.triggerEvent.data.reason "free usage limit"
            Assert-Equal $meta.dumpcapExitedEarly $false
            Assert-FileExists (Join-Path $dir.FullName "packets.pcapng")

            $kinds = Get-TimelineKinds $timeline
            foreach ($kind in @("capture.armed", "capture.restart", "capture.trigger", "capture.saved")) {
                Assert-True ($kinds -contains $kind) ("missing capture timeline event " + $kind)
            }
            $triggerEvents = @(Find-TimelineEvents $timeline "capture.trigger")
            Assert-Equal $triggerEvents.Count 1
            Assert-Equal $triggerEvents[0].data.run "feed1234"
            Assert-Equal $triggerEvents[0].data.reason "free usage limit"

            $list = Invoke-ProcessCapture -FileName "powershell.exe" -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $script:CaptureScript + '" -Action list -ConfigDir "' + $cfg + '"') -Env $env -TimeoutMs 20000
            $listText = $list.StdOut + "`n" + $list.StdErr
            Assert-Equal $list.ExitCode 0 ("list failed: " + $listText)
            Assert-Contains $listText "run=feed1234"
            Assert-Contains $listText "single"
            Assert-Contains $listText $dir.Name

            $status2 = Invoke-ProcessCapture -FileName "powershell.exe" -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "' + $script:CaptureScript + '" -Action status -ConfigDir "' + $cfg + '"') -Env $env -TimeoutMs 20000
            $status2Text = $status2.StdOut + "`n" + $status2.StdErr
            Assert-Contains $status2Text "armed    : no"
            Assert-Contains $status2Text "saved    : 1 incident capture(s)"
        } finally {
            if ($agentPid -gt 0) { try { & taskkill.exe /PID $agentPid /T /F 2>$null | Out-Null } catch { } }
            if ($dumpPid -gt 0) { try { & taskkill.exe /PID $dumpPid /T /F 2>$null | Out-Null } catch { } }
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Invoke-CaptureAgent fails clearly when dumpcap cannot list interfaces or exits at start" {
        $tmp = New-TempDir "cap-agent-fail"
        try {
            $cfg = Join-Path $tmp "config"
            $ctl = Join-Path $tmp "ctl"
            New-Item -ItemType Directory -Path $cfg, $ctl -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $ctl "list-fail.txt"), "Npcap not installed", (New-Object System.Text.UTF8Encoding($false)))
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_DUMPCAP = $fakeExe; OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL = $ctl } -Body {
                $out = Capture-Output { $r = Invoke-CaptureAgent; Write-Output ("RET " + $r) }
                Assert-Contains $out "dumpcap cannot list interfaces"
                Assert-Contains $out "RET False"
                $failed = @(Find-TimelineEvents $TimelineFile "capture.agent_failed")
                Assert-Equal $failed[-1].data.reason "npcap_unavailable"
            }
            Remove-Item -LiteralPath (Join-Path $ctl "list-fail.txt") -Force
            [System.IO.File]::WriteAllText((Join-Path $ctl "start-errors.txt"), "3|fatal fake dumpcap error`n", (New-Object System.Text.UTF8Encoding($false)))
            Invoke-CaptureLib -ConfigDir $cfg -Env @{ OPENCODE_UNLIMITED_DUMPCAP = $fakeExe; OPENCODE_UNLIMITED_FAKE_DUMPCAP_CTL = $ctl } -Body {
                $Interface = "1"
                $Filter = "tcp port 443"
                $out = Capture-Output { $r = Invoke-CaptureAgent; Write-Output ("RET " + $r) }
                Assert-Contains $out "dumpcap stopped at start (exit 3)"
                Assert-Contains $out "fatal fake dumpcap error"
                Assert-Contains $out "RET False"
                $failed = @(Find-TimelineEvents $TimelineFile "capture.agent_failed")
                Assert-Equal $failed[-1].data.reason "dumpcap_exited"
                Assert-Equal ([int]$failed[-1].data.exitCode) 3
                Assert-PathMissing (Join-Path $cfg "unlimited-capture.json")
                Assert-PathMissing (Join-Path $cfg "unlimited-capture.pid")
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }

    Run-Test "Stop-CaptureArm is a safe no-op when nothing is armed" {
        $tmp = New-TempDir "cap-stop"
        try {
            $cfg = Join-Path $tmp "config"
            Invoke-CaptureLib -ConfigDir $cfg -Body {
                $out = Capture-Output { $r = Stop-CaptureArm; Write-Output ("RET " + $r) }
                Assert-Contains $out "capture is not armed"
                Assert-Contains $out "RET True"
            }
        } finally {
            Remove-TempDirSafe $tmp
        }
    }
} finally {
    Remove-TempDirSafe $tmpRoot
}

Complete-TestRun

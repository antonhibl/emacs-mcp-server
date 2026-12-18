[CmdletBinding()]
param(
    [string]$EmacsPath = "",
    [switch]$UnitOnly,
    [switch]$IntegrationOnly,
    [string]$Pattern = ""
)

$ErrorActionPreference = "Stop"

function Resolve-EmacsExecutable {
    param([string]$ExplicitPath)

    if ($ExplicitPath) {
        if (Test-Path -LiteralPath $ExplicitPath) {
            return (Resolve-Path -LiteralPath $ExplicitPath).Path
        }
        throw "Specified Emacs executable not found: $ExplicitPath"
    }

    $cmd = Get-Command emacs -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }

    $searchPatterns = @(
        "C:\Program Files\Emacs\*\bin\emacs.exe",
        "C:\Program Files (x86)\Emacs\*\bin\emacs.exe"
    )
    foreach ($glob in $searchPatterns) {
        $matches = Get-ChildItem -Path $glob -ErrorAction SilentlyContinue | Sort-Object FullName -Descending
        if ($matches -and $matches.Count -gt 0) {
            return $matches[0].FullName
        }
    }

    throw "Could not locate emacs.exe. Pass -EmacsPath or add Emacs to PATH."
}

function Resolve-PythonExecutable {
    foreach ($name in @("python", "python3", "py")) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) {
            return $cmd.Source
        }
    }
    throw "Could not locate Python executable in PATH."
}

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$EmacsExe = Resolve-EmacsExecutable -ExplicitPath $EmacsPath
$IsVerboseMode = $PSBoundParameters.ContainsKey("Verbose") -or ($VerbosePreference -ne "SilentlyContinue")

Write-Host "Repository root : $RepoRoot"
Write-Host "Emacs executable: $EmacsExe"

Push-Location $RepoRoot
try {
    if (-not $IntegrationOnly) {
        Write-Host ""
        Write-Host "=== Running ERT Unit Tests ==="

        $unitFiles = @(
            "test/unit/test-simple.el",
            "test/unit/test-mcp-basic.el",
            "test/unit/test-mcp-server-full.el",
            "test/unit/test-mcp-tools-working.el",
            "test/unit/test-mcp-emacs-tools.el",
            "test/unit/test-mcp-security.el",
            "test/unit/test-mcp-org-helpers.el",
            "test/unit/test-mcp-org-common.el",
            "test/unit/test-mcp-org-get-node.el",
            "test/unit/test-mcp-org-search.el",
            "test/unit/test-mcp-org-agenda.el",
            "test/unit/test-mcp-org-list-templates.el",
            "test/unit/test-mcp-org-list-tags.el",
            "test/unit/test-mcp-org-capture.el",
            "test/unit/test-mcp-org-update-node.el",
            "test/unit/test-mcp-org-refile.el",
            "test/unit/test-mcp-org-archive.el",
            "test/unit/test-mcp-org-clock.el",
            "test/unit/test-mcp-org-roam-search.el",
            "test/unit/test-mcp-org-roam-get-node.el",
            "test/unit/test-mcp-org-roam-capture.el",
            "test/unit/test-mcp-org-registry.el"
        )

        if (Test-Path -LiteralPath (Join-Path $RepoRoot "test\unit\test-mcp-transport-tcp.el")) {
            $unitFiles += "test/unit/test-mcp-transport-tcp.el"
        }

        $emacsArgs = @(
            "--batch",
            "-L", ".",
            "-L", "tools",
            "-L", "test/fixtures",
            "-l", "test/fixtures/bootstrap-elpa.el"
        )

        foreach ($file in $unitFiles) {
            if (Test-Path -LiteralPath (Join-Path $RepoRoot $file)) {
                $emacsArgs += "-l"
                $emacsArgs += $file
            }
        }

        if ($Pattern) {
            $escapedPattern = $Pattern.Replace("\", "\\").Replace('"', '\"')
            $evalForm = "(ert-run-tests-batch-and-exit \`"$escapedPattern\`")"
        } elseif ($IsVerboseMode) {
            $evalForm = "(let ((ert-batch-backtrace-right-margin 80)) (ert-run-tests-batch-and-exit t))"
        } else {
            $evalForm = "(ert-run-tests-batch-and-exit)"
        }

        $emacsArgs += "--eval"
        $emacsArgs += $evalForm

        & $EmacsExe @emacsArgs
        if ($LASTEXITCODE -ne 0) {
            Write-Error "ERT unit tests failed with exit code $LASTEXITCODE"
            exit $LASTEXITCODE
        }

        Write-Host "ERT unit tests passed."
    }

    if (-not $UnitOnly) {
        Write-Host ""
        Write-Host "=== Running TCP Integration Tests ==="

        $PythonExe = Resolve-PythonExecutable
        $TestHost = "127.0.0.1"
        $TestPort = 19999
        $WrapperPath = Join-Path $RepoRoot "mcp-wrapper.py"

        $stdoutLog = [System.IO.Path]::GetTempFileName()
        $stderrLog = [System.IO.Path]::GetTempFileName()
        $roundTripPy = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "mcp-roundtrip-$PID.py")
        $emacsProc = $null

        try {
            $serverEval = "(progn (require 'mcp-server) (mcp-server-start-tcp nil \`"$TestHost\`" $TestPort) (while mcp-server-running (accept-process-output nil 0.2)))"
            $serverArgs = @(
                "--batch",
                "-L", ".",
                "-L", "tools",
                "--eval", "`"$serverEval`""
            )

            $emacsProc = Start-Process -FilePath $EmacsExe -ArgumentList $serverArgs -WorkingDirectory $RepoRoot -PassThru -NoNewWindow -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog

            $ready = $false
            $deadline = (Get-Date).AddSeconds(15)
            while ((Get-Date) -lt $deadline) {
                if ($emacsProc.HasExited) {
                    $errText = Get-Content -LiteralPath $stderrLog -Raw -ErrorAction SilentlyContinue
                    throw "Emacs TCP server exited prematurely (code $($emacsProc.ExitCode)): $errText"
                }

                $tcpClient = New-Object System.Net.Sockets.TcpClient
                try {
                    $asyncResult = $tcpClient.BeginConnect($TestHost, $TestPort, $null, $null)
                    if ($asyncResult.AsyncWaitHandle.WaitOne(200, $false) -and $tcpClient.Connected) {
                        $tcpClient.EndConnect($asyncResult)
                        $ready = $true
                        break
                    }
                } catch {
                    Start-Sleep -Milliseconds 150
                } finally {
                    $tcpClient.Close()
                }
            }

            if (-not $ready) {
                throw "Timed out waiting for Emacs TCP server on ${TestHost}:${TestPort}"
            }

            Write-Host "Emacs TCP server listening on ${TestHost}:${TestPort} (PID $($emacsProc.Id))"

            Write-Host "Running mcp-wrapper.py --test-connection..."
            & $PythonExe $WrapperPath --tcp "${TestHost}:${TestPort}" --test-connection
            if ($LASTEXITCODE -ne 0) {
                throw "mcp-wrapper.py --test-connection failed with exit code $LASTEXITCODE"
            }

            Write-Host "Running stdio JSON-RPC round-trip through mcp-wrapper.py..."
            $roundTripScript = @'
import json
import subprocess
import sys

wrapper_path, host, port = sys.argv[1], sys.argv[2], sys.argv[3]
proc = subprocess.Popen(
    [sys.executable, wrapper_path, "--tcp", f"{host}:{port}"],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)

def send(obj):
    line = (json.dumps(obj) + "\n").encode("utf-8")
    proc.stdin.write(line)
    proc.stdin.flush()

def recv():
    raw = proc.stdout.readline()
    if not raw:
        err = proc.stderr.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Unexpected EOF from mcp-wrapper.py. stderr: {err}")
    return json.loads(raw.decode("utf-8"))

try:
    send({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "ps1-integration-test", "version": "1.0.0"},
        },
    })
    init_resp = recv()
    assert init_resp.get("id") == 1 and "result" in init_resp, f"Bad initialize: {init_resp}"

    send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    tools_resp = recv()
    assert tools_resp.get("id") == 2 and "tools" in tools_resp.get("result", {}), f"Bad tools/list: {tools_resp}"

    send({
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": {
            "name": "eval-elisp",
            "arguments": {"expression": "(+ 2 3)"},
        },
    })
    call_resp = recv()
    assert call_resp.get("id") == 3 and "result" in call_resp, f"Bad tools/call: {call_resp}"
    content = call_resp["result"].get("content", [])
    texts = [c.get("text", "") for c in content if c.get("type") == "text"]
    assert any("5" in t for t in texts), f"Expected '5' in eval-elisp output, got: {texts}"

    print("Stdio JSON-RPC round-trip passed (initialize, tools/list, tools/call (+ 2 3) -> 5)")
finally:
    if proc.stdin:
        try:
            proc.stdin.close()
        except OSError:
            pass
    rc = proc.wait(timeout=5)
    if rc != 0:
        err = proc.stderr.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"mcp-wrapper.py exited with {rc}: {err}")
'@

            [System.IO.File]::WriteAllText($roundTripPy, $roundTripScript, (New-Object System.Text.UTF8Encoding($false)))
            & $PythonExe $roundTripPy $WrapperPath $TestHost $TestPort
            if ($LASTEXITCODE -ne 0) {
                throw "Stdio JSON-RPC round-trip failed with exit code $LASTEXITCODE"
            }

            Write-Host "TCP integration tests passed."
        } finally {
            if ($emacsProc -and -not $emacsProc.HasExited) {
                try {
                    Stop-Process -Id $emacsProc.Id -Force -ErrorAction SilentlyContinue
                } catch {
                }
            }
            Remove-Item -LiteralPath $stdoutLog -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $stderrLog -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $roundTripPy -Force -ErrorAction SilentlyContinue
        }
    }
} finally {
    Pop-Location
}

Write-Host ""
Write-Host "All requested tests completed successfully."
exit 0

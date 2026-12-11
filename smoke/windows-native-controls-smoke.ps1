param(
  [Parameter(Mandatory=$true)][string]$Helper,
  [Parameter(Mandatory=$true)][string]$ExpectedSha256,
  [string]$ReportPath = (Join-Path (Get-Location) 'controls-windows-smoke-results.json')
)
# Runs the exact shipped PE. Uses isolated fixture windows, never real games.
# If an audio endpoint exists, changes volume by one point and restores it.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
$script:sequence = 0
$script:passed = 0
$script:audioAvailable = $false
$script:checks = New-Object System.Collections.Generic.List[string]
$script:worker = $null
$script:lastReply = ''
$originalAudio = $null
$probes = New-Object System.Collections.Generic.List[object]
$root = Join-Path ([IO.Path]::GetTempPath()) ('luma-controls-smoke-' + [Guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($root) | Out-Null

function Assert([bool]$value, [string]$message) { if (-not $value) { throw $message } }
function Passed([string]$name) { $script:passed++; $script:checks.Add($name); Write-Host ('PASS ' + $name) }
function Start-NativeWorker([string]$executable) {
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = [IO.Path]::GetFullPath($executable)
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardInput = $true
  $start.RedirectStandardOutput = $true
  $start.RedirectStandardError = $true
  $utf8 = [Text.UTF8Encoding]::new($false)
  $start.StandardOutputEncoding = $utf8
  $start.StandardErrorEncoding = $utf8
  # Framework Process.Start creates an AutoFlush writer from Console.InputEncoding
  # and can emit its BOM before the first request. Capture an explicit no-BOM
  # encoding for that writer, then restore the harness console immediately.
  $previousInputEncoding = [Console]::InputEncoding
  try {
    [Console]::InputEncoding = $utf8
    if ($null -ne $start.PSObject.Properties['StandardInputEncoding']) { $start.StandardInputEncoding = $utf8 }
    return [Diagnostics.Process]::Start($start)
  }
  finally { [Console]::InputEncoding = $previousInputEncoding }
}
function Report([bool]$success, [string]$failure = '') {
  $value = @{ success = $success; passed = $script:passed; checks = @($script:checks);
    helperSha256 = $ExpectedSha256; helperVersion = '1.2.0'; audioWriteTested = $script:audioAvailable; error = $failure }
  [IO.File]::WriteAllText([IO.Path]::GetFullPath($ReportPath), ($value | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
}
function Ask([string]$operation, [hashtable]$fields = @{}) {
  $script:sequence++
  $request = @{ id = $script:sequence; op = $operation }
  foreach ($key in $fields.Keys) { $request[$key] = $fields[$key] }
  # .NET Framework's redirected StreamWriter may inherit a UTF-8 BOM from
  # Windows PowerShell's console encoding. The protocol is UTF-8 JSON lines,
  # so write exact bytes without that preamble (as the production Node pipe does).
  $json = $request | ConvertTo-Json -Compress
  $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json + "`n")
  $inputStream = $script:worker.StandardInput.BaseStream
  $inputStream.Write($bytes, 0, $bytes.Length)
  $inputStream.Flush()
  $read = $script:worker.StandardOutput.ReadLineAsync()
  if (-not $read.Wait(5000)) { throw ('Native query timeout: ' + $operation) }
  if ($null -eq $read.Result) { throw 'Native helper closed its response stream' }
  $script:lastReply = [string]$read.Result
  $reply = $read.Result | ConvertFrom-Json
  if ($reply.id -ne $script:sequence) {
    $bounded = [string]$read.Result
    if ($bounded.Length -gt 512) { $bounded = $bounded.Substring(0, 512) }
    throw ('Native response ID mismatch for ' + $operation + '; expected ' + $script:sequence + '; reply ' + $bounded)
  }
  return $reply
}
function Call([string]$operation, [hashtable]$fields = @{}) {
  $reply = Ask $operation $fields
  Assert ($reply.ok -eq $true) ('Native operation failed: ' + $operation + ' ' + ($reply | ConvertTo-Json -Compress))
  return $reply.result
}
function Wait-Condition([scriptblock]$condition, [int]$milliseconds = 5000, [string]$label = 'fixture condition') {
  $until = [DateTime]::UtcNow.AddMilliseconds($milliseconds)
  do {
    if (& $condition) { return }
    Start-Sleep -Milliseconds 50
  } while ([DateTime]::UtcNow -lt $until)
  $bounded = [string]$script:lastReply
  if ($bounded.Length -gt 512) { $bounded = $bounded.Substring(0, 512) }
  throw ($label + ' timed out; last native reply: ' + $bounded)
}
function Start-Probe([string]$executable, [string]$signals) {
  [IO.Directory]::CreateDirectory($signals) | Out-Null
  $start = New-Object Diagnostics.ProcessStartInfo
  $start.FileName = $executable
  $start.UseShellExecute = $false
  $start.EnvironmentVariables['LUMA_WINDOW_SMOKE_SIGNALS'] = $signals
  $process = [Diagnostics.Process]::Start($start)
  $probes.Add(@{ process = $process; signals = $signals })
  Wait-Condition { [IO.File]::Exists((Join-Path $signals 'ready')) } -label 'fixture window ready'
  return $process
}
function Signal([string]$directory, [string]$name) {
  $file = Join-Path $directory $name
  [IO.File]::WriteAllText($file, '1')
  # The native focus test can restore the window before the fixture sees our
  # restore command. Await command consumption, so a following hide cannot be
  # undone by an older restore in the same timer tick.
  if ($name -ne 'exit') {
    Wait-Condition { -not [IO.File]::Exists($file) } -label ('fixture completes ' + $name)
  }
}

try {
  Assert ((Get-FileHash -LiteralPath $Helper -Algorithm SHA256).Hash.ToLowerInvariant() -eq $ExpectedSha256.ToLowerInvariant()) 'Exact helper SHA-256 mismatch'
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LumaForegroundSmoke {
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint process);
  public static uint Pid() { uint pid; GetWindowThreadProcessId(GetForegroundWindow(), out pid); return pid; }
}
'@
  $stub = Join-Path $root 'fixture.exe'
  Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Windows.Forms;
public static class LumaWindowFixture {
  [STAThread]
  public static void Main() {
    string signals = Environment.GetEnvironmentVariable("LUMA_WINDOW_SMOKE_SIGNALS");
    Form window = new Form();
    window.Text = "Luma isolated game-window smoke fixture";
    window.Width = 700; window.Height = 420;
    window.ShowInTaskbar = true;
    window.Shown += delegate { File.WriteAllText(Path.Combine(signals, "ready"), "1"); };
    Timer timer = new Timer(); timer.Interval = 50;
    timer.Tick += delegate {
      string file = Path.Combine(signals, "exit");
      if (File.Exists(file)) { window.Close(); return; }
      file = Path.Combine(signals, "minimize");
      if (File.Exists(file)) { window.WindowState = FormWindowState.Minimized; File.Delete(file); }
      file = Path.Combine(signals, "hide");
      if (File.Exists(file)) { window.Hide(); File.Delete(file); }
      file = Path.Combine(signals, "restore");
      if (File.Exists(file)) { window.Show(); window.WindowState = FormWindowState.Normal; File.Delete(file); }
    };
    timer.Start(); Application.Run(window); timer.Dispose(); window.Dispose();
  }
}
'@ -ReferencedAssemblies System.Windows.Forms,System.Drawing -OutputAssembly $stub -OutputType WindowsApplication
  $gameRoot = Join-Path $root 'Steam\steamapps\common\Game'
  [IO.Directory]::CreateDirectory($gameRoot) | Out-Null
  $gameExe = Join-Path $gameRoot 'Game.exe'
  [IO.File]::Copy($stub, $gameExe)
  $steamExe = Join-Path $root 'Steam.exe'
  [IO.File]::Copy($stub, $steamExe)

  $script:worker = Start-NativeWorker $Helper
  $hello = Call 'hello'
  Assert ($hello.version -eq '1.2.0' -and $hello.platform -eq 'windows' -and $hello.arch -eq 'x86_64') 'Unexpected helper identity'
  Passed 'exact PE starts with native controls protocol'

  $invalid = Ask 'volume-set' @{ volume = 101 }
  Assert ($invalid.ok -eq $false -and $invalid.error -eq 'invalid-request') 'Out-of-range volume was accepted'
  $invalid = Ask 'game-window-focus' @{ token = '1234'; sessionId = 'smoke' }
  Assert ($invalid.ok -eq $false -and $invalid.error -eq 'invalid-request') 'Arbitrary HWND/token was accepted'
  Passed 'invalid control arguments are rejected'

  $audio = Ask 'volume-get'
  if ($audio.ok -and $audio.result.available) {
    $originalAudio = $audio.result
    $script:audioAvailable = $true
    $wanted = if ($originalAudio.volume -lt 100) { [int]$originalAudio.volume + 1 } else { 99 }
    $changed = Call 'volume-set' @{ volume = $wanted }
    Assert ($changed.available -and [Math]::Abs($changed.volume - $wanted) -le 1) 'Actual volume did not follow requested setting'
    $muted = Call 'volume-mute' @{ muted = -not [bool]$originalAudio.muted }
    Assert ($muted.muted -eq (-not [bool]$originalAudio.muted)) 'Actual mute state did not change'
    Call 'volume-set' @{ volume = [int]$originalAudio.volume } | Out-Null
    Call 'volume-mute' @{ muted = [bool]$originalAudio.muted } | Out-Null
    $originalAudio = $null
    Passed 'CoreAudio master volume and mute change and restore'
  } else {
    if ($audio.ok) {
      Assert ($audio.result.available -eq $false -and $null -eq $audio.result.volume -and $null -eq $audio.result.muted) 'Unavailable audio was represented as a real volume'
    } else { Assert ($audio.error -eq 'audio-unavailable') 'Unexpected audio failure' }
    Passed 'headless/no-endpoint audio is honestly unavailable (write test skipped)'
  }

  $steamSignals = Join-Path $root 'steam-signals'
  $steam = Start-Probe $steamExe $steamSignals
  $empty = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
  Assert (-not $empty.found -and $empty.reason -eq 'no-window') 'Steam client outside the installation was treated as the game'
  Passed 'Steam client is excluded by validated game-root identity'

  $gameSignals = Join-Path $root 'game-signals'
  $game = Start-Probe $gameExe $gameSignals
  $script:found = $null
  Wait-Condition {
    $script:found = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
    $script:found.found -and $script:found.pid -eq $game.Id
  } -label 'actual game window found'
  Assert ($script:found.token -match '^gw-[a-f0-9]{32}$') 'Missing opaque window capability'
  $wrong = Call 'game-window-focus' @{ token = $script:found.token; sessionId = 'wrong-session' }
  Assert (-not $wrong.focused -and $wrong.reason -eq 'stale-target') 'Window token crossed launch sessions'
  Passed 'real game executable is found and capability is session-bound'

  Signal $gameSignals 'minimize'
  Wait-Condition {
    $script:found = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
    $script:found.found -and $script:found.minimized
  } -label 'minimized game remains found'
  Assert (-not $script:found.visible) 'Minimized window was reported visibly ready'
  $focus = Call 'game-window-focus' @{ token = $script:found.token; sessionId = 'smoke-game' }
  Assert ($focus.focused -eq ([LumaForegroundSmoke]::Pid() -eq [uint32]$game.Id)) 'Focus result differs from actual foreground process'
  $used = Call 'game-window-focus' @{ token = $script:found.token; sessionId = 'smoke-game' }
  Assert (-not $used.focused -and $used.reason -eq 'stale-target') 'Focus capability was reusable'
  Passed 'minimized game remains present and foreground result is actual and single-use'

  Signal $gameSignals 'restore'
  Wait-Condition {
    $script:found = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
    $script:found.found -and $script:found.visible
  } -label 'fixture restored before hidden-window check'
  Signal $gameSignals 'hide'
  Wait-Condition {
    $result = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
    (-not $result.found) -and $result.reason -eq 'target-unavailable'
  } -label 'hidden known game remains unavailable rather than closed'
  Passed 'hidden known game is not mistaken for a closed game'

  Signal $gameSignals 'restore'
  Wait-Condition {
    $script:found = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
    $script:found.found -and $script:found.visible
  } -label 'fixture restored before capability-expiry check'
  $expiredToken = $script:found.token
  Start-Sleep -Milliseconds 5150
  $expired = Call 'game-window-focus' @{ token = $expiredToken; sessionId = 'smoke-game' }
  Assert (-not $expired.focused -and $expired.reason -eq 'stale-target') 'Expired capability was accepted'
  Passed 'window capability expires without foreground activation'

  $again = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'retired-session' }
  Call 'game-window-clear' @{ sessionId = 'retired-session' } | Out-Null
  $retired = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'retired-session' }
  Assert (-not $retired.found -and $retired.reason -eq 'session-cleared') 'Disposed launch session reacquired a capability'
  $retired = Call 'game-window-focus' @{ token = $again.token; sessionId = 'retired-session' }
  Assert (-not $retired.focused) 'Disposed launch session focused a window'
  Passed 'disposed sessions cannot reacquire or use a window capability'

  Signal $gameSignals 'exit'
  Assert ($game.WaitForExit(5000)) 'Game fixture did not close'
  $empty = Call 'game-window-find' @{ path = $gameRoot; sessionId = 'smoke-game' }
  Assert (-not $empty.found -and $empty.reason -eq 'no-window') 'Closed game was not reported as a successful empty scan'
  Passed 'actual destroyed game window produces negative closure evidence'

  Write-Host ((@{ passed = $script:passed; helperSha256 = $ExpectedSha256; helperVersion = $hello.version; audioWriteTested = $script:audioAvailable } | ConvertTo-Json -Compress))
  Report $true
}
catch {
  $message = [string]$_.Exception.Message
  if ($message.Length -gt 1024) { $message = $message.Substring(0, 1024) }
  try { Report $false $message } catch {}
  throw
}
finally {
  if ($null -ne $originalAudio -and $null -ne $script:worker -and -not $script:worker.HasExited) {
    try { Call 'volume-set' @{ volume = [int]$originalAudio.volume } | Out-Null; Call 'volume-mute' @{ muted = [bool]$originalAudio.muted } | Out-Null } catch {}
  }
  foreach ($probe in $probes) {
    try {
      Signal $probe.signals 'exit'
      if (-not $probe.process.WaitForExit(3000)) { $probe.process.Kill(); $probe.process.WaitForExit() }
      $probe.process.Dispose()
    } catch {}
  }
  if ($null -ne $script:worker) {
    try { $script:worker.StandardInput.Close(); if (-not $script:worker.WaitForExit(3000)) { $script:worker.Kill(); $script:worker.WaitForExit() }; $script:worker.Dispose() } catch {}
  }
  try { [IO.Directory]::Delete($root, $true) } catch {}
}

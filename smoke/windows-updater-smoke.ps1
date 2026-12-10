param(
  [Parameter(Mandatory = $true)][string]$HelperPath,
  [Parameter(Mandatory = $true)][ValidatePattern('^[a-fA-F0-9]{64}$')][string]$ExpectedSha256,
  [string]$ReportPath = (Join-Path (Get-Location) 'updater-windows-smoke-results.json')
)
# Disposable Windows integration test. Only the specified updater helper and a
# tiny test parent compiled below execute. No Luma application archive executes.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2
if ($env:OS -ne 'Windows_NT') { throw 'This smoke test requires genuine Windows.' }
$helper = [IO.Path]::GetFullPath($HelperPath)
if (-not [IO.File]::Exists($helper)) { throw 'Native helper is missing.' }
$actualSha256 = (Get-FileHash -LiteralPath $helper -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualSha256 -ne $ExpectedSha256.ToLowerInvariant()) { throw 'Native helper SHA256 does not match the expected release bytes.' }
$root = Join-Path ([IO.Path]::GetTempPath()) ('Luma updater smoke ' + [Guid]::NewGuid().ToString())
[void][IO.Directory]::CreateDirectory($root)
$probeExe = Join-Path $root 'LumaUpdaterProbe.exe'
$original = [Text.Encoding]::UTF8.GetBytes(('Original disposable archive bytes.' * 8))
$updated = [Text.Encoding]::UTF8.GetBytes(('Updated disposable archive bytes.' * 11))
$results = New-Object 'Collections.Generic.List[object]'

$probeSource = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;
public static class LumaUpdaterSmokeParent {
  public static int Main(string[] args) {
    string folder = AppDomain.CurrentDomain.BaseDirectory;
    if (args.Length == 1 && args[0] == "--parent") {
      File.WriteAllText(Path.Combine(folder, "parent.ready"), Process.GetCurrentProcess().Id.ToString());
      DateTime end = DateTime.UtcNow.AddMinutes(3);
      while (!File.Exists(Path.Combine(folder, "parent-exit")) && DateTime.UtcNow < end) Thread.Sleep(20);
      return 0;
    }
    string marker = Path.Combine(folder, "restart.marker");
    string lockState = "free";
    try {
      using (FileStream held = new FileStream(Path.Combine(folder, "resources", ".luma-update.lock"),
          FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None)) {}
    } catch { lockState = "busy"; }
    File.WriteAllLines(marker, new string[] {
      "args=" + args.Length.ToString(),
      "cwd=" + Environment.CurrentDirectory,
      "exe=" + Assembly.GetExecutingAssembly().Location,
      "lock=" + lockState
    }, new UTF8Encoding(false));
    return lockState == "free" ? 0 : 5;
  }
}
'@
Add-Type -TypeDefinition $probeSource -Language CSharp -OutputType ConsoleApplication -OutputAssembly $probeExe

function Assert-True([bool]$condition, [string]$message) {
  if (-not $condition) { throw $message }
}
function Write-Text([string]$path, [string]$text) {
  [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
}
function Get-Sha([string]$path) {
  return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Same-Path([string]$left, [string]$right) {
  $left = [IO.Path]::GetFullPath($left)
  $right = [IO.Path]::GetFullPath($right)
  if ($left.StartsWith('\\?\')) { $left = $left.Substring(4) }
  if ($right.StartsWith('\\?\')) { $right = $right.Substring(4) }
  return [string]::Equals($left, $right, [StringComparison]::OrdinalIgnoreCase)
}
function Same-Bytes([string]$path, [byte[]]$expected) {
  if (-not [IO.File]::Exists($path)) { return $false }
  $bytes = [IO.File]::ReadAllBytes($path)
  if ($bytes.Length -ne $expected.Length) { return $false }
  for ($i = 0; $i -lt $bytes.Length; $i++) { if ($bytes[$i] -ne $expected[$i]) { return $false } }
  return $true
}
function Read-Reply([object]$f, [string]$name) {
  $file = Join-Path $f.JobDir $name
  if (-not [IO.File]::Exists($file)) { return $null }
  try { return ([IO.File]::ReadAllText($file) | ConvertFrom-Json) }
  catch { return $null }
}
function Start-Probe([string]$exe, [string]$folder) {
  $info = New-Object Diagnostics.ProcessStartInfo
  $info.FileName = $exe
  $info.Arguments = '--parent'
  $info.WorkingDirectory = $folder
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  return [Diagnostics.Process]::Start($info)
}
function New-Fixture {
  $token = [Guid]::NewGuid().ToString()
  $folder = Join-Path $root $token
  $appDir = Join-Path $folder ('Luma portable ' + [char]0x00FC)
  $resources = Join-Path $appDir 'resources'
  $base = Join-Path $folder 'user data\luma-updates'
  $jobDir = Join-Path (Join-Path $base 'jobs') $token
  $stageDir = Join-Path (Join-Path $base 'staged') ([Guid]::NewGuid().ToString())
  foreach ($directory in @($resources, $jobDir, $stageDir)) { [void][IO.Directory]::CreateDirectory($directory) }
  $exe = Join-Path $appDir 'Luma TV probe.exe'
  [IO.File]::Copy($probeExe, $exe)
  $target = Join-Path $resources 'app.asar'
  $stage = Join-Path $stageDir 'app.asar'
  [IO.File]::WriteAllBytes($target, $original)
  [IO.File]::WriteAllBytes($stage, $updated)
  $parent = Start-Probe $exe $appDir
  $deadline = [DateTime]::UtcNow.AddSeconds(8)
  while (-not [IO.File]::Exists((Join-Path $appDir 'parent.ready'))) {
    if ($parent.HasExited -or [DateTime]::UtcNow -gt $deadline) { throw 'Disposable parent did not start.' }
    Start-Sleep -Milliseconds 25
  }
  $job = @{
    format = 1; appId = 'luma-tv'; token = $token; pid = $parent.Id
    exePath = $exe; targetPath = $target; stagedAsar = $stage
    originalSha256 = (Get-Sha $target); sha256 = (Get-Sha $stage)
    size = $updated.Length; version = '1.2.1'
  }
  return [PSCustomObject]@{
    Token = $token; Folder = $folder; AppDir = $appDir; Resources = $resources
    Exe = $exe; Target = $target; Stage = $stage; JobDir = $jobDir
    JobFile = (Join-Path $jobDir 'job.json'); Job = $job
    Replacement = (Join-Path $resources ('.luma-update-' + $token + '.new'))
    Backup = (Join-Path $resources ('.luma-backup-' + $token + '.asar'))
    Marker = (Join-Path $appDir 'restart.marker')
    Parent = $parent; Worker = $null; HeldLock = $null
  }
}
function Start-Worker([object]$f) {
  Write-Text $f.JobFile ($f.Job | ConvertTo-Json -Depth 8 -Compress)
  $info = New-Object Diagnostics.ProcessStartInfo
  $info.FileName = $helper
  # Windows paths cannot contain quotes; no shell interprets this argument.
  $info.Arguments = '--apply-update "' + $f.JobFile + '"'
  $info.WorkingDirectory = $f.Folder
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardOutput = $true
  $info.RedirectStandardError = $true
  $f.Worker = [Diagnostics.Process]::Start($info)
}
function Wait-Ready([object]$f) {
  $deadline = [DateTime]::UtcNow.AddSeconds(12)
  while ([DateTime]::UtcNow -lt $deadline) {
    $reply = Read-Reply $f 'ready.json'
    if ($null -ne $reply) {
      Assert-True ($reply.token -eq $f.Token) 'Ready token mismatch.'
      Assert-True ($reply.status -eq 'ready') ('Preflight failed: ' + ($reply | ConvertTo-Json -Compress -Depth 6))
      return
    }
    if ($f.Worker.HasExited) { throw ('Worker exited before ready: ' + $f.Worker.StandardError.ReadToEnd()) }
    Start-Sleep -Milliseconds 25
  }
  throw 'Worker did not become ready in12 seconds.'
}
function Finish-Worker([object]$f) {
  Assert-True ($f.Worker.WaitForExit(12000)) 'Worker did not finish in12 seconds.'
  $reply = Read-Reply $f 'result.json'
  Assert-True ($null -ne $reply) ('Missing final result: ' + $f.Worker.StandardError.ReadToEnd())
  Assert-True ($reply.token -eq $f.Token) 'Result token mismatch.'
  return $reply
}
function Assert-Error([object]$f, [string[]]$codes) {
  $reply = Finish-Worker $f
  Assert-True ($reply.status -eq 'error') ('Expected error result: ' + ($reply | ConvertTo-Json -Compress -Depth 6))
  Assert-True ($codes -contains $reply.code) ('Unexpected error code: ' + ($reply | ConvertTo-Json -Compress -Depth 6))
  Assert-True ($null -ne $reply.details) 'Native error did not include bounded diagnostic details.'
  Assert-True (-not [string]::IsNullOrWhiteSpace([string]$reply.details.phase)) 'Missing diagnostic phase.'
  Assert-True (-not [string]::IsNullOrWhiteSpace([string]$reply.details.reason)) 'Missing diagnostic reason.'
}
function Commit([object]$f) { Write-Text (Join-Path $f.JobDir 'commit') $f.Token }
function Exit-Parent([object]$f) {
  if (-not $f.Parent.HasExited) {
    Write-Text (Join-Path $f.AppDir 'parent-exit') 'exit'
    Assert-True ($f.Parent.WaitForExit(5000)) 'Disposable parent did not exit naturally.'
  }
}
function Assert-Restart([object]$f) {
  $deadline = [DateTime]::UtcNow.AddSeconds(5)
  $lines = @()
  while ([DateTime]::UtcNow -lt $deadline) {
    try { if ([IO.File]::Exists($f.Marker)) { $lines = [IO.File]::ReadAllLines($f.Marker) } } catch {}
    if ($lines.Length -eq 4) { break }
    Start-Sleep -Milliseconds 25
  }
  Assert-True ([IO.File]::Exists($f.Marker)) 'Expected exact executable restart did not occur.'
  Assert-True ($lines.Length -eq 4) 'Restart probe marker is incomplete.'
  Assert-True ($lines[0] -eq 'args=0') 'Restart unexpectedly passed arguments.'
  Assert-True ($lines[1].StartsWith('cwd=') -and (Same-Path $lines[1].Substring(4) $f.AppDir)) 'Restart used incorrect working directory.'
  Assert-True ($lines[2].StartsWith('exe=') -and (Same-Path $lines[2].Substring(4) $f.Exe)) 'Restart used incorrect executable.'
  Assert-True ($lines[3] -eq 'lock=free') 'Updater held the installation lock during restart.'
}
function Assert-Clean([object]$f) {
  Assert-True (-not [IO.File]::Exists($f.Replacement)) 'Prepared replacement was left behind.'
}
function Assert-NoRestart([object]$f) {
  # A mistakenly launched probe may write its marker just after the helper exits.
  Start-Sleep -Milliseconds 350
  Assert-True (-not [IO.File]::Exists($f.Marker)) 'An install-on-exit transaction unexpectedly reopened the application.'
  $released = [IO.File]::Open((Join-Path $f.Resources '.luma-update.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
  $released.Dispose()
}
function Remove-Fixture([object]$f) {
  if ($null -ne $f.HeldLock) { $f.HeldLock.Dispose(); $f.HeldLock = $null }
  Write-Text (Join-Path $f.JobDir 'cancel') 'cancel'
  Write-Text (Join-Path $f.AppDir 'parent-exit') 'exit'
  foreach ($process in @($f.Worker, $f.Parent)) {
    if ($null -eq $process) { continue }
    try { if (-not $process.HasExited -and -not $process.WaitForExit(3000)) { $process.Kill(); [void]$process.WaitForExit(3000) } } catch {}
    $process.Dispose()
  }
  for ($attempt = 0; $attempt -lt 8; $attempt++) {
    try { Remove-Item -LiteralPath $f.Folder -Recurse -Force; return } catch { Start-Sleep -Milliseconds 100 }
  }
}
function Run-Case([string]$name, [scriptblock]$body) {
  $f = $null
  $watch = [Diagnostics.Stopwatch]::StartNew()
  try {
    $f = New-Fixture
    & $body $f
    $results.Add([PSCustomObject]@{ name = $name; status = 'passed'; durationMs = $watch.ElapsedMilliseconds })
    Write-Host ('PASS ' + $name)
  } catch {
    $result = if ($null -ne $f) { Read-Reply $f 'result.json' } else { $null }
    $ready = if ($null -ne $f) { Read-Reply $f 'ready.json' } else { $null }
    $results.Add([PSCustomObject]@{ name = $name; status = 'failed'; durationMs = $watch.ElapsedMilliseconds; message = $_.Exception.Message; result = $result; ready = $ready })
    Write-Host ('FAIL ' + $name + ': ' + $_.Exception.Message)
  } finally { if ($null -ne $f) { Remove-Fixture $f } }
}

try {
  Run-Case 'ready before parent exit; exact replacement, backup, unlocked restart' {
    param($f)
    Start-Worker $f; Wait-Ready $f
    Assert-True (Same-Bytes $f.Target $original) 'Ready changed the live archive.'
    Assert-True (Same-Bytes $f.Replacement $updated) 'Prepared bytes differ.'
    Assert-True (-not [IO.File]::Exists($f.Backup)) 'Ready created premature backup.'
    Commit $f; Start-Sleep -Milliseconds 250
    Assert-True (-not $f.Parent.HasExited) 'Updater terminated parent.'
    Assert-True (Same-Bytes $f.Target $original) 'Archive changed before parent exit.'
    Exit-Parent $f
    $reply = Finish-Worker $f
    Assert-True ($reply.status -eq 'installed') ('Install failed: ' + ($reply | ConvertTo-Json -Compress -Depth 6))
    Assert-True (Same-Bytes $f.Target $updated) 'Updated bytes were not installed.'
    Assert-True (Same-Bytes $f.Backup $original) 'Original backup differs.'
    Assert-Restart $f; Assert-Clean $f
  }
  Run-Case 'cancel after ready preserves archive and live parent' {
    param($f)
    Start-Worker $f; Wait-Ready $f
    Write-Text (Join-Path $f.JobDir 'cancel') 'cancel'
    Assert-Error $f @('cancelled')
    Assert-True (Same-Bytes $f.Target $original) 'Cancellation changed original.'
    Assert-True (-not $f.Parent.HasExited) 'Cancellation terminated parent.'
    Assert-True (-not [IO.File]::Exists($f.Marker)) 'Cancellation restarted a live parent.'
    Assert-Clean $f
  }
  Run-Case 'restart false installs after natural parent exit without reopening' {
    param($f)
    $f.Job.restart = $false
    Start-Worker $f; Wait-Ready $f
    Assert-True (Same-Bytes $f.Target $original) 'No-restart preflight changed the live archive.'
    Commit $f; Start-Sleep -Milliseconds 250
    Assert-True (-not $f.Parent.HasExited) 'No-restart updater terminated its parent.'
    Assert-True (Same-Bytes $f.Target $original) 'No-restart archive changed before parent exit.'
    Exit-Parent $f
    $reply = Finish-Worker $f
    Assert-True ($reply.status -eq 'installed') ('No-restart install failed: ' + ($reply | ConvertTo-Json -Compress -Depth 6))
    Assert-True (Same-Bytes $f.Target $updated) 'No-restart updated bytes were not installed.'
    Assert-True (Same-Bytes $f.Backup $original) 'No-restart original backup differs.'
    Assert-NoRestart $f; Assert-Clean $f
  }
  Run-Case 'restart false preserves original after real replacement denial without recovery restart' {
    param($f)
    $f.Job.restart = $false
    Start-Worker $f; Wait-Ready $f
    # Permit native hash reads, but deny the DELETE sharing ReplaceFile requires.
    # This exercises the real replacement/recovery path rather than a preflight error.
    $f.HeldLock = [IO.File]::Open($f.Target, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    Commit $f; Exit-Parent $f
    Assert-Error $f @('replacement-failed')
    $reply = Read-Reply $f 'result.json'
    Assert-True ($reply.details.phase -eq 'replace') 'Replacement denial did not reach the replacement phase.'
    Assert-True ($reply.details.reason -eq 'replace-failed') 'Replacement denial had an unexpected reason.'
    Assert-True (Same-Bytes $f.Target $original) 'Failed no-restart replacement did not preserve verified original bytes.'
    $f.HeldLock.Dispose(); $f.HeldLock = $null
    Assert-NoRestart $f; Assert-Clean $f
  }
  Run-Case 'corrupted staged payload fails before ready' {
    param($f)
    [IO.File]::AppendAllText($f.Stage, 'corrupted')
    Start-Worker $f; Assert-Error $f @('checksum-mismatch')
    Assert-True (Same-Bytes $f.Target $original) 'Corrupted stage changed original.'
    Assert-True (-not $f.Parent.HasExited) 'Corrupted stage changed parent lifecycle.'
    Assert-Clean $f
  }
  Run-Case 'changed target fails before ready without overwriting it' {
    param($f)
    [IO.File]::AppendAllText($f.Target, 'external change')
    $changedHash = Get-Sha $f.Target
    Start-Worker $f; Assert-Error $f @('install-changed')
    Assert-True ((Get-Sha $f.Target) -eq $changedHash) 'Worker overwrote external target change.'
    Assert-True (-not $f.Parent.HasExited) 'Changed target stopped parent.'
    Assert-Clean $f
  }
  Run-Case 'busy Windows file lock prevents preparation' {
    param($f)
    $f.HeldLock = [IO.File]::Open((Join-Path $f.Resources '.luma-update.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    Start-Worker $f; Assert-Error $f @('write-protected', 'busy')
    Assert-True (Same-Bytes $f.Target $original) 'Busy lock allowed archive modification.'
    Assert-True (-not $f.Parent.HasExited) 'Busy lock stopped parent.'
    Assert-Clean $f
  }
  Run-Case 'exact executable identity is required' {
    param($f)
    $other = Join-Path $f.AppDir 'Different parent.exe'
    [IO.File]::Copy($f.Exe, $other)
    $f.Job.exePath = $other
    Start-Worker $f; Assert-Error $f @('helper-start-failed')
    Assert-True (Same-Bytes $f.Target $original) 'Wrong parent identity changed archive.'
    Assert-True (-not $f.Parent.HasExited) 'Wrong parent identity stopped actual parent.'
    Assert-Clean $f
  }
  Run-Case 'post-ready prepared-byte corruption is rejected' {
    param($f)
    Start-Worker $f; Wait-Ready $f
    [IO.File]::AppendAllText($f.Replacement, 'post-ready corruption')
    Commit $f; Exit-Parent $f
    Assert-Error $f @('checksum-mismatch')
    Assert-True (Same-Bytes $f.Target $original) 'Corrupted prepared copy was installed.'
    Assert-Restart $f; Assert-Clean $f
  }
  Run-Case 'post-ready target change is preserved' {
    param($f)
    Start-Worker $f; Wait-Ready $f
    [IO.File]::AppendAllText($f.Target, 'post-ready external change')
    $changedHash = Get-Sha $f.Target
    Commit $f; Exit-Parent $f
    Assert-Error $f @('install-changed')
    Assert-True ((Get-Sha $f.Target) -eq $changedHash) 'Worker overwrote post-ready external change.'
    Assert-True (-not [IO.File]::Exists($f.Marker)) 'Worker restarted an externally changed archive.'
    Assert-Clean $f
  }
  Run-Case 'restart failure rolls back actual replacement and updates result' {
    param($f)
    Start-Worker $f; Wait-Ready $f
    Exit-Parent $f
    [IO.File]::Move($f.Exe, ($f.Exe + '.disabled'))
    Commit $f
    Assert-Error $f @('restart-failed', 'replacement-failed')
    Assert-True (Same-Bytes $f.Target $original) 'Restart failure did not roll back original bytes.'
    Assert-True (-not [IO.File]::Exists($f.Marker)) 'Missing executable was somehow restarted.'
    Assert-Clean $f
  }
} finally {
  $report = [PSCustomObject]@{
    helperSha256 = $actualSha256; platform = 'Windows'; powershell = $PSVersionTable.PSVersion.ToString()
    timeUtc = [DateTime]::UtcNow.ToString('o'); cases = @($results.ToArray())
    passed = @($results | Where-Object { $_.status -eq 'passed' }).Count
    failed = @($results | Where-Object { $_.status -eq 'failed' }).Count
  }
  Write-Text ([IO.Path]::GetFullPath($ReportPath)) ($report | ConvertTo-Json -Depth 12)
  try { Remove-Item -LiteralPath $root -Recurse -Force } catch {}
}
Write-Host ('Windows native updater smoke: ' + $report.passed + '/' + $results.Count + ' passed; SHA256 ' + $actualSha256)
if ($report.failed -ne 0) { exit 1 }
exit 0

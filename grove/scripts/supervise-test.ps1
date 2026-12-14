# Grove vault on Windows: supervision and socket access, on top of the smoke
# test (run grove/scripts/smoke-test.sh with a work directory first; this
# reuses its initialised, sealed vault).
#
#   pwsh grove/scripts/supervise-test.ps1 -Bao <bao.exe> -VaultDir <work dir>\vault
#
# 1. Supervision: the bridge keeps bao in a Job Object with
#    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, so when the bridge dies (its handle
#    to the job closes) Windows stops bao. Here a child PowerShell stands in
#    for the bridge; it is killed, and bao must be gone.
# 2. Socket access: another local user must not be able to connect to the
#    vault's AF_UNIX socket, whose ACL (inherited from the vault directory)
#    allows only the bridge's user. Needs an administrator (GitHub's
#    runners are); without one this part reports INCONCLUSIVE.
param(
  [Parameter(Mandatory)] [string] $Bao,
  [Parameter(Mandatory)] [string] $VaultDir
)
$ErrorActionPreference = 'Stop'
$Bao = (Resolve-Path $Bao).Path
$VaultDir = (Resolve-Path $VaultDir).Path
$Config = Join-Path $VaultDir 'grove.hcl'
$Sock = Join-Path $VaultDir 'bao.sock'
$Addr = 'unix://' + ($Sock -replace '\\', '/')

function Fail($msg) { Write-Host "FAIL: $msg"; exit 1 }
function Step($msg) { Write-Host "== $msg" }
function BaoProcs { Get-CimInstance Win32_Process -Filter "Name = '$(Split-Path $Bao -Leaf)'" | Where-Object { $_.CommandLine -like "*$Config*" } }
function WaitSocket {
  for ($i = 0; $i -lt 100; $i++) { if (Test-Path -LiteralPath $Sock) { return }; Start-Sleep -Milliseconds 100 }
  Fail "the vault did not open its socket"
}

if (BaoProcs) { Fail "a vault server is already running" }
Remove-Item -LiteralPath $Sock -ErrorAction SilentlyContinue

Step "supervision: bao in a kill-on-close Job Object stops when the bridge dies"
$bridge = @'
param($Bao, $Config, $PidFile, $Log)
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class GroveJob {
  [StructLayout(LayoutKind.Sequential)] public struct Basic {
    public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
    public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
    public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass; }
  [StructLayout(LayoutKind.Sequential)] public struct Io { public ulong a, b, c, d, e, f; }
  [StructLayout(LayoutKind.Sequential)] public struct Extended {
    public Basic BasicLimitInformation; public Io IoInfo; public UIntPtr ProcessMemoryLimit;
    public UIntPtr JobMemoryLimit; public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed; }
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  public static extern IntPtr CreateJobObject(IntPtr attrs, string name);
  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref Extended info, uint length);
  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
  public static IntPtr KillOnClose() {
    IntPtr job = CreateJobObject(IntPtr.Zero, null);
    if (job == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
    Extended info = new Extended();
    info.BasicLimitInformation.LimitFlags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if (!SetInformationJobObject(job, 9, ref info, (uint)Marshal.SizeOf(typeof(Extended))))
      throw new System.ComponentModel.Win32Exception();
    return job;
  }
}
"@
$job = [GroveJob]::KillOnClose()
$p = Start-Process -FilePath $Bao -ArgumentList @('server', "-config=$Config") -PassThru -NoNewWindow -RedirectStandardOutput $Log -RedirectStandardError "$Log.err"
if (-not [GroveJob]::AssignProcessToJobObject($job, $p.Handle)) { throw (New-Object System.ComponentModel.Win32Exception) }
Set-Content -LiteralPath $PidFile -Value $p.Id
Start-Sleep -Seconds 600
'@
$bridgeScript = Join-Path $VaultDir 'bridge-standin.ps1'
$pidFile = Join-Path $VaultDir 'bao.pid'
Set-Content -LiteralPath $bridgeScript -Value $bridge
Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
$parent = Start-Process -FilePath (Get-Process -Id $PID).Path -PassThru -NoNewWindow -ArgumentList @(
  '-NoProfile', '-NonInteractive', '-File', $bridgeScript, $Bao, $Config, $pidFile, (Join-Path $VaultDir 'supervised.log'))
for ($i = 0; $i -lt 100 -and -not (Test-Path -LiteralPath $pidFile); $i++) { Start-Sleep -Milliseconds 100 }
if (-not (Test-Path -LiteralPath $pidFile)) { Fail "the stand-in bridge did not start bao" }
$baoPid = [int](Get-Content -LiteralPath $pidFile)
WaitSocket
if (-not (Get-Process -Id $baoPid -ErrorAction SilentlyContinue)) { Fail "bao is not running under the stand-in bridge" }
Stop-Process -Id $parent.Id -Force
$gone = $false
for ($i = 0; $i -lt 50; $i++) {
  if (-not (Get-Process -Id $baoPid -ErrorAction SilentlyContinue)) { $gone = $true; break }
  Start-Sleep -Milliseconds 100
}
if (-not $gone) { Stop-Process -Id $baoPid -Force; Fail "bao outlived the bridge's job" }
Write-Host "   bao stopped with the bridge"

Step "restart: after being killed the vault starts again, sealed"
Remove-Item -LiteralPath $Sock -ErrorAction SilentlyContinue
$env:BAO_ADDR = $Addr
$server = Start-Process -FilePath $Bao -ArgumentList @('server', "-config=$Config") -PassThru -NoNewWindow `
  -RedirectStandardOutput (Join-Path $VaultDir 'restart.log') -RedirectStandardError (Join-Path $VaultDir 'restart.err')
try {
  WaitSocket
  $sealed = $null
  for ($i = 0; $i -lt 50; $i++) {
    $out = & $Bao status -format=json 2>$null
    if ($LASTEXITCODE -ne 1) { $sealed = ($out | ConvertFrom-Json).sealed; break }
    Start-Sleep -Milliseconds 100
  }
  if ($sealed -ne $true) { Fail "not sealed after the restart (status exit $LASTEXITCODE)" }

  Step "socket: another local user cannot connect"
  $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
  if (-not $isAdmin) { Write-Host "INCONCLUSIVE: not an administrator, so no second user to test with"; exit 0 }
  $name = 'grovevaulttest'
  $pass = 'Gv1!' + [guid]::NewGuid().ToString('N').Substring(0, 16)
  $secure = ConvertTo-SecureString $pass -AsPlainText -Force
  New-LocalUser -Name $name -Password $secure -AccountNeverExpires | Out-Null
  try {
    # The second user runs a copy of bao from a folder it can read and write.
    $pub = Join-Path $env:PUBLIC 'grove-vault-test'
    New-Item -ItemType Directory -Force -Path $pub | Out-Null
    Copy-Item -LiteralPath $Bao -Destination (Join-Path $pub 'bao.exe') -Force
    $probe = Join-Path $pub 'probe.cmd'
    Set-Content -LiteralPath $probe -Value "@set BAO_ADDR=$Addr`r`n@`"$pub\bao.exe`" status > `"$pub\out.txt`" 2>&1`r`n@echo %ERRORLEVEL% > `"$pub\code.txt`""
    icacls $pub /grant "${name}:(OI)(CI)M" | Out-Null
    $cred = New-Object System.Management.Automation.PSCredential(".\$name", $secure)
    try {
      Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList @('/c', $probe) -Credential $cred `
        -WorkingDirectory $pub -Wait -WindowStyle Hidden
    } catch {
      Write-Host "INCONCLUSIVE: could not run a process as a second user here ($($_.Exception.Message))"; exit 0
    }
    if (-not (Test-Path (Join-Path $pub 'code.txt'))) { Write-Host "INCONCLUSIVE: the second user's probe did not run"; exit 0 }
    $code = [int]((Get-Content (Join-Path $pub 'code.txt')) -join '').Trim()
    $said = (Get-Content (Join-Path $pub 'out.txt') -ErrorAction SilentlyContinue) -join ' '
    # bao status: 0 unsealed, 2 sealed (both mean it connected), 1 error.
    if ($code -ne 1) { Fail "a second user connected to the vault socket (status exit $code)" }
    if ($said -notmatch 'denied|refused|forbidden|dial') { Fail "the second user's probe failed for another reason: $said" }
    Write-Host "   refused: $($said.Trim().Substring(0, [Math]::Min(160, $said.Trim().Length)))"
  } finally {
    Remove-LocalUser -Name $name -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force -LiteralPath (Join-Path $env:PUBLIC 'grove-vault-test') -ErrorAction SilentlyContinue
  }
} finally {
  Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue
}
Write-Host "OK: Grove vault Windows supervision test passed"

<#
.SYNOPSIS
  Fetches the VDS's nightly encrypted backups to this PC and checks every file (step 8).

.DESCRIPTION
  Signs in with the read-only backup key (vds_backup) and copies every night this PC does not have yet into
  <Destination>\<YYYY-MM-DD_HHMM>\. A night counts only after every file matches its SHA256SUMS and is an
  age-encrypted file; one that fails waits in <Destination>\.incoming and is tried again next time.

  The files stay encrypted. Fetching and checking them never needs your backup key; only restore-drill.ps1 and a
  real restore do. Nothing on the server is ever deleted (the backup login cannot). On this PC the nights older
  than -KeepDays are removed, because the backups hold personal data (the shops promise at most 30 days).

  With -Install it also registers itself in Task Scheduler: every day at 07:00 and at every logon, so it catches
  up after the PC was off. Everything it does is added to <Destination>\pull.log.

.EXAMPLE
  G:\STARVEX\Projects\Server\pc\pull-backups.ps1 -Install
.EXAMPLE
  G:\STARVEX\Projects\Server\pc\pull-backups.ps1
#>
param(
  [string]$Destination = 'G:\STARVEX\Backups\VDS',
  [ValidateRange(7, 365)][int]$KeepDays = 30,
  [switch]$Install,
  [string]$Server = '102.68.98.247',
  [int]$Port = 22,
  [string]$Key = '',
  [string]$KnownHosts = ''
)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Key) { $Key = Join-Path $env:USERPROFILE '.ssh\vds_backup' }
if (-not $KnownHosts) { $KnownHosts = Join-Path $here 'known_hosts' }
$TaskName = 'STARVEX VDS backup pull'
$NightRe = '^\d{4}-\d{2}-\d{2}_\d{4}$'
$AgeHeader = 'age-encryption.org/v1'

function Write-Log([string]$Text, [string]$Color = 'Gray') {
  Write-Host $Text -ForegroundColor $Color
  try { Add-Content -LiteralPath (Join-Path $Destination 'pull.log') -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Text) -Encoding ASCII } catch { }
}

# The UTC time a night folder's name stands for.
function Get-NightTime([string]$Name) {
  [datetime]::ParseExact($Name, 'yyyy-MM-dd_HHmm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
}

# Runs sftp with a batch of commands as the backup-pull login; returns exit code and output.
function Invoke-Sftp([string[]]$Commands, [string]$WorkDir) {
  $batch = [IO.Path]::GetTempFileName(); $out = [IO.Path]::GetTempFileName(); $err = [IO.Path]::GetTempFileName()
  try {
    [IO.File]::WriteAllText($batch, (($Commands -join "`n") + "`n"), [Text.Encoding]::ASCII)
    $argLine = ('-b "{0}" -o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile={1}" ' +
                '-i "{2}" -o IdentitiesOnly=yes -P {3} backup-pull@{4}') -f $batch, ($KnownHosts -replace '\\', '/'), $Key, $Port, $Server
    $p = Start-Process -FilePath $script:Sftp -ArgumentList $argLine -WorkingDirectory $WorkDir -NoNewWindow -Wait -PassThru `
                       -RedirectStandardOutput $out -RedirectStandardError $err
    return [pscustomobject]@{ Exit = $p.ExitCode; Out = [IO.File]::ReadAllText($out); Err = [IO.File]::ReadAllText($err) }
  } finally { Remove-Item -LiteralPath $batch, $out, $err -ErrorAction SilentlyContinue }
}

# Checks one night folder: SHA256SUMS lists every .age file, every hash matches, every file is age-encrypted.
# Returns '' when good, otherwise what is wrong.
function Test-Night([string]$Folder) {
  $sums = Join-Path $Folder 'SHA256SUMS'
  if (-not (Test-Path -LiteralPath $sums)) { return 'SHA256SUMS is missing' }
  if (-not (Test-Path -LiteralPath (Join-Path $Folder 'MANIFEST.txt'))) { return 'MANIFEST.txt is missing' }
  $listed = @{}
  foreach ($line in [IO.File]::ReadAllLines($sums)) {
    if ($line -notmatch '^([0-9a-f]{64}) [ *](.+)$') { if ($line.Trim()) { return "SHA256SUMS has an unreadable line: $line" } else { continue } }
    $listed[$Matches[2]] = $Matches[1]
  }
  if ($listed.Count -eq 0) { return 'SHA256SUMS lists no files' }
  foreach ($f in Get-ChildItem -LiteralPath $Folder -Filter '*.age' -File) {
    if (-not $listed.ContainsKey($f.Name)) { return "$($f.Name) is not in SHA256SUMS" }
  }
  foreach ($name in $listed.Keys) {
    $path = Join-Path $Folder $name
    if (-not (Test-Path -LiteralPath $path)) { return "$name is missing" }
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -ne $listed[$name]) { return "$name does not match its checksum" }
    $head = New-Object byte[] 21
    $fs = [IO.File]::OpenRead($path); try { [void]$fs.Read($head, 0, 21) } finally { $fs.Dispose() }
    if ([Text.Encoding]::ASCII.GetString($head) -ne $AgeHeader) { return "$name is not an age-encrypted file" }
  }
  return ''
}

# ---- Install: the scheduled task --------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $Destination)) { New-Item -ItemType Directory -Path $Destination | Out-Null }
for ($dir = [IO.DirectoryInfo]::new([IO.Path]::GetFullPath($Destination)); $dir; $dir = $dir.Parent) {
  if (Test-Path -LiteralPath (Join-Path $dir.FullName '.git')) { throw "$Destination is inside a git working tree ($($dir.FullName)). Choose another -Destination." }
}
if ($Install) {
  $user = "$env:USERDOMAIN\$env:USERNAME"
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Destination "{1}" -KeepDays {2}' -f $PSCommandPath, $Destination, $KeepDays)
  $triggers = @((New-ScheduledTaskTrigger -Daily -At '07:00'), (New-ScheduledTaskTrigger -AtLogOn -User $user))
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2)
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings -Principal $principal -Force `
    -Description 'Fetches the STARVEX VDS nightly encrypted backups and checks them (G:\STARVEX\Projects\Server\pc\pull-backups.ps1).' | Out-Null
  Write-Log "Task Scheduler: '$TaskName' runs every day at 07:00 and at every logon." 'Green'
}

# ---- Pull ------------------------------------------------------------------------------------------------------
$script:Sftp = (Get-Command sftp.exe -ErrorAction Stop).Source
if (-not (Test-Path -LiteralPath $Key)) { throw "The backup key $Key is missing." }
$failed = 0
Write-Log "Pull from $Server into $Destination"

$list = Invoke-Sftp @('ls -1 /') $Destination
if ($list.Exit -ne 0) { Write-Log "FAILED: could not list the backups on the server: $($list.Err.Trim())" 'Red'; exit 1 }
$remote = @($list.Out -split "`n" | ForEach-Object { $_.Trim().TrimStart('/') } | Where-Object { $_ -match $NightRe } | Sort-Object)
if ($remote.Count -eq 0) { Write-Log 'FAILED: the server has no backups yet.' 'Red'; exit 1 }
$newestAge = ((Get-Date).ToUniversalTime() - (Get-NightTime $remote[-1])).TotalHours
if ($newestAge -gt 26) { Write-Log ("WARNING: the newest backup on the server ({0}) is {1:N0} hours old: a night was missed." -f $remote[-1], $newestAge) 'Yellow' }

$incoming = Join-Path $Destination '.incoming'
if (-not (Test-Path -LiteralPath $incoming)) { New-Item -ItemType Directory -Path $incoming | Out-Null }
$cutoff = (Get-Date).ToUniversalTime().AddDays(-$KeepDays)
foreach ($night in $remote) {
  if (Test-Path -LiteralPath (Join-Path $Destination $night)) { continue }
  if ((Get-NightTime $night) -lt $cutoff) { continue }     # older than this PC keeps
  $target = Join-Path $incoming $night
  if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Recurse -Force }
  $get = Invoke-Sftp @(('lcd "{0}"' -f ($incoming -replace '\\', '/')), ('get -r "/{0}"' -f $night)) $Destination
  if ($get.Exit -ne 0) { Write-Log "FAILED: $night did not download: $($get.Err.Trim())" 'Red'; $failed++; continue }
  $why = Test-Night $target
  if ($why) { Write-Log "FAILED: $night did not check out: $why (kept in .incoming)" 'Red'; $failed++; continue }
  Move-Item -LiteralPath $target -Destination (Join-Path $Destination $night)
  $files = @(Get-ChildItem -LiteralPath (Join-Path $Destination $night) -Filter '*.age' -File)
  $mb = ($files | Measure-Object Length -Sum).Sum / 1MB
  Write-Log ("OK: {0}, {1} encrypted files, {2:N1} MB, every checksum matches" -f $night, $files.Count, $mb) 'Green'
}

# Nights older than KeepDays leave this PC (never the server).
foreach ($old in Get-ChildItem -LiteralPath $Destination -Directory | Where-Object { $_.Name -match $NightRe -and (Get-NightTime $_.Name) -lt $cutoff }) {
  Remove-Item -LiteralPath $old.FullName -Recurse -Force
  Write-Log "Removed $($old.Name) from this PC (older than $KeepDays days)"
}
$local = @(Get-ChildItem -LiteralPath $Destination -Directory | Where-Object { $_.Name -match $NightRe } | Sort-Object Name)
Write-Log ("On this PC: {0} nights ({1} ... {2}); on the server: {3}." -f $local.Count, $(if ($local) { $local[0].Name } else { 'none' }), $(if ($local) { $local[-1].Name } else { 'none' }), $remote.Count)
if ($failed) { exit 1 }

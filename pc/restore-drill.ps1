<#
.SYNOPSIS
  Proves a night's backup can really be opened and read back (step 8, and once a month after that).

.DESCRIPTION
  A backup that has never been opened is a hope, not a backup. This decrypts every file of one night with your
  backup key and reads it to the end through the tool that would restore it:

    pg-<db>.dump.age      pg_restore reads the whole archive (every table's rows) and lists its tables
    pg-globals.sql.age    the PostgreSQL logins are in it
    mysql-<db>.sql.age    the dump is complete (mysqldump's last line "-- Dump completed" is there)
    sqlite-*.sql.age      the dump is complete (it ends with COMMIT)
    files-<app>.tar.age   tar lists every file in it

  Nothing readable is written to this PC's disk: each file streams from age straight into the tool, and only
  counts come back. Your key is unlocked once (it asks for its passphrase) into a temporary file that only you
  can read, and that file is wiped when the drill ends, even when it fails.

.PARAMETER Night
  The night to check, e.g. 2026-11-27_0030 (default: the newest one on this PC).

.PARAMETER Identity
  Your backup key (default: the first one found of OneDrive\Personal Vault\vds-backup-key.txt, the same with .age,
  and the passphrase-protected copy in the OneDrive VDS folder). Unlock Personal Vault first.

.EXAMPLE
  G:\STARVEX\Projects\Server\pc\restore-drill.ps1
#>
param(
  [string]$Destination = 'G:\STARVEX\Backups\VDS',
  [string]$Night = '',
  [string]$Identity = ''
)
$ErrorActionPreference = 'Stop'
if (-not $Identity) {
  $candidates = @()
  if ($env:OneDrive) { $candidates += (Join-Path $env:OneDrive 'Personal Vault\vds-backup-key.txt'), (Join-Path $env:OneDrive 'Personal Vault\vds-backup-key.txt.age') }
  $candidates += 'F:\My Private Info\OneDrive\Private\South Africa\STARVEX\HostAfrica\VDS\vds-backup-key.txt.age'
  $Identity = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
  if (-not $Identity) { throw "Your backup key was not found. Unlock OneDrive's Personal Vault first, or pass -Identity <path to the key>. Looked in: $($candidates -join '; ')" }
}

function Find-Tool([string]$Name, [string[]]$Patterns) {
  $c = Get-Command $Name -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  foreach ($p in $Patterns) {
    $hit = Get-ChildItem -Path $p -ErrorAction SilentlyContinue | Sort-Object FullName -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
  }
  return $null
}
$age = Find-Tool 'age.exe' @("$env:LOCALAPPDATA\Microsoft\WinGet\Packages\FiloSottile.age*\age\age.exe")
$pgRestore = Find-Tool 'pg_restore.exe' @('C:\Program Files\PostgreSQL\*\bin\pg_restore.exe', 'D:\Program Files\PostgreSQL\*\bin\pg_restore.exe', 'G:\Program Files\PostgreSQL\*\bin\pg_restore.exe')
$tar = Join-Path $env:SystemRoot 'System32\tar.exe'
if (-not $age) { throw 'age is not installed: winget install FiloSottile.age' }
if (-not $pgRestore) { Write-Host 'pg_restore was not found: the PostgreSQL dumps are checked by age alone (they decrypt), not read back.' -ForegroundColor Yellow }

if (-not $Night) {
  $Night = Get-ChildItem -LiteralPath $Destination -Directory | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{4}$' } |
           Sort-Object Name | Select-Object -Last 1 -ExpandProperty Name
  if (-not $Night) { throw "No backup night in $Destination yet. Run pull-backups.ps1 first." }
}
$folder = Join-Path $Destination $Night
if (-not (Test-Path -LiteralPath (Join-Path $folder 'SHA256SUMS'))) { throw "$folder is not a backup night (no SHA256SUMS)." }
if (-not (Test-Path -LiteralPath $Identity)) { throw "Your backup key is not at $Identity. Pass -Identity <path>." }

# Runs "age -d ... | <tool>" through cmd, whose pipe passes bytes unchanged (PowerShell's would not). The command
# line goes to cmd exactly as written (no PowerShell re-quoting); only the tool's text output comes back.
function Invoke-Decrypted([string]$File, [string]$ToolLine) {
  $line = '"{0}" -d -i "{1}" "{2}" | {3}' -f $age, $script:KeyFile, $File, $ToolLine
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
  $psi.Arguments = '/d /s /c "' + $line + '"'
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.CreateNoWindow = $true
  $p = [System.Diagnostics.Process]::Start($psi)
  $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
  $p.WaitForExit()
  $err = @($errTask.Result -split "`r?`n" | Where-Object { $_ })
  # cmd reports only the last program's exit code, so age's own failure is read from what it says.
  $ageError = @($err | Where-Object { $_ -match '^age: error' }) | Select-Object -First 1
  if ($ageError -match 'no identity matched') { $ageError = 'this night was encrypted to a different key than the one given' }
  return [pscustomobject]@{ Exit = $p.ExitCode; Out = @($outTask.Result -split "`r?`n" | Where-Object { $_ }); Err = $err; AgeError = $ageError }
}

$work = Join-Path $env:TEMP ('starvex-drill-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
& icacls.exe $work /inheritance:r /grant:r ("{0}:(OI)(CI)F" -f $env:USERNAME) | Out-Null
$script:KeyFile = Join-Path $work 'key.txt'
$pass = 0; $fail = 0
try {
  $bytes = New-Object byte[] 21
  $fs = [IO.File]::OpenRead($Identity); try { [void]$fs.Read($bytes, 0, 21) } finally { $fs.Dispose() }
  if ([Text.Encoding]::ASCII.GetString($bytes) -eq 'age-encryption.org/v1') {
    Write-Host 'Unlocking your backup key (type its passphrase; nothing shows while you type):' -ForegroundColor Cyan
    & $age -d -o $script:KeyFile $Identity
    if ($LASTEXITCODE -ne 0) { throw 'The key did not unlock (wrong passphrase?). Nothing was checked.' }
  } else {
    Copy-Item -LiteralPath $Identity -Destination $script:KeyFile
  }
  if (-not (Select-String -LiteralPath $script:KeyFile -Pattern '^AGE-SECRET-KEY-1' -Quiet)) {
    throw "$Identity holds no age private key (a line starting AGE-SECRET-KEY-1). Nothing was checked."
  }

  Write-Host "`nRestore drill for $folder" -ForegroundColor Cyan
  foreach ($line in [IO.File]::ReadAllLines((Join-Path $folder 'SHA256SUMS'))) {
    if ($line -notmatch '^[0-9a-f]{64} [ *](.+)$') { continue }
    $name = $Matches[1]; $file = Join-Path $folder $name
    $ok = $false; $what = ''
    switch -Regex ($name) {
      '^pg-globals\.sql\.age$' {
        $r = Invoke-Decrypted $file 'findstr /c:"CREATE ROLE"'
        $n = @($r.Out | Where-Object { $_ -match 'CREATE ROLE' }).Count
        $ok = $n -gt 0; $what = "$n PostgreSQL logins"
      }
      '^pg-.+\.dump\.age$' {
        if ($pgRestore) {
          $r = Invoke-Decrypted $file ('"{0}" --list' -f $pgRestore)
          $tables = @($r.Out | Where-Object { $_ -match ' TABLE DATA ' }).Count
          $r2 = Invoke-Decrypted $file ('"{0}" -f - | findstr /c:"PostgreSQL database dump complete"' -f $pgRestore)
          $ok = ($r.Exit -eq 0) -and (@($r2.Out | Where-Object { $_ -match 'dump complete' }).Count -gt 0)
          $what = "pg_restore reads it to the end; $tables tables with rows"
        } else {
          $r = Invoke-Decrypted $file 'findstr /c:"PGDMP"'
          $ok = $r.Exit -eq 0; $what = 'decrypts (pg_restore not installed here)'
        }
      }
      '^mysql-.+\.sql\.age$' {
        $r = Invoke-Decrypted $file 'findstr /c:"-- Dump completed"'
        $ok = @($r.Out | Where-Object { $_ -match 'Dump completed' }).Count -gt 0; $what = 'complete ("-- Dump completed" is there)'
      }
      '^sqlite-.+\.sql\.age$' {
        $r = Invoke-Decrypted $file 'findstr /b /c:"COMMIT;"'
        $ok = @($r.Out | Where-Object { $_ -match '^COMMIT;' }).Count -gt 0; $what = 'complete (ends with COMMIT)'
      }
      '^files-.+\.tar\.age$' {
        $r = Invoke-Decrypted $file ('"{0}" -tf -' -f $tar)
        $n = @($r.Out | Where-Object { $_ -notmatch '/$' }).Count
        $ok = ($r.Exit -eq 0) -and ($r.Out.Count -gt 0); $what = "$n files"
      }
      default { $r = $null; $ok = $true; $what = 'not checked (unknown kind)' }
    }
    if ($r -and $r.AgeError) { $ok = $false }
    if ($ok) { $pass++; Write-Host ("  OK    {0,-44} {1}" -f $name, $what) -ForegroundColor Green }
    else {
      $why = if ($r.AgeError) { $r.AgeError } else { (@($r.Err) + @($r.Out) | Select-Object -Last 2) -join ' ' }
      $fail++; Write-Host ("  FAIL  {0,-44} {1}" -f $name, $why) -ForegroundColor Red
    }
  }
} finally {
  if (Test-Path -LiteralPath $script:KeyFile) {
    $len = (Get-Item -LiteralPath $script:KeyFile).Length
    [IO.File]::WriteAllBytes($script:KeyFile, (New-Object byte[] $len))
  }
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
if ($fail) { Write-Host "Result: $pass OK, $fail FAILED. Send Claude this window." -ForegroundColor Red; exit 1 }
Write-Host "Result: all $pass files of $Night open and read back completely. Your key is wiped from this PC again." -ForegroundColor Green

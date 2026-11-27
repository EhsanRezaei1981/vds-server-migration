<#
.SYNOPSIS
  Copies the server half of the kit (the "server" folder) to the VDS.

.DESCRIPTION
  Checks every file still has Linux line endings, then copies the folder with scp.
  Normally it copies to your own login (ehsan), into ~/starvex-kit; then on the server
  "sudo bash ~/starvex-kit/steps/00-update-kit.sh" installs it as /opt/starvex-kit.
  Only a brand-new server (before step 1b) uses -As root.

.EXAMPLE
  G:\STARVEX\Projects\Server\pc\push-kit.ps1
#>
param(
  [ValidateSet('root', 'ehsan')][string]$As = 'ehsan',
  [string]$Server = '102.68.98.247'
)
$ErrorActionPreference = 'Stop'

$kitRoot    = Split-Path -Parent $PSScriptRoot
$serverDir  = Join-Path $kitRoot 'server'
$knownHosts = (Join-Path $PSScriptRoot 'known_hosts') -replace '\\', '/'
$key        = Join-Path $env:USERPROFILE '.ssh\vds_admin'

if (-not (Test-Path $key)) { throw "Your key $key is missing. Make it first (step 0)." }

# 1. Linux line endings, or bash stops with: $'\r': command not found
$bad = @(Get-ChildItem $serverDir -Recurse -File | Where-Object { [IO.File]::ReadAllText($_.FullName).Contains("`r") })
if ($bad.Count -gt 0) {
  Write-Host 'These files have Windows line endings and would break on the server:' -ForegroundColor Red
  $bad | ForEach-Object { Write-Host ('  ' + $_.FullName) }
  throw 'Stopped. Tell Claude; nothing was copied.'
}

$dest = '/root/starvex-kit'
if ($As -eq 'ehsan') { $dest = 'starvex-kit' }
$sshArgs = @('-i', $key, '-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=yes', '-o', "UserKnownHostsFile=$knownHosts")

Write-Host "Copying the kit to ${As}@${Server}:$dest ..." -ForegroundColor Cyan
Write-Host '(If it asks for your key passphrase, type it. Nothing shows while you type.)'

# 2. Remove any older copy, then copy the folder.
& ssh @sshArgs "${As}@${Server}" "rm -rf $dest"
if ($LASTEXITCODE -ne 0) { throw "Could not log in as $As (exit code $LASTEXITCODE)." }

Push-Location $kitRoot
try {
  & scp @sshArgs -r -q server "${As}@${Server}:$dest"
  if ($LASTEXITCODE -ne 0) { throw "Copying failed (exit code $LASTEXITCODE)." }
} finally {
  Pop-Location
}

Write-Host ''
Write-Host 'Done. The kit is on the server.' -ForegroundColor Green
if ($As -eq 'root') {
  Write-Host 'Next, log in as root and run step 1a:'
  Write-Host ('  ssh -i "$env:USERPROFILE\.ssh\vds_admin" root@' + $Server)
  Write-Host '  bash /root/starvex-kit/steps/01a-first-login.sh'
} else {
  Write-Host 'Next, install it on the server:'
  Write-Host '  ssh vds'
  Write-Host '  sudo bash ~/starvex-kit/steps/00-update-kit.sh'
}

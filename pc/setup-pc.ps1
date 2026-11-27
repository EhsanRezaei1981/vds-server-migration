<#
.SYNOPSIS
  One-time PC setup for the VDS: the "ssh vds" shortcut, the server's pinned fingerprint,
  and your admin key loaded in the Windows ssh-agent.

.DESCRIPTION
  After this, "ssh vds" logs you in as ehsan, and the server's identity is checked on every
  connection (a changed fingerprint is refused). Safe to run again.

.EXAMPLE
  G:\STARVEX\Projects\Server\pc\setup-pc.ps1
#>
$ErrorActionPreference = 'Stop'
$sshDir     = Join-Path $env:USERPROFILE '.ssh'
$config     = Join-Path $sshDir 'config'
$knownVds   = Join-Path $sshDir 'known_hosts_vds'
$adminKey   = Join-Path $sshDir 'vds_admin'
$utf8NoBom  = New-Object System.Text.UTF8Encoding($false)   # Windows SSH can't read a config file that starts with a BOM

if (-not (Test-Path $adminKey)) { throw "Your key $adminKey is missing. Make it first (step 0)." }

# 1. Pinned fingerprint of the server.
Copy-Item (Join-Path $PSScriptRoot 'known_hosts') $knownVds -Force
Write-Host "OK  Server fingerprint pinned in $knownVds" -ForegroundColor Green

# 2. The "ssh vds" shortcut.
$block = @"

Host vds
    HostName 102.68.98.247
    User ehsan
    IdentityFile ~/.ssh/vds_admin
    IdentitiesOnly yes
    UserKnownHostsFile ~/.ssh/known_hosts_vds
    StrictHostKeyChecking yes
    ServerAliveInterval 60
"@
$existing = ''
if (Test-Path $config) { $existing = [IO.File]::ReadAllText($config) }
if ($existing -match '(?m)^\s*Host\s+vds\s*$') {
  Write-Host "OK  'ssh vds' is already set up in $config" -ForegroundColor Green
} else {
  [IO.File]::WriteAllText($config, $existing.TrimEnd() + "`n" + ($block -replace "`r", '') + "`n", $utf8NoBom)
  Write-Host "OK  Added 'ssh vds' to $config" -ForegroundColor Green
}

# 3. ssh-agent holds your unlocked key, so you type the passphrase once per Windows sign-in.
$agent = Get-Service ssh-agent -ErrorAction SilentlyContinue
if ($null -eq $agent -or $agent.Status -ne 'Running') {
  Write-Host ''
  Write-Host 'The Windows ssh-agent is not running. Turning it on needs Administrator rights, once:' -ForegroundColor Yellow
  Write-Host '  1. Press the Windows key, type Terminal, right-click it, choose "Run as administrator".'
  Write-Host '  2. In that window run:'
  Write-Host '       Set-Service ssh-agent -StartupType Automatic; Start-Service ssh-agent'
  Write-Host '  3. Close it, and run this script again in a normal window.'
  exit 1
}
$wantFp = ((& ssh-keygen -lf "$adminKey.pub") -split ' ')[1]
$ErrorActionPreference = 'Continue'   # PowerShell 5.1 would stop on any message ssh-add writes to its error output
$loaded = (& ssh-add -l 2>$null) -join "`n"
if ($loaded -match [regex]::Escape($wantFp)) {
  Write-Host 'OK  Your admin key is already loaded in ssh-agent' -ForegroundColor Green
} else {
  Write-Host 'Loading your admin key into ssh-agent. Type your KEY passphrase (nothing shows while you type):'
  & ssh-add $adminKey
  if ($LASTEXITCODE -ne 0) { throw 'The key was not loaded (wrong passphrase?). Run this script again.' }
  Write-Host 'OK  Admin key loaded' -ForegroundColor Green
}
Write-Host ''
Write-Host 'Done. From now on:   ssh vds' -ForegroundColor Cyan

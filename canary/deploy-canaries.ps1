<#
.SYNOPSIS
  Builds the STARVEX test apps (canaries) and deploys them to the six app places on the VDS (step 7).

.DESCRIPTION
  The canaries stand in for the real apps until step 10: IAM, PAVEX and Sprout (a small .NET 10 app built
  three times under their names) and the shop and the two websites (a small Node app). Each one reports,
  from inside its sandbox on the server, what an app there can and cannot do; starvex-check 7 reads that.

  It deploys exactly the way every real app will: a .tar.gz sent over SSH to the deploy login, whose
  release tool unpacks it, switches the app over and restarts it. Your deploy key must be loaded in the
  Windows ssh-agent (ssh-add "$env:USERPROFILE\.ssh\vds_deploy").

.EXAMPLE
  G:\STARVEX\Projects\Server\canary\deploy-canaries.ps1
.EXAMPLE
  G:\STARVEX\Projects\Server\canary\deploy-canaries.ps1 -Only iam,shop-bnd
#>
param(
  [string[]]$Only = @(),
  [string]$Server = '102.68.98.247',
  [int]$Port = 22,
  [string]$KnownHosts = '',
  [string]$Key = ''
)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $KnownHosts) { $KnownHosts = Join-Path (Split-Path -Parent $here) 'pc\known_hosts' }
if (-not $Key) { $Key = Join-Path $env:USERPROFILE '.ssh\vds_deploy' }
$knownHostsFwd = $KnownHosts -replace '\\', '/'

# app = where it goes on the server; asm = the name the real app's start file has
$dotnetApps = [ordered]@{ 'iam' = 'Starvex.Api'; 'pavex' = 'PAVEX.Api'; 'sprout' = 'Sprout.Api' }
$nodeApps   = [ordered]@{ 'shop-bnd' = 'server\src\main.ts'; 'site-starvex' = 'server.js'; 'site-cse' = 'server.js' }
$allApps = @($dotnetApps.Keys) + @($nodeApps.Keys)
foreach ($a in $Only) { if ($allApps -notcontains $a) { throw "Unknown app '$a'. Apps: $($allApps -join ', ')" } }
$apps = if ($Only.Count) { $allApps | Where-Object { $Only -contains $_ } } else { $allApps }

$dotnet = (Get-Command dotnet.exe -ErrorAction Stop).Source
$tar    = Join-Path $env:SystemRoot 'System32\tar.exe'
$ssh    = (Get-Command ssh.exe -ErrorAction Stop).Source
$keygen = (Get-Command ssh-keygen.exe -ErrorAction Stop).Source
$sshAdd = (Get-Command ssh-add.exe -ErrorAction Stop).Source
if (-not (Test-Path $tar)) { throw "Windows' own tar.exe is missing ($tar)." }
if (-not (Test-Path "$Key.pub")) { throw "Your deploy key $Key.pub is missing." }
$wantFp = ((& $keygen -lf "$Key.pub") -split ' ')[1]
if (-not ((& $sshAdd -l 2>$null) -match [regex]::Escape($wantFp))) {
  throw "Your deploy key is not loaded in ssh-agent. Run:  ssh-add `"$Key`"   (it asks for its passphrase once), then this script again."
}

$version = (Get-Date).ToUniversalTime().ToString('yyyy.MM.dd.HHmm')
$work = Join-Path $env:TEMP ('starvex-canaries-' + $version)
if (Test-Path $work) { Remove-Item $work -Recurse -Force }
New-Item -ItemType Directory -Path $work | Out-Null
Write-Host "Building the canaries (version $version) in $work" -ForegroundColor Cyan

foreach ($app in $apps) {
  $out = Join-Path $work $app
  if ($dotnetApps.Contains($app)) {
    $asm = $dotnetApps[$app]
    # A separate intermediate folder per name, so the three builds never mix.
    $obj = Join-Path $work ("obj-$app\")
    $bin = Join-Path $work ("bin-$app\")
    & $dotnet publish (Join-Path $here 'dotnet\Canary.csproj') -c Release -o $out --nologo -v q "-p:AssemblyName=$asm" "-p:BaseIntermediateOutputPath=$obj" "-p:MSBuildProjectExtensionsPath=$obj" "-p:BaseOutputPath=$bin"
    if ($LASTEXITCODE -ne 0) { throw "Building the $app canary failed." }
    foreach ($f in @("$asm.dll", "$asm.runtimeconfig.json")) {
      if (-not (Test-Path (Join-Path $out $f))) { throw "The $app canary has no $f." }
    }
  } else {
    $start = Join-Path $out $nodeApps[$app]
    New-Item -ItemType Directory -Path (Split-Path -Parent $start) -Force | Out-Null
    Copy-Item (Join-Path $here 'node\canary.mjs') $start
    [IO.File]::WriteAllText((Join-Path $out 'package.json'), "{ `"type`": `"module`", `"private`": true }`n")
  }
  [IO.File]::WriteAllText((Join-Path $out 'CANARY'), "STARVEX canary for $app, version $version`n")
  & $tar -czf (Join-Path $work "$app.tar.gz") -C $out .
  if ($LASTEXITCODE -ne 0) { throw "Packing the $app canary failed." }
  Write-Host ("  {0,-13} packed ({1:N0} KiB)" -f $app, ((Get-Item (Join-Path $work "$app.tar.gz")).Length / 1KB))
}

# Sends one request to the deploy login; with -Archive the file is streamed to it as standard input.
# The server's answer appears as it comes. Connections are kept 7 seconds apart: the firewall allows
# at most 6 new SSH connections per 30 seconds from one address.
$script:lastConnect = [DateTime]::MinValue
function Invoke-Deploy([string]$request, [string]$archive = '') {
  $wait = 7 - ((Get-Date) - $script:lastConnect).TotalSeconds
  if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
  $script:lastConnect = Get-Date
  $sshArgs = ('-T -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile={0}" ' +
              '-i "{1}" -o IdentitiesOnly=yes -p {2} deploy@{3} "{4}"') -f $knownHostsFwd, $Key, $Port, $Server, $request
  if ($archive) {
    # The file itself becomes ssh's standard input, byte for byte. (A PowerShell pipe, or writing to a
    # process's StandardInput, can add or change bytes: Windows PowerShell puts a UTF-8 marker in front.)
    $p = Start-Process -FilePath $ssh -ArgumentList $sshArgs -RedirectStandardInput $archive -NoNewWindow -Wait -PassThru
  } else {
    $p = Start-Process -FilePath $ssh -ArgumentList ('-n ' + $sshArgs) -NoNewWindow -Wait -PassThru
  }
  return $p.ExitCode
}

$failed = @()
foreach ($app in $apps) {
  Write-Host ''
  Write-Host "Deploying $app $version" -ForegroundColor Cyan
  $code = Invoke-Deploy "release $app $version" (Join-Path $work "$app.tar.gz")
  if ($code -ne 0) { $failed += $app; Write-Host "  $app did not deploy (exit code $code)." -ForegroundColor Red }
}

Write-Host ''
Write-Host 'What runs on the server now:' -ForegroundColor Cyan
Invoke-Deploy 'status' | Out-Null
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
if ($failed.Count) {
  Write-Host "Not deployed: $($failed -join ', '). Send Claude this window." -ForegroundColor Red
  exit 1
}
Write-Host "All canaries deployed ($version)." -ForegroundColor Green
Write-Host 'Next, on the server:  sudo reboot     then the checks (check-from-pc.ps1 -Step 7, sudo starvex-check all).'

<#
.SYNOPSIS
  Checks the VDS from the outside (from this PC) for one step of the STARVEX runbook.

.DESCRIPTION
  Prints PASS / FAIL per check and saves the result in pc\logs.
  It needs your admin key loaded in the Windows ssh-agent (setup-pc.ps1 does that), because it
  logs in without asking you anything. It opens at most 5 SSH connections, 7 seconds apart, so
  the firewall's limit (6 per 30 seconds) never blocks you.

.EXAMPLE
  G:\STARVEX\Projects\Server\pc\check-from-pc.ps1 -Step 1
#>
param(
  [Parameter(Mandatory = $true)][int]$Step,
  [string]$Server = '102.68.98.247'
)
$ErrorActionPreference = 'Stop'

$knownHosts = (Join-Path $PSScriptRoot 'known_hosts') -replace '\\', '/'
$adminKey   = Join-Path $env:USERPROFILE '.ssh\vds_admin'
$pinnedFp   = 'SHA256:qGimDyEgzxYdcC1C/YMGI9Tfx1eQdGzg2cdmEQ5+F7Y'
$logDir     = Join-Path $PSScriptRoot 'logs'
$script:lines = New-Object System.Collections.Generic.List[string]
$script:pass = 0; $script:fail = 0; $script:note = 0

function Out-Line([string]$text, [string]$color = 'Gray') { Write-Host $text -ForegroundColor $color; $script:lines.Add($text) }
function Pass([string]$t) { $script:pass++; Out-Line "  PASS  $t" 'Green' }
function Fail([string]$t) { $script:fail++; Out-Line "  FAIL  $t" 'Red' }
function Note([string]$t) { $script:note++; Out-Line "  NOTE  $t" 'Yellow' }
function Info([string]$t) { Out-Line "  ----  $t" 'DarkGray' }
function Section([string]$t) { Out-Line ''; Out-Line $t 'Cyan' }

# Runs a program and returns its exit code, standard output and error output (works in PowerShell 5.1).
function Invoke-Native([string]$file, [string[]]$arguments, [int]$timeoutSec = 30) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $file
  $psi.Arguments = ($arguments | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $p = [System.Diagnostics.Process]::Start($psi)
  $out = $p.StandardOutput.ReadToEndAsync()
  $err = $p.StandardError.ReadToEndAsync()
  if (-not $p.WaitForExit($timeoutSec * 1000)) {
    try { $p.Kill() } catch { }
    return [pscustomobject]@{ Exit = -1; Out = ''; Err = 'timed out' }
  }
  $p.WaitForExit()
  return [pscustomobject]@{ Exit = $p.ExitCode; Out = $out.Result; Err = $err.Result }
}

function Get-OpenPorts([int[]]$ports) {
  $clients = @{}
  foreach ($port in $ports) {
    $c = New-Object System.Net.Sockets.TcpClient
    $clients[$port] = @{ Client = $c; Task = $c.ConnectAsync($Server, $port) }
  }
  Start-Sleep -Seconds 3
  $open = @()
  foreach ($port in ($ports | Sort-Object)) {
    $t = $clients[$port].Task
    if ($t.IsCompleted -and -not $t.IsFaulted -and $clients[$port].Client.Connected) { $open += $port }
    $clients[$port].Client.Close()
  }
  return ,$open
}

$ssh = (Get-Command ssh.exe -ErrorAction Stop).Source

$keygen = (Get-Command ssh-keygen.exe -ErrorAction Stop).Source
$sshAdd = (Get-Command ssh-add.exe -ErrorAction Stop).Source
$common = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=yes', '-o', "UserKnownHostsFile=$knownHosts")
$probePorts = 21,22,23,25,53,80,110,111,135,139,143,443,445,465,587,993,995,2019,2083,2087,2222,3000,3306,3389,5101,5102,5103,5201,5202,5301,5302,5432,5900,6379,8000,8080,8443,8888,9090,10000,11211,27017,33060

Out-Line ("check-from-pc step {0} against {1}, {2:yyyy-MM-dd HH:mm} UTC" -f $Step, $Server, (Get-Date).ToUniversalTime())

switch ($Step) {
  # Steps 1 to 5 (base security, PostgreSQL, MySQL, database lock-down, runtimes + Caddy without
  # websites) look the same from outside: only SSH answers. From step 6 (the first website) 80 and 443 answer too.
  # Step 7 adds the deploy and backup-pull logins; step 8 the nightly backups on this PC; step 9 adds nothing new from outside (UptimeRobot watches from the internet).
  # Step 12 (the review, once every app runs there) adds every public name as the internet sees it; run it from two networks.
  { ($_ -ge 1 -and $_ -le 9) -or $_ -eq 12 } {
    Section 'Your key'
    $agentOk = $false
    if (-not (Test-Path "$adminKey.pub")) {
      Fail "Your public key $adminKey.pub is missing"
    } else {
      $wantFp = ((& $keygen -lf "$adminKey.pub") -split ' ')[1]
      $agent = Invoke-Native $sshAdd @('-l')
      if ($agent.Out -match [regex]::Escape($wantFp)) { Pass "Your admin key is loaded in ssh-agent ($wantFp)"; $agentOk = $true }
      else { Fail 'Your admin key is not loaded in ssh-agent. Run setup-pc.ps1 first; the login checks below are skipped.' }
    }

    Section 'Ports open to the internet'
    $open = Get-OpenPorts $probePorts
    $openText = if ($open.Count) { $open -join ', ' } else { 'none' }
    $expectedOpen = '22'
    if ($Step -ge 6) { $expectedOpen = '22, 80, 443' }
    if ($openText -eq $expectedOpen) { Pass "Only $expectedOpen answer (SSH$(if ($Step -ge 6) { ', HTTP, HTTPS' })). Tried: $($probePorts -join ', ')" }
    else { Fail "Open ports: $openText. Only $expectedOpen should answer at step $Step." }
    if ($open -notcontains 5432) { Pass 'PostgreSQL port 5432 is closed to the internet' } else { Fail 'PostgreSQL port 5432 answers from the internet' }
    if ($open -notcontains 3306 -and $open -notcontains 33060) { Pass 'MySQL ports 3306 and 33060 are closed to the internet' } else { Fail 'A MySQL port answers from the internet' }

    Start-Sleep -Seconds 7
    Section 'The server is really your server, and offers key login only'
    # One connection that sends no credentials: it records the key the server presents into a temporary
    # file (compared below with the pinned fingerprint) and shows which login methods the server offers.
    # Windows' own ssh-keyscan (9.5) can't talk to OpenSSH 10 (unsupported key exchange), so ssh does the job.
    $tmpKnown = [IO.Path]::GetTempFileName()
    $r = Invoke-Native $ssh @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=accept-new',
                              '-o', ('UserKnownHostsFile=' + ($tmpKnown -replace '\\', '/')), '-o', 'HostKeyAlgorithms=ssh-ed25519',
                              '-o', 'PreferredAuthentications=none', '-o', 'PubkeyAuthentication=no', "ehsan@$Server")
    $fpOut = Invoke-Native $keygen @('-lf', $tmpKnown)
    Remove-Item $tmpKnown -ErrorAction SilentlyContinue
    $fp = ''
    if ($fpOut.Exit -eq 0 -and $fpOut.Out) { $fp = (($fpOut.Out -split "`n")[0] -split ' ')[1] }
    if ($fp -eq $pinnedFp) { Pass "Server fingerprint matches: $fp" }
    else { Fail "Server fingerprint is '$fp', should be $pinnedFp. STOP and tell Claude." }
    $answer = ("$($r.Err)".Trim() -split "`n" | Where-Object { $_ -notmatch '^Warning: Permanently added' }) -join ' '
    if ($answer -match 'Permission denied \(publickey\)') { Pass 'The server offers key login only (no passwords)' }
    elseif ($answer -match 'password') { Fail "The server still offers password login: $answer" }
    else { Fail "Unexpected answer: $answer" }

    Section 'SSH logins'

    if ($agentOk) {
      Start-Sleep -Seconds 7
      $r = Invoke-Native $ssh ($common + @('-i', $adminKey, '-o', 'IdentitiesOnly=yes', "ehsan@$Server", 'hostname; sudo -n true 2>/dev/null && echo SUDO_WITHOUT_PASSWORD || echo SUDO_ASKS_PASSWORD'))
      if ($r.Exit -eq 0) { Pass "Your key logs in as ehsan (server says it is '$(($r.Out -split "`n")[0].Trim())')" }
      else { Fail "Your key could not log in as ehsan: $("$($r.Err)".Trim())" }
      if ($r.Out -match 'SUDO_ASKS_PASSWORD') { Pass 'sudo asks for your password (it is not open to anyone with the key)' }
      elseif ($r.Out -match 'SUDO_WITHOUT_PASSWORD') { Fail 'sudo works WITHOUT a password' }

      Start-Sleep -Seconds 7
      $r = Invoke-Native $ssh ($common + @('-i', $adminKey, '-o', 'IdentitiesOnly=yes', "root@$Server", 'true'))
      if ($r.Exit -ne 0 -and $r.Err -match 'Permission denied') { Pass 'root is refused, even with your key' }
      elseif ($r.Exit -eq 0) { Fail 'root can still log in over SSH' }
      else { Fail "Unexpected answer for root: $("$($r.Err)".Trim())" }

      if ($Step -ge 4) {
        Start-Sleep -Seconds 7
        Section 'Database tunnels (your login only, to the two databases only)'
        # One SSH connection with three tunnels. Nothing logs in to a database: each one is only
        # greeted, which is enough to prove the tunnel reaches it.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $ssh
        $psi.Arguments = ('-N -o BatchMode=yes -o ExitOnForwardFailure=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes ' +
                          '-o "UserKnownHostsFile={0}" -i "{1}" -o IdentitiesOnly=yes ' +
                          '-L 25432:127.0.0.1:5432 -L 23306:127.0.0.1:3306 -L 25999:127.0.0.1:22 ehsan@{2}') -f $knownHosts, $adminKey, $Server
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $tunnel = [System.Diagnostics.Process]::Start($psi)
        $tunnelErr = $tunnel.StandardError.ReadToEndAsync()
        Start-Sleep -Seconds 4

        # Opens a local port, optionally sends bytes, and returns what came back (empty if nothing).
        function Get-Greeting([int]$port, [byte[]]$send) {
          $c = New-Object System.Net.Sockets.TcpClient
          try {
            $c.Connect('127.0.0.1', $port)
            $s = $c.GetStream(); $s.ReadTimeout = 5000
            if ($send) { $s.Write($send, 0, $send.Length) }
            $buf = New-Object byte[] 256
            $n = 0
            try { $n = $s.Read($buf, 0, $buf.Length) } catch { $n = 0 }
            if ($n -le 0) { return ,([byte[]]@()) }
            return ,([byte[]]$buf[0..($n - 1)])
          } catch { return ,([byte[]]@()) } finally { $c.Close() }
        }

        if ($tunnel.HasExited) {
          Fail "The tunnel did not open: $($tunnelErr.Result.Trim())"
        } else {
          # PostgreSQL: an SSLRequest is answered with one byte, S or N, before any login.
          $pgReply = Get-Greeting 25432 ([byte[]](0, 0, 0, 8, 4, 210, 22, 47))
          if ($pgReply.Length -eq 1 -and ($pgReply[0] -eq 83 -or $pgReply[0] -eq 78)) { Pass 'Your tunnel reaches PostgreSQL (127.0.0.1:5432)' }
          else { Fail 'Your tunnel did not reach PostgreSQL' }
          # MySQL: the server greets first; protocol version 10, then its version text.
          $myReply = Get-Greeting 23306 $null
          $myText = [System.Text.Encoding]::ASCII.GetString($myReply)
          $myVersion = [regex]::Match($myText, '8\.4\.[0-9A-Za-z.~+\-]+').Value
          if ($myReply.Length -gt 5 -and $myReply[4] -eq 10 -and $myVersion) { Pass "Your tunnel reaches MySQL (127.0.0.1:3306, version $myVersion)" }
          else { Fail 'Your tunnel did not reach MySQL' }
          # Anywhere else: the server must refuse to open the tunnel.
          $otherReply = Get-Greeting 25999 $null
          Start-Sleep -Seconds 1
          try { $tunnel.Kill() } catch { }
          $tunnel.WaitForExit(3000) | Out-Null
          $errText = $tunnelErr.Result
          if ($otherReply.Length -eq 0 -and $errText -match 'administratively prohibited') { Pass 'A tunnel to anywhere else (tried 127.0.0.1:22) is refused by the server' }
          elseif ($otherReply.Length -gt 0) { Fail 'A tunnel to 127.0.0.1:22 was allowed: it should be refused' }
          else { Fail "A tunnel to 127.0.0.1:22 failed, but not with the server's refusal: $($errText.Trim())" }
        }
        if (-not $tunnel.HasExited) { try { $tunnel.Kill() } catch { } }
      }
    }

    if ($Step -ge 6) {
      Section 'HTTPS on vds1.starvex.co.za (from the internet)'
      $site = 'vds1.starvex.co.za'
      $curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
      if (-not $curl) {
        Fail 'curl.exe is missing on this PC (it ships with Windows 10 and 11)'
      } else {
        $r = Invoke-Native $curl @('-s', '-o', 'NUL', '-w', '%{http_code} %{redirect_url}', '--max-time', '15', "http://$site/")
        if ($r.Out.Trim() -eq "308 https://$site/") { Pass 'http:// is redirected to https:// (308)' }
        else { Fail "http:// answered '$($r.Out.Trim())' $("$($r.Err)".Trim())" }
        $r = Invoke-Native $curl @('-s', '-D', '-', '--max-time', '15', "https://$site/")
        if ($r.Exit -eq 0) { Pass 'https:// works, and Windows itself trusts the certificate' }
        else { Fail "https:// failed (curl exit $($r.Exit)): $("$($r.Err)".Trim())" }
        if ($r.Out -match '(?m)^HTTP/\S+ 200' -and $r.Out -match 'VDS ready') { Pass 'The page answers "VDS ready"' } else { Fail 'The page did not answer "VDS ready"' }
        if ($r.Out -match '(?im)^strict-transport-security:\s*max-age=31536000') { Pass 'HSTS present (browsers stay on https for a year)' } else { Fail 'HSTS header missing' }
        if ($r.Out -match '(?im)^x-content-type-options:\s*nosniff' -and $r.Out -match '(?im)^x-frame-options:\s*DENY' -and $r.Out -match '(?im)^referrer-policy:') { Pass 'Security headers present (nosniff, frame DENY, referrer policy)' } else { Fail 'A security header is missing' }
        if ($r.Out -notmatch '(?im)^server:') { Pass 'The server software is not named in the answer' } else { Fail 'A Server header names the software' }
      }

      # A TLS handshake as a browser would do it: returns the certificate, or why there was none.
      function Get-TlsCertificate([string]$sni) {
        $c = New-Object System.Net.Sockets.TcpClient
        try {
          $c.Connect($Server, 443)
          $tls = New-Object System.Net.Security.SslStream($c.GetStream(), $false)
          $tls.AuthenticateAsClient($sni)
          $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($tls.RemoteCertificate)
          return [pscustomobject]@{ Ok = $true; Issuer = $cert.Issuer; NotAfter = $cert.NotAfter; Protocol = "$($tls.SslProtocol)"; Why = '' }
        } catch {
          $why = $_.Exception.Message
          if ($_.Exception.InnerException) { $why = $_.Exception.InnerException.Message }
          return [pscustomobject]@{ Ok = $false; Issuer = ''; NotAfter = $null; Protocol = ''; Why = $why }
        } finally { $c.Close() }
      }
      $t = Get-TlsCertificate $site
      if ($t.Ok -and $t.Issuer -match "O=(Let's Encrypt|ZeroSSL)") {
        $days = [int]($t.NotAfter - (Get-Date)).TotalDays
        Pass "Certificate issued by $($t.Issuer), valid another $days days, over $($t.Protocol)"
        if ($days -lt 14) { Fail "Only $days days left on the certificate" }
      } elseif ($t.Ok) { Fail "Certificate issued by '$($t.Issuer)' (should be Let's Encrypt or ZeroSSL, not staging)" }
      else { Fail "No trusted certificate for ${site}: $($t.Why)" }
      $t = Get-TlsCertificate 'unknown.example.com'
      if (-not $t.Ok) { Pass 'A name this server does not serve gets no certificate at all' } else { Fail "A made-up name was answered with a certificate from $($t.Issuer)" }
      $t = Get-TlsCertificate $Server
      if (-not $t.Ok) { Pass "The bare IP address ($Server) gets no certificate at all" } else { Fail "The bare IP address was answered with a certificate from $($t.Issuer)" }
      Info 'Also run SSL Labs: https://www.ssllabs.com/ssltest/ for vds1.starvex.co.za (tick "Do not show the results on the boards")'
    }

    if ($Step -ge 7) {
      Section 'The deploy login (runs the release tool, nothing else)'
      $deployKey = Join-Path $env:USERPROFILE '.ssh\vds_deploy'
      $backupKey = Join-Path $env:USERPROFILE '.ssh\vds_backup'
      $deployOk = $false
      if (Test-Path "$deployKey.pub") {
        $deployFp = ((& $keygen -lf "$deployKey.pub") -split ' ')[1]
        if ((Invoke-Native $sshAdd @('-l')).Out -match [regex]::Escape($deployFp)) { $deployOk = $true; Pass "Your deploy key is loaded in ssh-agent ($deployFp)" }
        else { Fail "Your deploy key is not loaded in ssh-agent: run  ssh-add `"$deployKey`"  (the deploy checks below are skipped)" }
      } else { Fail "Your deploy key $deployKey.pub is missing" }
      $asDeploy = $common + @('-T', '-n', '-i', $deployKey, '-o', 'IdentitiesOnly=yes')
      if ($deployOk) {
        Start-Sleep -Seconds 7
        $r = Invoke-Native $ssh ($asDeploy + @("deploy@$Server"))
        if ($r.Exit -eq 2 -and $r.Err -match 'This login only deploys apps') { Pass 'Logging in with the deploy key gives no shell: the release tool prints its usage and ends' }
        else { Fail "Deploy key with no request: exit $($r.Exit), $("$($r.Out)$($r.Err)".Trim())" }

        Start-Sleep -Seconds 7
        $r = Invoke-Native $ssh ($asDeploy + @("deploy@$Server", 'bash -i'))
        if ($r.Exit -eq 2 -and $r.Err -match "unknown request 'bash'") { Pass 'Asking the deploy login for a shell (bash) is refused' }
        else { Fail "Deploy key asking for bash: exit $($r.Exit), $("$($r.Out)$($r.Err)".Trim())" }

        Start-Sleep -Seconds 7
        $r = Invoke-Native $ssh ($asDeploy + @('-W', '127.0.0.1:5432', "deploy@$Server")) 15
        if ($r.Exit -ne 0 -and $r.Err -match 'administratively prohibited|open failed') { Pass 'A tunnel through the deploy login (tried PostgreSQL) is refused' }
        else { Fail "A tunnel through the deploy login was not refused: exit $($r.Exit), $("$($r.Err)".Trim())" }

        Start-Sleep -Seconds 7
        $r = Invoke-Native $ssh ($asDeploy + @("deploy@$Server", 'status'))
        if ($r.Exit -eq 0) {
          $rows = @($r.Out -split "`n" | Where-Object { $_ -match '^\S+\s+\S+' } | Select-Object -Skip 1)
          $live = @($rows | Where-Object { $_ -match '^\S+\s+active\s+\d{4}\.\d{2}\.\d{2}\.\d+' })
          if ($rows.Count -ge 6 -and $live.Count -eq $rows.Count) { Pass "Every app runs a release: $((($live | ForEach-Object { ($_ -split '\s+')[0] + ' ' + ($_ -split '\s+')[2] }) -join ', '))" }
          else { Fail "Not every app runs a release:`n$($r.Out.Trim())" }
        } else { Fail "status through the deploy login failed: exit $($r.Exit), $("$($r.Err)".Trim())" }
      }

      Section 'The backup-pull login (reads the backups, nothing else)'
      if (-not (Test-Path $backupKey)) {
        Fail "Your backup key $backupKey is missing"
      } else {
        $asBackup = $common + @('-i', $backupKey, '-o', 'IdentitiesOnly=yes')
        Start-Sleep -Seconds 7
        $r = Invoke-Native $ssh ($asBackup + @('-T', '-n', "backup-pull@$Server", 'ls /'))
        if ($r.Exit -ne 0 -and "$($r.Out)$($r.Err)" -match 'sftp connections only') { Pass 'The backup key gives no shell and runs no commands (sftp only)' }
        else { Fail "Backup key asking for a command: exit $($r.Exit), $("$($r.Out)$($r.Err)".Trim())" }

        # One sftp session: read what is there, then try to write, delete, make a folder and leave the jail.
        # Lines starting with "-" may fail without ending the session; each failure is checked below.
        Start-Sleep -Seconds 7
        $sftpDir = Join-Path $env:TEMP ('starvex-sftp-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $sftpDir | Out-Null
        [IO.File]::WriteAllText((Join-Path $sftpDir 'put-test.txt'), 'must not arrive')
        [IO.File]::WriteAllText((Join-Path $sftpDir 'batch.txt'), "ls -1 /`nget /README.txt readme.txt`n-put put-test.txt /put-test.txt`n-rm /README.txt`n-mkdir /made-by-check`n-cd /etc`n-ls /etc`n")
        $sftp = (Get-Command sftp.exe -ErrorAction Stop).Source
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $sftp
        $psi.Arguments = ('-b batch.txt -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile={0}" ' +
                          '-i "{1}" -o IdentitiesOnly=yes backup-pull@{2}') -f $knownHosts, $backupKey, $Server
        $psi.WorkingDirectory = $sftpDir
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $sOut = $p.StandardOutput.ReadToEndAsync(); $sErr = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(30000)) { try { $p.Kill() } catch { } }
        $out = "$($sOut.Result)"; $err = "$($sErr.Result)"
        $readme = Join-Path $sftpDir 'readme.txt'
        $listing = @($out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^sftp>' })
        if ((Test-Path $readme) -and ((Get-Content $readme -Raw) -match 'STARVEX backups')) { Pass 'Reading works: README.txt downloaded' }
        else { Fail "Reading did not work: $($err.Trim())" }
        $denied = ([regex]::Matches($err, 'Permission denied')).Count
        if ($denied -ge 3 -and $err -match 'put-test' -and $err -match 'README' -and $err -match 'made-by-check') { Pass 'Writing, deleting and making a folder are all refused (Permission denied)' }
        else { Fail "Not every change was refused:`n$($err.Trim())" }
        if ($err -match '(?i)/etc.*(No such file|not found)|(No such file|not found).*/etc') { Pass 'Leaving the backup folder is impossible: /etc does not exist from inside' }
        else { Fail "Leaving the backup folder (cd /etc) was not refused as expected:`n$($err.Trim())" }
        $extra = @($listing | Where-Object { $_ -notmatch '^/?README\.txt$' -and $_ -notmatch '^/?\d{4}-\d{2}-\d{2}' -and $_ -notmatch 'Fetching|readme\.txt' })
        if ($extra.Count -eq 0) { Pass 'Inside the jail only the backups are visible' } else { Info "Also visible in the backup folder: $($extra -join ', ')" }
        Remove-Item $sftpDir -Recurse -Force -ErrorAction SilentlyContinue
      }
    }

    if ($Step -ge 8) {
      Section 'The nightly backups, on this PC'
      $taskName = 'STARVEX VDS backup pull'
      $pullDir = 'G:\STARVEX\Backups\VDS'
      $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
      if ($task) {
        if ("$($task.Actions[0].Arguments)" -match '-Destination "([^"]+)"') { $pullDir = $Matches[1] }
        $ti = Get-ScheduledTaskInfo -TaskName $taskName
        Pass "Task Scheduler fetches the backups every day at 07:00 and at logon (into $pullDir)"
        if ($ti.LastRunTime -lt (Get-Date).AddYears(-1)) { Note 'The task has not run by itself yet (07:00, or your next logon)' }
        elseif ($ti.LastTaskResult -eq 0) { Pass "Its last run succeeded ($($ti.LastRunTime))" }
        else { Fail "Its last run ($($ti.LastRunTime)) ended with code $($ti.LastTaskResult): see $pullDir\pull.log" }
      } else { Fail 'The pull task is not registered. Run:  G:\STARVEX\Projects\Server\pc\pull-backups.ps1 -Install' }

      $nights = @(Get-ChildItem -LiteralPath $pullDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}_\d{4}$' } | Sort-Object Name)
      $newest = $null
      if ($nights.Count) {
        $newest = $nights[-1]
        $when = [datetime]::ParseExact($newest.Name, 'yyyy-MM-dd_HHmm', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal')
        $hours = ((Get-Date).ToUniversalTime() - $when).TotalHours
        if ($hours -le 26) { Pass ('Newest backup on this PC: {0} ({1:N0} hours old); {2} nights kept here' -f $newest.Name, $hours, $nights.Count) }
        else { Fail ('Newest backup on this PC is {0}, {1:N0} hours old. Run pull-backups.ps1 and look at pull.log' -f $newest.Name, $hours) }
        $bad = @(); $count = 0
        foreach ($line in [IO.File]::ReadAllLines((Join-Path $newest.FullName 'SHA256SUMS'))) {
          if ($line -notmatch '^([0-9a-f]{64}) [ *](.+)$') { continue }
          $count++
          $f = Join-Path $newest.FullName $Matches[2]
          if (-not (Test-Path -LiteralPath $f) -or (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLowerInvariant() -ne $Matches[1]) { $bad += $Matches[2] }
        }
        if ($count -gt 0 -and $bad.Count -eq 0) { Pass "All $count files of $($newest.Name) match their checksums (still encrypted on this PC)" }
        else { Fail "Files that do not match their checksum: $($bad -join ', ')" }
      } else { Fail "No backup on this PC yet in $pullDir. Run:  G:\STARVEX\Projects\Server\pc\pull-backups.ps1" }

      if ($newest -and (Test-Path $backupKey)) {
        # The backup key can read the server's backups but must not be able to destroy one.
        Start-Sleep -Seconds 7
        $sftpDir = Join-Path $env:TEMP ('starvex-sftp-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $sftpDir | Out-Null
        [IO.File]::WriteAllText((Join-Path $sftpDir 'batch.txt'), ("-rm /{0}/SHA256SUMS`n-rename /{0} /moved`n-rmdir /{0}`nls -1 /{0}`n" -f $newest.Name))
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = (Get-Command sftp.exe -ErrorAction Stop).Source
        $psi.Arguments = ('-b batch.txt -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes -o "UserKnownHostsFile={0}" ' +
                          '-i "{1}" -o IdentitiesOnly=yes backup-pull@{2}') -f $knownHosts, $backupKey, $Server
        $psi.WorkingDirectory = $sftpDir
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $sOut = $p.StandardOutput.ReadToEndAsync(); $sErr = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(30000)) { try { $p.Kill() } catch { } }
        $denied = ([regex]::Matches("$($sErr.Result)", 'Permission denied')).Count
        if ($denied -ge 3 -and "$($sOut.Result)" -match 'SHA256SUMS') { Pass "The backup key cannot delete, move or empty a night on the server (tried on $($newest.Name))" }
        else { Fail "A change to $($newest.Name) on the server was not refused:`n$("$($sErr.Result)".Trim())" }
        Remove-Item $sftpDir -Recurse -Force -ErrorAction SilentlyContinue
      }
      Info 'Also run the restore drill once now and then monthly:  G:\STARVEX\Projects\Server\pc\restore-drill.ps1'
    }

    if ($Step -ge 12) {
      Section 'Every public name, from the internet (public DNS, certificates, headers, redirects)'
      $siteDir = Join-Path $PSScriptRoot '..\server\files\caddy\sites'
      $names = New-Object System.Collections.Generic.List[string]
      $names.Add('vds1.starvex.co.za')
      foreach ($f in @(Get-ChildItem -Path $siteDir -Filter '*.caddy' -ErrorAction SilentlyContinue)) {
        foreach ($line in [IO.File]::ReadAllLines($f.FullName)) {
          if ($line -match '^\s*((?:[a-z0-9-]+\.)+[a-z]{2,}(?:\s*,\s*(?:[a-z0-9-]+\.)+[a-z]{2,})*)\s*\{') {
            foreach ($n in ($Matches[1] -split '\s*,\s*')) { if ($n) { $names.Add($n) } }
          }
        }
      }
      $curl = (Get-Command curl.exe -ErrorAction SilentlyContinue).Source
      foreach ($n in $names) {
        $problems = @()
        # Public DNS (Cloudflare's resolver, not this PC's cache): every A record must be the VDS.
        $ips = @()
        try { $ips = @(Resolve-DnsName -Name $n -Type A -Server 1.1.1.1 -DnsOnly -ErrorAction Stop | Where-Object { $_.Type -eq 'A' } | ForEach-Object { $_.IPAddress }) } catch { }
        if ($ips.Count -eq 0) { $problems += 'no A record in public DNS' }
        elseif (@($ips | Where-Object { $_ -ne $Server }).Count) { $problems += "public DNS points at $($ips -join ', ')" }
        # The certificate, from the VDS with this name.
        $t = Get-TlsCertificate $n
        if (-not $t.Ok) { $problems += "no trusted certificate ($($t.Why))" }
        elseif ($t.Issuer -notmatch "O=(Let's Encrypt|ZeroSSL)") { $problems += "certificate from '$($t.Issuer)'" }
        else {
          $days = [int]($t.NotAfter - (Get-Date)).TotalDays
          if ($days -lt 14) { $problems += "certificate ends in $days days" }
        }
        # What a browser gets: https headers, and http:// sent to https://.
        $r = Invoke-Native $curl @('-s', '-o', 'NUL', '-D', '-', '--max-time', '15', "https://$n/")
        $h = "$($r.Out)"
        $code = if ($h -match '^HTTP/\S+\s+(\d{3})') { [int]$Matches[1] } else { 0 }
        $age = if ($h -match '(?im)^strict-transport-security:.*max-age=(\d+)') { [long]$Matches[1] } else { 0 }
        if ($age -lt 15552000) { $problems += 'HSTS missing or under 180 days' }
        if ($h -match '(?im)^server:\s*(\S.*)$') { $problems += "names its server software ($($Matches[1].Trim()))" }
        if ($h -match '(?im)^x-powered-by:\s*(\S.*)$') { $problems += "says what it is built with ($($Matches[1].Trim()))" }
        $what = ''
        if ($code -in 301, 302, 307, 308) {
          $loc = if ($h -match '(?im)^location:\s*(\S+)') { $Matches[1] } else { '' }
          if ($loc -notmatch '^https://') { $problems += "redirects to '$loc', not https" }
          $what = "sends visitors to $loc"
        } elseif ($code -ge 200 -and $code -lt 300) {
          if ($h -notmatch '(?im)^x-content-type-options:\s*nosniff') { $problems += 'no nosniff' }
          if ($h -notmatch '(?im)^x-frame-options:\s*(DENY|SAMEORIGIN)' -and $h -notmatch '(?im)^content-security-policy:.*frame-ancestors') { $problems += 'any website may frame it' }
          $what = "HTTP $code"
        } else { $problems += "answered HTTP $code $("$($r.Err)".Trim())" }
        $r = Invoke-Native $curl @('-s', '-o', 'NUL', '-w', '%{http_code} %{redirect_url}', '--max-time', '15', "http://$n/")
        if ($r.Out.Trim() -notmatch '^30[18] https://') { $problems += "http:// answered '$($r.Out.Trim())'" }
        if ($problems.Count -eq 0) { Pass "${n}: $what; DNS, certificate ($days days), HSTS, headers, http -> https" }
        else { Fail "${n}: $($problems -join '; ')" }
      }
      Info 'Run this from home and again from your phone''s hotspot: both must show only 22, 80 and 443 open.'
      Info 'SSL Labs (https://www.ssllabs.com/ssltest/, tick "Do not show the results on the boards"): A or A+ for each main name.'
    }
  }
  default { Out-Line "No PC checks are written for step $Step yet." 'Yellow'; exit 2 }
}

Out-Line ''
Out-Line ("Result: {0} PASS, {1} FAIL, {2} NOTE" -f $script:pass, $script:fail, $script:note) ($(if ($script:fail) { 'Red' } else { 'Green' }))
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
$logFile = Join-Path $logDir ('step-{0:00}-{1:yyyyMMddTHHmmssZ}.txt' -f $Step, (Get-Date).ToUniversalTime())
[IO.File]::WriteAllLines($logFile, $script:lines)
Out-Line "Saved in $logFile"
if ($script:fail) { exit 1 }

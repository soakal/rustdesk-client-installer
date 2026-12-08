# RustDesk (+ Tailscale) installer for Windows. People double-click Install-RustDesk-Windows.cmd,
# which wraps this. Admins/RMM:  powershell -ExecutionPolicy Bypass -File install-windows.ps1
# Built by build.sh: the profile below is stamped in, secrets are encrypted. Keep this file ASCII.
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# Windows PowerShell 5.1 on Server 2016 / older Win10 defaults to TLS 1.0, which GitHub refuses.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
# A 32-bit RMM/deployment agent would see Program Files (x86); RustDesk is 64-bit.
$pf = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }

$P = @'
__PROFILE__
'@ | ConvertFrom-StringData

# Decrypts `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -a` output (see make.sh).
function Unlock([string]$b64, [string]$pass) {
  $raw = [Convert]::FromBase64String($b64)
  $salt = [byte[]]$raw[8..15]
  try { $kb = [Security.Cryptography.Rfc2898DeriveBytes]::new($pass, $salt, 600000, [Security.Cryptography.HashAlgorithmName]::SHA256).GetBytes(48) }
  catch {
    # .NET before 4.7.2 (Server 2016, Win10 before 1803) has no SHA-256 PBKDF2: same algorithm by hand (HMACSHA256 is everywhere).
    if (-not ('RdPbkdf2' -as [type])) { Add-Type -TypeDefinition 'public static class RdPbkdf2 { public static byte[] Derive(byte[] pw, byte[] salt, int iter, int len) { using (var h = new System.Security.Cryptography.HMACSHA256(pw)) { var o = new byte[len]; for (int b = 1; (b - 1) * 32 < len; b++) { var s = new byte[salt.Length + 4]; System.Buffer.BlockCopy(salt, 0, s, 0, salt.Length); s[salt.Length] = (byte)(b >> 24); s[salt.Length + 1] = (byte)(b >> 16); s[salt.Length + 2] = (byte)(b >> 8); s[salt.Length + 3] = (byte)b; var u = h.ComputeHash(s); var t = (byte[])u.Clone(); for (int i = 1; i < iter; i++) { u = h.ComputeHash(u); for (int j = 0; j < 32; j++) t[j] ^= u[j]; } System.Buffer.BlockCopy(t, 0, o, (b - 1) * 32, System.Math.Min(32, len - (b - 1) * 32)); } return o; } } }' }
    $kb = [RdPbkdf2]::Derive([Text.Encoding]::UTF8.GetBytes($pass), $salt, 600000, 48)
  }
  $aes = [Security.Cryptography.Aes]::Create()
  $aes.Key = [byte[]]$kb[0..31]; $aes.IV = [byte[]]$kb[32..47]
  $ct = [byte[]]$raw[16..($raw.Length - 1)]
  $bad = 'That passphrase did not work. Run this again and type it carefully - capital letters matter.'
  try { $txt = [Text.Encoding]::UTF8.GetString($aes.CreateDecryptor().TransformFinalBlock($ct, 0, $ct.Length)) }
  catch { throw $bad }
  if (-not $txt.StartsWith('ok:', [StringComparison]::Ordinal)) { throw $bad }
  $txt.Substring(3)
}
# FIRSTBOOT/SYSTEM runs can start before the network is fully up, so retry a few times.
function Get-File($url, $out) {
  for ($i = 1; ; $i++) {
    try { Invoke-WebRequest -UseBasicParsing $url -OutFile $out; return }
    catch { if ($i -ge 3) { throw }; Start-Sleep 10 }
  }
}
function Say($msg) { Write-Host ''; Write-Host "==> $msg" -ForegroundColor Cyan }
# Runs rustdesk.exe with a time limit and returns its stdout. Exit code -> $script:RdExit (-1 = no answer in time),
# stderr -> $script:RdErr (kept out of the result: a warning there must not count as a setting's value).
# Never "& $rd ... | Out-String": when RustDesk leaves a process behind (--install-service opened its window
# under SYSTEM at FIRSTBOOT, 2026-11-17), that process keeps the output pipe open and the call never returns.
# Output goes to its own files instead, read with sharing because a leftover process may still hold them.
function Invoke-Rd([string[]]$RdArgs, [int]$Seconds = 30) {
  $id = [guid]::NewGuid(); $o = "$tmp\rd-$id.out"; $e = "$tmp\rd-$id.err"
  # Not Start-Process: PowerShell module logging (event 4103, if a policy turns it on) records cmdlet
  # arguments, and one of these is the password. A .NET start isn't logged, and each value reaches cmd.exe in
  # an environment variable, quoted, so it is never part of any text PowerShell logs. Output goes to files
  # through cmd, not pipes, so a process RustDesk leaves behind can't hang us.
  $si = New-Object Diagnostics.ProcessStartInfo
  $si.FileName = "$env:SystemRoot\System32\cmd.exe"; $si.UseShellExecute = $false; $si.CreateNoWindow = $true
  $si.EnvironmentVariables['RDX'] = $rd; $si.EnvironmentVariables['RDO'] = $o; $si.EnvironmentVariables['RDE'] = $e
  $parts = for ($i = 0; $i -lt $RdArgs.Count; $i++) {
    if ($RdArgs[$i]) { $si.EnvironmentVariables["RDA$i"] = $RdArgs[$i]; "`"%RDA$i%`"" } else { '""' }   # unset %X% stays literal
  }
  # cmd fills in every %X% when it reads the line, so the "set" commands then clear them all before rustdesk.exe
  # starts: nothing it (or anything it launches) inherits holds the password.
  $clear = ($si.EnvironmentVariables.Keys | Where-Object { $_ -match '^RD(X|O|E|A\d+)$' } | ForEach-Object { "set `"$_=`" & " }) -join ''
  $si.Arguments = '/d /v:off /s /c "' + $clear + '"%RDX%" ' + ($parts -join ' ') + ' >"%RDO%" 2>"%RDE%""'
  $p = [Diagnostics.Process]::Start($si)
  if (-not $p.WaitForExit($Seconds * 1000)) {
    try { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $p.Id 2>&1 | Out-Null } catch {}   # cmd + rustdesk.exe; best effort
    $script:RdExit = -1; $script:RdErr = "RustDesk $($RdArgs[0]) did not answer within $Seconds seconds"
    return ''
  }
  $script:RdExit = $p.ExitCode
  # A file we cannot read is an error, not an empty answer ("silent = success" below would be fooled).
  $txt = foreach ($f in $o, $e) {
    $s = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite, Delete')
    try { (New-Object IO.StreamReader($s)).ReadToEnd() } finally { $s.Dispose() }
  }
  $script:RdErr = $txt[1]
  $txt[0]
}

$tmp = New-Item -ItemType Directory (Join-Path $env:TEMP ([guid]::NewGuid()))
try {
  if ($P.BRAND_NAME) {
    $bar = '=================================================================='
    Write-Host $bar -ForegroundColor $P.CONSOLE_COLOR
    Write-Host ('  ' + $P.BRAND_NAME + $(if ($P.TAGLINE) { '  -  ' + $P.TAGLINE })) -ForegroundColor White
    Write-Host $bar -ForegroundColor $P.CONSOLE_COLOR
  }
  Write-Host "Installer $($P.INSTALLER_VERSION) - RustDesk $($P.VERSION)"
  Write-Host 'This sets up RustDesk so __HELPER__ can help you with this computer. It takes a few minutes.'
  # ACCESS: password (passphrase-locked password, also the default when unset), click (no password; each
  # connection is accepted by a click here), embedded (password stored in this file; no passphrase).
  $mode = $P.ACCESS
  $click = $mode -eq 'click'
  if ($click) {
    # No secrets in this installer. A random password nobody knows (also replacing any older known one);
    # it only lets us confirm the service took the settings. Connections must be accepted by a click.
    $rb = [byte[]]::new(24); [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($rb)
    $pw = [Convert]::ToBase64String($rb) -replace '[+/=]', 'x'
    $pass = $null
  } elseif ($mode -eq 'embedded') {
    # The password sits in the launcher part of the .cmd (a "rem RDPW=" line), outside this script's own text,
    # so PowerShell's script block logging (event 4104, on by default for some scripts) never records it.
    # .NET calls only: module logging (4103) records cmdlet input and output, e.g. Select-String's matched line.
    $m = if ($env:RDSELF) { [regex]::Match([IO.File]::ReadAllText($env:RDSELF), '(?m)^rem RDPW=([A-Za-z0-9+/=]+)\s*$') }
    if (-not ($m -and $m.Success)) { throw 'This setup file is incomplete. Ask __HELPER__ for a new one.' }
    $pw = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Groups[1].Value))
    $pass = $null
  } else {
    Say 'First, the unlock passphrase'
    # $env:RD_UNLOCK skips the prompt (unattended/RMM use).
    $pass = if ($env:RD_UNLOCK) { $env:RD_UNLOCK } else { [Net.NetworkCredential]::new('', (Read-Host 'Type the passphrase __HELPER__ gave you (you will see * as you type), then press Enter' -AsSecureString)).Password }
    Remove-Item Env:RD_UNLOCK -ErrorAction SilentlyContinue   # keep it out of child processes (Tailscale, msiexec, RustDesk)
  }
  # Typing is done: turn off QuickEdit, or one click in this window (title "Select ...") silently pauses the
  # install until a key is pressed. Restored in finally. No console (RMM/SYSTEM) = skipped, nothing compiled.
  $qe = $null
  if (-not [Console]::IsInputRedirected) {
    try {
      Add-Type -Namespace RdCon -Name K32 -MemberDefinition '[DllImport("kernel32.dll")] public static extern System.IntPtr GetStdHandle(int h); [DllImport("kernel32.dll")] public static extern bool GetConsoleMode(System.IntPtr h, out uint m); [DllImport("kernel32.dll")] public static extern bool SetConsoleMode(System.IntPtr h, uint m);'
      $qh = [RdCon.K32]::GetStdHandle(-10); $qm = [uint32]0
      if ([RdCon.K32]::GetConsoleMode($qh, [ref]$qm) -and [RdCon.K32]::SetConsoleMode($qh, [uint32](($qm -band 0xFFFFFFBF) -bor 0x80))) { $qe = $qm }   # -QUICK_EDIT +EXTENDED_FLAGS
    } catch {}
  }
  # Decrypt after QuickEdit is off: a click during the slow key derivation would otherwise pause it.
  if ($null -ne $pass) { $pw = Unlock $P.PASSWORD_ENC $pass }
  # Windows PowerShell mangles " and \ in native arguments, which would silently set a different password.
  if ($pw -match '["\\]') { throw 'The RustDesk password contains " or \, which Windows cannot pass to RustDesk. Ask __HELPER__ for a new installer.' }
  $ver = $P.VERSION

  # --- Tailscale ---
  if ($P.TAILSCALE -ne 'none') {
    Say 'Setting up the secure connection (Tailscale)'
    $ts = "$pf\Tailscale\tailscale.exe"
    if (-not (Test-Path $ts)) {
      $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
      Get-File "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi" "$tmp\ts.msi"
      # "latest" has no fixed hash, so check it is really signed by Tailscale before running it as admin.
      $sig = Get-AuthenticodeSignature "$tmp\ts.msi"
      if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '(^|, )O="?Tailscale Inc\.?"?(,|$)') { throw 'The Tailscale download did not pass its safety check. Try again later.' }
      $m = Start-Process msiexec -ArgumentList "/i `"$tmp\ts.msi`" /qn TS_NOLAUNCH=true" -Wait -PassThru
      if ($m.ExitCode -notin 0, 3010) { throw "Tailscale did not install (error $($m.ExitCode))." }
    }
    # With 'Stop', any stderr line from tailscale (e.g. tailscaled still starting) would be fatal.
    $ErrorActionPreference = 'Continue'
    & $ts status *> $null
    $st = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    if ($st -ne 0) {
      # tailscale writes the login link and its errors to stderr. With 'Stop', Windows PowerShell turns the first
      # stderr line into a fatal error whenever output is captured (RMM, a log file), so print it as plain text.
      $ErrorActionPreference = 'Continue'
      if ($P.TAILSCALE -eq 'key') {
        [IO.File]::WriteAllText("$tmp\k", (Unlock $P.TS_AUTHKEY_ENC $pass))  # not Set-Content: module logging would record the key
        & $ts up --unattended "--auth-key=file:$tmp\k" 2>&1 | ForEach-Object { Write-Host $(if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { $_ }) }
      } else {
        Write-Host 'A web link will appear below. Send it to __HELPER__ (a photo of this window is fine) and wait here.'
        Write-Host 'This continues by itself once __HELPER__ opens the link.'
        & $ts up --unattended 2>&1 | ForEach-Object { Write-Host $(if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { $_ }) }
      }
      $code = $LASTEXITCODE
      $ErrorActionPreference = 'Stop'
      if ($code -ne 0) { throw 'Tailscale could not connect (the error is just above).' }
    }
  }

  $pass = $null   # every secret is decrypted by now

  # --- RustDesk ---
  # The real OS architecture, even from a 32-bit PowerShell on 64-bit Windows. RustDesk ships 64-bit only here.
  $osarch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
  if ($osarch -notin 'AMD64', 'ARM64') { throw 'This computer runs 32-bit Windows, which this setup does not support. Tell __HELPER__.' }
  $rdarch = if ($osarch -eq 'ARM64') { 'aarch64' } else { 'x86_64' }
  $want = if ($rdarch -eq 'aarch64') { $P.SHA_EXE_ARM64 } else { $P.SHA_EXE_X64 }
  # UPGRADE=latest: use the newest RustDesk release, checked against the SHA-256 GitHub publishes for it.
  # Any problem (offline, rate limit, odd tag, no digest) quietly keeps the version stamped in at build time.
  if ($P.UPGRADE -eq 'latest') {
    try {
      $rel = Invoke-RestMethod -UseBasicParsing -TimeoutSec 20 -Headers @{ 'User-Agent' = 'rustdesk-client-installer' } 'https://api.github.com/repos/rustdesk/rustdesk/releases/latest'
      $tag = [string]$rel.tag_name
      $asset = @($rel.assets | Where-Object { $_.name -eq "rustdesk-$tag-$rdarch.exe" })
      # Only a release out for a week (a broken day-one release usually gets replaced by then).
      if ($tag -match '^\d+(\.\d+){1,3}$' -and $asset.Count -eq 1 -and [datetime]$rel.published_at -lt (Get-Date).AddDays(-7) -and
          [string]$asset[0].digest -match '^sha256:([0-9a-fA-F]{64})$' -and [version]$tag -gt [version]$ver) {
        $ver = $tag; $want = $Matches[1]
      }
    } catch { }
  }
  $rd = "$pf\RustDesk\rustdesk.exe"
  # An existing RustDesk service running from somewhere else would keep running the old copy and settings.
  $svc = Get-CimInstance Win32_Service -Filter "Name='RustDesk'" -ErrorAction SilentlyContinue
  if ($svc -and $svc.PathName -notlike "*$rd*") { throw "RustDesk is already installed in an unusual place ($($svc.PathName)). Tell __HELPER__." }
  # Installed version without the "+build" suffix.
  $have = $null
  if (Test-Path $rd) {
    try { $have = [version](((Get-Item $rd).VersionInfo.ProductVersion -split '\+')[0]) }
    catch { throw "Could not tell which RustDesk version is installed ($((Get-Item $rd).VersionInfo.ProductVersion)). Tell __HELPER__." }
  }
  if ($have -and $have -ge [version]$ver) {
    Say "RustDesk $have is already installed and up to date - only updating its settings."
  } else {
    Say $(if ($have) { "Updating RustDesk $have to $ver (about a minute). A RustDesk window may pop up - leave it alone." } else { 'Downloading and installing RustDesk (about a minute). A RustDesk window may pop up - leave it alone.' })
    Get-File "https://github.com/rustdesk/rustdesk/releases/download/$ver/rustdesk-$ver-$rdarch.exe" "$tmp\rd.exe"
    if (-not $want -or (Get-FileHash "$tmp\rd.exe" -Algorithm SHA256).Hash -ne $want) { throw 'The RustDesk download did not pass its safety check. Try again later.' }
    # No -Wait: the installer leaves RustDesk running, so -Wait would never return.
    Start-Process "$tmp\rd.exe" -ArgumentList '--silent-install'
    # Wait for this version, not just any rustdesk.exe: an upgrade starts with the old one already there.
    $ok = { (Test-Path $rd) -and (Get-Item $rd).VersionInfo.ProductVersion -match "^$([regex]::Escape($ver))(\+|$)" }
    for ($i = 0; $i -lt 60 -and -not (& $ok); $i++) { Start-Sleep 2 }
    if (-not (& $ok)) { throw "RustDesk $ver install did not finish in 2 minutes" }
  }
  # The installer registers the service itself, a moment after rustdesk.exe shows the new version (RustDesk
  # 1.5.1 is slower here than 1.5.0 was), so wait for it before registering it ourselves.
  for ($i = 0; $i -lt 30 -and -not (Get-Service RustDesk -ErrorAction SilentlyContinue); $i++) { Start-Sleep 2 }
  if (-not (Get-Service RustDesk -ErrorAction SilentlyContinue)) {
    # Plain Start-Process, no redirection: this one leaves a process running, which must not inherit our handles.
    $p = Start-Process $rd -ArgumentList '--install-service' -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit(60000)) { try { $p.Kill() } catch {} }
    for ($i = 0; $i -lt 15 -and -not (Get-Service RustDesk -ErrorAction SilentlyContinue); $i++) { Start-Sleep 2 }
    if (-not (Get-Service RustDesk -ErrorAction SilentlyContinue)) { throw 'RustDesk installed but its service could not be registered.' }
  }
  Say 'Applying settings'
  # An embedded password may be weak, so it goes in only after every setting below is confirmed: until then a
  # random unknown one stands in, and a failure part-way never leaves it active on old (e.g. public) servers.
  $probe = $pw
  if ($mode -eq 'embedded') {
    $rb = [byte[]]::new(24); [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($rb)
    $probe = [Convert]::ToBase64String($rb) -replace '[+/=]', 'x'
  }
  # RustDesk exits 0 even when a setting fails. Only "Done!" proves the password reached the running service,
  # so retry while it starts, and do it first so the options below also go to the service, not a stray file.
  for ($i = 0; $i -lt 15; $i++) {
    # .Start() returns at once; Start-Service can wait forever on a service stuck starting. The loop bounds it.
    try { (Get-Service RustDesk).Start() } catch {}   # the installer may still be registering it; retried here
    $out = Invoke-Rd @('--password', $probe)
    if ($out -match 'Done!') { break }
    Start-Sleep 2
  }
  if ($out -notmatch 'Done!') { throw "RustDesk did not take its settings: $out $script:RdErr" }
  # Blank = clear, so switching to a profile with public servers or no key drops the old values. Silent = success.
  # An empty value becomes "" on the command line (Invoke-Rd quotes every argument).
  # approve-mode first: 'click' = only a click on this computer lets anyone in; blank = RustDesk's default
  # (password or click). Profiles without ACCESS leave whatever this computer already has.
  $opts = [ordered]@{}
  if ($mode) { $opts['approve-mode'] = $(if ($click) { 'click' } else { '' }) }
  # verification-method blank = both one-time and permanent passwords work (a computer set to one-time only
  # would ignore the permanent password).
  if ($mode -and -not $click) { $opts['verification-method'] = '' }
  $opts['custom-rendezvous-server'] = $P.ID_SERVER; $opts['relay-server'] = $P.RELAY_SERVER; $opts['key'] = $P.KEY
  foreach ($o in $opts.GetEnumerator()) {
    $out = Invoke-Rd @('--option', $o.Key, "$($o.Value)")
    if ($script:RdExit -or $out.Trim()) { throw "RustDesk did not take setting $($o.Key): $out $script:RdErr" }
    # Read it back too: RustDesk can drop a write without saying so, and can lag a moment after a change.
    for ($r = 0; $r -lt 5; $r++) {
      $got = (Invoke-Rd @('--option', $o.Key)).Trim()
      if (-not $script:RdExit -and $got -ceq "$($o.Value)") { break }
      Start-Sleep 1
    }
    if ($script:RdExit -or $got -cne "$($o.Value)") { throw "RustDesk did not keep setting $($o.Key)" }
  }
  # Ask the service once more (this also sets the real password): if it stopped answering mid-way, the
  # options above went to a local file instead.
  if ((Invoke-Rd @('--password', $pw)) -notmatch 'Done!') { throw 'RustDesk stopped answering while taking its settings.' }
  # The server can reject a reused ID (e.g. a reimaged PC) and RustDesk then picks a new one,
  # so give it time to register before reporting.
  Start-Sleep 20
  $id = (Invoke-Rd @('--get-id')).Trim()
  if ($script:RdExit -or $id -notmatch '^\d+$') { $id = '(open RustDesk and read the number under "Your ID")' }
  # Branded shortcut last (RustDesk's own installer writes its shortcuts asynchronously) and never fatal.
  if ($P.ICON_B64) {
    try {
      # Windows caches icons by path, so the file name carries a hash of the icon: a new icon gets a new path.
      $icob = [Convert]::FromBase64String($P.ICON_B64)
      $icoh = (Get-FileHash -InputStream ([IO.MemoryStream]::new($icob)) -Algorithm SHA256).Hash.Substring(0, 8).ToLower()
      $ico = "$pf\RustDesk\$($P.BRAND)-support-$icoh.ico"
      [IO.File]::WriteAllBytes($ico, $icob)
      $shell = New-Object -ComObject WScript.Shell
      foreach ($dir in "$env:PUBLIC\Desktop", "$env:ProgramData\Microsoft\Windows\Start Menu\Programs\RustDesk") {
        if (-not (Test-Path $dir)) { continue }
        $lnk = $shell.CreateShortcut("$dir\$($P.BRAND_NAME).lnk")
        $lnk.TargetPath = $rd; $lnk.IconLocation = "$ico,0"; $lnk.Save()
      }
      Remove-Item "$env:PUBLIC\Desktop\RustDesk.lnk" -ErrorAction SilentlyContinue
    } catch { Write-Host "(Could not add the $($P.BRAND_NAME) shortcut. RustDesk still works.)" -ForegroundColor Yellow }
  }
  Write-Host ''
  Write-Host '==================================================================' -ForegroundColor Green
  Write-Host "  ALL DONE. Tell __HELPER__ this number:  $id" -ForegroundColor Green
  Write-Host '==================================================================' -ForegroundColor Green
  if ($click) { Write-Host 'When __HELPER__ connects, a RustDesk box pops up here: click Accept to let them in.' -ForegroundColor Green }
  # This file holds the password, so it removes itself once its window is closed (deleting it while cmd.exe
  # still reads it makes cmd print "The batch file cannot be found"). A hidden helper waits for that cmd.exe.
  # BEGIN embedded-only (build.sh removes this block from every other ACCESS mode)
  if ($mode -eq 'embedded' -and $env:RDSELF) {
    try {
      $cmdpid = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID").ParentProcessId
      $f = $env:RDSELF -replace "'", "''"
      # Retries a few times in case something (antivirus, an open preview) briefly holds the file.
      $del = "Wait-Process -Id $cmdpid -ErrorAction SilentlyContinue; for (`$i = 0; `$i -lt 10 -and (Test-Path -LiteralPath '$f'); `$i++) { Remove-Item -LiteralPath '$f' -Force -ErrorAction SilentlyContinue; Start-Sleep 3 }"
      Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($del)))
      Write-Host '(This setup file should delete itself when you close this window. If it is still in Downloads afterwards, delete it - you will not need it again.)'
    } catch { Write-Host '(Please delete this setup file from Downloads now. You will not need it again.)' -ForegroundColor Yellow }
  }
  # END embedded-only
  Write-Host 'You can close this window now.'
} catch {
  Write-Host ''
  Write-Host '*** SOMETHING WENT WRONG. Take a photo of this window and send it to __HELPER__. ***' -ForegroundColor Red
  Write-Host "*** $($_.Exception.Message)" -ForegroundColor Red
  exit 1
} finally {
  # QuickEdit back on so the ID above can be selected and copied.
  if ($null -ne $qe) { try { [void][RdCon.K32]::SetConsoleMode($qh, [uint32]($qe -bor 0x80)) } catch {} }
  # The RustDesk installer may still be running from here; a leftover temp folder must not fail the install.
  Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

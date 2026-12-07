# RustDesk (+ Tailscale) installer for Windows. People double-click Install-RustDesk-Windows.cmd,
# which wraps this. Admins/RMM:  powershell -ExecutionPolicy Bypass -File install-windows.ps1
# Built by build.sh: the profile below is stamped in, secrets are encrypted. Keep this file ASCII.
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# Windows 10's PowerShell 5.1 can default to TLS 1.0/1.1, which GitHub refuses.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$P = @'
__PROFILE__
'@ | ConvertFrom-StringData

# Decrypts `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 -a` output (see make.sh).
function Unlock([string]$b64, [string]$pass) {
  $raw = [Convert]::FromBase64String($b64)
  $kdf = [Security.Cryptography.Rfc2898DeriveBytes]::new($pass, [byte[]]$raw[8..15], 600000, [Security.Cryptography.HashAlgorithmName]::SHA256)
  $kb = $kdf.GetBytes(48)
  $aes = [Security.Cryptography.Aes]::Create()
  $aes.Key = [byte[]]$kb[0..31]; $aes.IV = [byte[]]$kb[32..47]
  $ct = [byte[]]$raw[16..($raw.Length - 1)]
  $bad = 'That passphrase did not work. Run this again and type it carefully - capital letters matter.'
  try { $txt = [Text.Encoding]::UTF8.GetString($aes.CreateDecryptor().TransformFinalBlock($ct, 0, $ct.Length)) }
  catch { throw $bad }
  if (-not $txt.StartsWith('ok:', [StringComparison]::Ordinal)) { throw $bad }
  $txt.Substring(3)
}
function Say($msg) { Write-Host ''; Write-Host "==> $msg" -ForegroundColor Cyan }

$tmp = New-Item -ItemType Directory (Join-Path $env:TEMP ([guid]::NewGuid()))
try {
  if ($P.BRAND_NAME) {
    $bar = '=================================================================='
    Write-Host $bar -ForegroundColor $P.CONSOLE_COLOR
    Write-Host ('  ' + $P.BRAND_NAME + $(if ($P.TAGLINE) { '  -  ' + $P.TAGLINE })) -ForegroundColor White
    Write-Host $bar -ForegroundColor $P.CONSOLE_COLOR
  }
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
    $m = if ($env:RDSELF) { Select-String -LiteralPath $env:RDSELF -Pattern '^rem RDPW=([A-Za-z0-9+/=]+)\s*$' | Select-Object -First 1 }
    if (-not $m) { throw 'This setup file is incomplete. Ask __HELPER__ for a new one.' }
    $pw = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Matches[0].Groups[1].Value))
    $pass = $null
  } else {
    Say 'First, the unlock passphrase'
    # $env:RD_UNLOCK skips the prompt (unattended/RMM use).
    $pass = if ($env:RD_UNLOCK) { $env:RD_UNLOCK } else { [Net.NetworkCredential]::new('', (Read-Host 'Type the passphrase __HELPER__ gave you (you will see * as you type), then press Enter' -AsSecureString)).Password }
    Remove-Item Env:RD_UNLOCK -ErrorAction SilentlyContinue   # keep it out of child processes (Tailscale, msiexec, RustDesk)
    $pw = Unlock $P.PASSWORD_ENC $pass
  }
  # Windows PowerShell mangles " and \ in native arguments, which would silently set a different password.
  if ($pw -match '["\\]') { throw 'The RustDesk password contains " or \, which Windows cannot pass to RustDesk. Ask __HELPER__ for a new installer.' }
  $ver = $P.VERSION

  # --- Tailscale ---
  if ($P.TAILSCALE -ne 'none') {
    Say 'Setting up the secure connection (Tailscale)'
    $ts = "$env:ProgramFiles\Tailscale\tailscale.exe"
    if (-not (Test-Path $ts)) {
      $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
      Invoke-WebRequest -UseBasicParsing "https://pkgs.tailscale.com/stable/tailscale-setup-latest-$arch.msi" -OutFile "$tmp\ts.msi"
      # "latest" has no fixed hash, so check it is really signed by Tailscale before running it as admin.
      $sig = Get-AuthenticodeSignature "$tmp\ts.msi"
      if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '(^|, )O="?Tailscale Inc\.?"?(,|$)') { throw 'The Tailscale download did not pass its safety check. Try again later.' }
      $m = Start-Process msiexec -ArgumentList "/i `"$tmp\ts.msi`" /qn TS_NOLAUNCH=true" -Wait -PassThru
      if ($m.ExitCode -notin 0, 3010) { throw "Tailscale did not install (error $($m.ExitCode))." }
    }
    & $ts status *> $null
    if ($LASTEXITCODE -ne 0) {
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
  # Native Program Files even from a 32-bit PowerShell (where $env:ProgramFiles is the x86 folder).
  $pf = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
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
    Invoke-WebRequest -UseBasicParsing "https://github.com/rustdesk/rustdesk/releases/download/$ver/rustdesk-$ver-$rdarch.exe" -OutFile "$tmp\rd.exe"
    if (-not $want -or (Get-FileHash "$tmp\rd.exe" -Algorithm SHA256).Hash -ne $want) { throw 'The RustDesk download did not pass its safety check. Try again later.' }
    # No -Wait: the installer leaves RustDesk running, so -Wait would never return.
    Start-Process "$tmp\rd.exe" -ArgumentList '--silent-install'
    # Wait for this version, not just any rustdesk.exe: an upgrade starts with the old one already there.
    $ok = { (Test-Path $rd) -and (Get-Item $rd).VersionInfo.ProductVersion -match "^$([regex]::Escape($ver))(\+|$)" }
    for ($i = 0; $i -lt 60 -and -not (& $ok); $i++) { Start-Sleep 2 }
    if (-not (& $ok)) { throw "RustDesk $ver install did not finish in 2 minutes" }
  }
  if (-not (Get-Service RustDesk -ErrorAction SilentlyContinue)) { & $rd --install-service | Out-Null; Start-Sleep 5 }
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
    $out = & $rd --password $probe | Out-String
    if ($out -match 'Done!') { break }
    Start-Sleep 2
  }
  if ($out -notmatch 'Done!') { throw "RustDesk did not take its settings: $out" }
  # Blank = clear, so switching to a profile with public servers or no key drops the old values. Silent = success.
  # '""' because Windows PowerShell drops a plain '' argument.
  # approve-mode first: 'click' = only a click on this computer lets anyone in; blank = RustDesk's default
  # (password or click). Profiles without ACCESS leave whatever this computer already has.
  $opts = [ordered]@{}
  if ($mode) { $opts['approve-mode'] = $(if ($click) { 'click' } else { '' }) }
  # verification-method blank = both one-time and permanent passwords work (a computer set to one-time only
  # would ignore the permanent password).
  if ($mode -and -not $click) { $opts['verification-method'] = '' }
  $opts['custom-rendezvous-server'] = $P.ID_SERVER; $opts['relay-server'] = $P.RELAY_SERVER; $opts['key'] = $P.KEY
  foreach ($o in $opts.GetEnumerator()) {
    $out = & $rd --option $o.Key $(if ($o.Value) { $o.Value } else { '""' }) | Out-String
    if ($LASTEXITCODE -or $out.Trim()) { throw "RustDesk did not take setting $($o.Key): $out" }
    # Read it back too: RustDesk can drop a write without saying so, and can lag a moment after a change.
    for ($r = 0; $r -lt 5; $r++) {
      $got = (& $rd --option $o.Key | Out-String).Trim()
      if (-not $LASTEXITCODE -and $got -ceq "$($o.Value)") { break }
      Start-Sleep 1
    }
    if ($LASTEXITCODE -or $got -cne "$($o.Value)") { throw "RustDesk did not keep setting $($o.Key)" }
  }
  # Ask the service once more (this also sets the real password): if it stopped answering mid-way, the
  # options above went to a local file instead.
  if ((& $rd --password $pw | Out-String) -notmatch 'Done!') { throw 'RustDesk stopped answering while taking its settings.' }
  # The server can reject a reused ID (e.g. a reimaged PC) and RustDesk then picks a new one,
  # so give it time to register before reporting.
  Start-Sleep 20
  $id = (& $rd --get-id | Out-String).Trim()
  if (-not $id) { $id = '(open RustDesk and read the number under "Your ID")' }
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
  Write-Host 'You can close this window now.'
} catch {
  Write-Host ''
  Write-Host '*** SOMETHING WENT WRONG. Take a photo of this window and send it to __HELPER__. ***' -ForegroundColor Red
  Write-Host "*** $($_.Exception.Message)" -ForegroundColor Red
  exit 1
} finally {
  Remove-Item $tmp -Recurse -Force
}

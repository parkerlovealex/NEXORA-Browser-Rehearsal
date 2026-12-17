# NEXORA - Stage 6E rehearsal rig (R1 2.3.0 -> R2 2.3.1, Windows runner)
#
# Runs on a disposable windows-latest runner against the rehearsal
# channel only (endpoint + signing key overlaid by overlay.py at build
# time; this rig never sees production update trust). R2 is ALREADY
# published as the rehearsal repo's latest release before this rig
# starts, so the app's genuine background check (first check ~8 s
# after launch, download-first, then prompt) may stage the update at
# any point during setup. The rig handles whatever state it finds and
# records which path happened; it never seeds or fakes staging state.
#
# Phases (fail-fast; notes.txt + screenshots + state copies throughout):
#   1 install R1 silently, first launch online (first-run gate),
#     health 2.3.0, create two controlled profiles through the local
#     API (one with a manual UA override), baseline hashes.
#   2 Settings -> Updates: wait/trigger until 2.3.1 is downloaded,
#     verified and staged ("Update 2.3.1 is ready to install", or the
#     deferred wording if the background prompt was already answered
#     with Later during setup); running version still 2.3.0.
#   3 Later (unless already deferred), ordinary quit (nothing
#     installs), relaunch: deferral + staged package restored, the
#     card shows the deferred wording.
#   4 Restart now from the card + its confirmation modal; observe the
#     passive installer and the relaunch until health reports 2.3.1.
#     Installer launch is recorded separately from completion; the
#     rig never force-kills anything in this phase except after the
#     phase timeout has already failed the run.
#   5 R2 running: health/FileVersion 2.3.1, profiles/settings/catalog
#     preserved against the phase-1 baseline (diffs listed, volatile
#     fields named), staging cleaned up after confirmation, shortcut
#     present, Updates card up to date.
#   6 summary.json with per-phase results/timings/hashes; exit 0 only
#     if every assertion passed.
#
# UI labels are the app's en i18n strings (settings.updates.*,
# launcherUpdate.*) read from source at the pinned commit. UIA helpers
# are copied/adapted from the windows-update-staging and
# windows-profile-integration rigs (enumeration, never name-condition
# search: this app's WebView2 UIA provider does not match those).
#
# Secrets: settings.json holds the local API signing secret. The rig
# reads it only to mint a JWT in memory; it is never logged, never
# copied into evidence (settings evidence is a redacted field dump +
# hash), and the token is never logged either.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$SetupExe,
  [string]$EvidenceDir = (Join-Path $env:RUNNER_TEMP 'rehearsal-evidence'),
  [string]$R1Version = '2.3.0',
  [string]$R2Version = '2.3.1'
)
$ErrorActionPreference = 'Stop'
$ev = $EvidenceDir
New-Item -ItemType Directory -Force $ev | Out-Null
$notes = Join-Path $ev 'notes.txt'
$script:phases = @()
$script:summary = [ordered]@{
  rig = 'stage6e-rehearsal'; r1 = $R1Version; r2 = $R2Version
  started_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  result = 'running'; error = $null; phases = @()
  prompt_deferred_during_setup = $false
  installer_observations = @(); hashes = [ordered]@{}
}
function Note($msg) {
  $line = "[$(Get-Date -Format HH:mm:ss)] $msg"
  Write-Host $line
  Add-Content $notes $line
}
function Fail($msg) {
  Note "FAIL: $msg"
  Write-Host "::error::$msg"
  throw $msg
}
function Run-Phase($name, $body) {
  $t0 = Get-Date
  Note "=== PHASE $name START ==="
  try {
    & $body
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $script:phases += [ordered]@{ name = $name; status = 'pass'; seconds = $secs }
    Note "=== PHASE $name PASS (${secs}s) ==="
  } catch {
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $script:phases += [ordered]@{ name = $name; status = 'fail'; seconds = $secs; error = "$($_.Exception.Message)" }
    Note "=== PHASE $name FAIL (${secs}s): $($_.Exception.Message) ==="
    throw
  }
}

# ---------- paths ----------
$exe = Join-Path $env:LOCALAPPDATA 'NEXORA Browser\nexora-browser.exe'
$appData = Join-Path $env:APPDATA 'nexora-browser'
$settingsPath = Join-Path $appData 'settings.json'
$profilesDir = Join-Path $appData 'profiles'
$stagingDir = Join-Path $appData 'update-staging'
$stateFile = Join-Path $stagingDir 'state.json'
$catalogDir = Join-Path $appData 'catalog-store'

# ---------- process / window helpers (profile-rig pattern) ----------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win32 {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
}
'@
function Force-Stop-App($why) {
  # Setup/cleanup only. Never used to end the install phase.
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue
  if ($p) { $p | Stop-Process -Force -ErrorAction SilentlyContinue; Note "app force-stopped ($why)" }
  Get-Process 'msedgewebview2' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep 2
}
function Quit-App-Normal($label) {
  # The genuine ordinary quit: close the main window and wait for the
  # process to end by itself. The rig sets minimize_to_tray=false in
  # phase 1, so CloseMainWindow is a quit, not a hide-to-tray. No
  # force here: if the app does not exit, that is a finding.
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $p) { Fail "${label}: no app window to quit" }
  $p.CloseMainWindow() | Out-Null
  $deadline = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $deadline) {
    if (-not (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)) {
      Note "${label}: app exited on ordinary quit"
      Start-Sleep 2
      return
    }
    Start-Sleep 2
  }
  Save-Shot "fail-quit-$label.png"
  Fail "${label}: app did not exit within 90s of an ordinary quit"
}
function Activate-App {
  for ($i = 0; $i -lt 30; $i++) {
    $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if ($p) {
      [Win32]::ShowWindow($p.MainWindowHandle, 3) | Out-Null
      [Win32]::SetForegroundWindow($p.MainWindowHandle) | Out-Null
      Start-Sleep 1
      return $true
    }
    Start-Sleep 1
  }
  return $false
}
function Save-Shot($name) {
  try {
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $bounds.Width, $bounds.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
    $bmp.Save((Join-Path $ev $name), [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    Note "screenshot saved: $name"
  } catch { Note "screenshot failed ($name): $($_.Exception.Message)" }
}
function Get-Health {
  try {
    $h = Invoke-RestMethod 'http://127.0.0.1:40325/health' -TimeoutSec 3
    if ($h.ok) { return $h }
  } catch {}
  return $null
}
function Wait-Health($seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    $h = Get-Health
    if ($h) { return $h }
    Start-Sleep 2
  }
  return $null
}
function Get-ExeVersion {
  if (-not (Test-Path $exe)) { return $null }
  try {
    $v = (Get-Item $exe).VersionInfo.FileVersion
    if (-not $v) { return $null }
    $parts = @($v.Trim() -split '\.')
    while ($parts.Count -lt 3) { $parts += '0' }
    return ($parts[0..2] -join '.')
  } catch { return $null }
}
function Assert-HealthVersion($expect, $label) {
  $h = Wait-Health 60
  if (-not $h) { Fail "${label}: health endpoint did not answer" }
  Note "${label}: health name=$($h.name) version=$($h.version)"
  if ($h.name -ne 'nexora-browser') { Fail "${label}: health name mismatch: $($h.name)" }
  if ($h.version -ne $expect) { Fail "${label}: health version $($h.version), expected $expect" }
  return $h
}

# ---------- UI Automation helpers (profile-rig pattern) ----------
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$AE = [System.Windows.Automation.AutomationElement]
function All-Elements($root) {
  return @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
}
function Get-Root {
  $best = $null; $bestCount = -1
  $procs = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 }
  foreach ($p in $procs) {
    try {
      $r = $AE::FromHandle($p.MainWindowHandle)
      if (-not $r) { continue }
      $c = (All-Elements $r).Count
      if ($c -gt $bestCount) { $best = $r; $bestCount = $c }
    } catch {}
  }
  return $best
}
function Find-ByName($root, $name) {
  $hits = @()
  if (-not $root) { return $hits }
  try { if ($root.Current.Name -eq $name) { $hits += $root } } catch {}
  foreach ($el in (All-Elements $root)) {
    try { if ($el.Current.Name -eq $name) { $hits += $el } } catch {}
  }
  return $hits
}
function Dump-Tree($file) {
  $root = Get-Root
  if (-not $root) { Add-Content (Join-Path $ev $file) 'no app window'; return }
  $lines = @()
  foreach ($el in (All-Elements $root)) {
    try { $lines += "$($el.Current.ControlType.ProgrammaticName) | $($el.Current.Name)" } catch {}
    if ($lines.Count -gt 3000) { break }
  }
  $lines | Set-Content (Join-Path $ev $file)
  Note "UIA tree dumped: $file ($($lines.Count) elements)"
  if ($lines.Count -le 200) { foreach ($l in $lines) { Note "tree: $l" } }
}
function Invoke-Element($el) {
  $pat = $null
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pat)) { $pat.Invoke(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pat)) { $pat.Select(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pat)) { $pat.Expand(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$pat)) { $pat.Toggle(); return $true } } catch {}
  try { if ($el.TryGetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern, [ref]$pat)) { $pat.DoDefaultAction(); return $true } } catch {}
  try {
    $r = $el.Current.BoundingRectangle
    if ($r.Width -gt 0 -and $r.Height -gt 0) {
      [Win32]::SetCursorPos([int]($r.X + $r.Width / 2), [int]($r.Y + $r.Height / 2)) | Out-Null
      Start-Sleep -Milliseconds 300
      [Win32]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
      [Win32]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
      return $true
    }
  } catch {}
  return $false
}
function Wait-Element($name, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $els = Find-ByName $root $name
      if ($els.Count -gt 0) { return $els[0] }
    }
    Start-Sleep 2
  }
  return $null
}
function Test-TextPresent($name) {
  $root = Get-Root
  if (-not $root) { return $false }
  return ((Find-ByName $root $name).Count -gt 0)
}
function Click-Button($name, $timeoutSec) {
  # First Button with this exact name in document order. On the
  # Updates page the app card precedes the catalog card, so a shared
  # label ('Check now') resolves to the app card's button.
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      foreach ($el in (All-Elements $root)) {
        try {
          if ($el.Current.Name -eq $name -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            if (Invoke-Element $el) { Note "clicked button: $name"; Start-Sleep 2; return $true }
          }
        } catch {}
      }
      # Fall back to any element with the name (tabs may not be Buttons).
      $els = Find-ByName $root $name
      if ($els.Count -gt 0 -and (Invoke-Element $els[0])) { Note "clicked: $name"; Start-Sleep 2; return $true }
    }
    Start-Sleep 2
  }
  Dump-Tree "uia-missing-$($name -replace '[^A-Za-z0-9]','_').txt"
  Save-Shot "fail-missing-$($name -replace '[^A-Za-z0-9]','_').png"
  Fail "UI element not found: $name"
}
function Click-ButtonAfterText($text, $buttonName, $timeoutSec) {
  # The modal's button, not the card's: first Button named $buttonName
  # that appears after the element named $text in document order.
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $seen = $false
      foreach ($el in (All-Elements $root)) {
        try {
          if ($el.Current.Name -eq $text) { $seen = $true; continue }
          if ($seen -and $el.Current.Name -eq $buttonName -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            if (Invoke-Element $el) { Note "clicked button after '$text': $buttonName"; Start-Sleep 2; return $true }
          }
        } catch {}
      }
    }
    Start-Sleep 2
  }
  Dump-Tree 'uia-modal-button-missing.txt'
  Save-Shot 'fail-modal-button.png'
  Fail "modal button not found: '$buttonName' after '$text'"
}
function Wait-Gate($budgetSeconds) {
  # First-run gate as one loop (update-staging rig): dismiss the
  # onboarding wizard if it is up; the gate has lifted when the
  # sidebar's Settings entry is present. The engine + fingerprint
  # library download happens behind this gate, online.
  $deadline = (Get-Date).AddSeconds($budgetSeconds)
  $wizSeen = $false
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $byName = @{}
      try { if ($root.Current.Name) { $byName[$root.Current.Name] = $root } } catch {}
      foreach ($el in (All-Elements $root)) {
        try { if ($el.Current.Name) { $byName[$el.Current.Name] = $el } } catch {}
      }
      if ($byName.ContainsKey('Welcome to NEXORA Browser')) {
        $wiz = $byName['Welcome to NEXORA Browser']
        if (-not $wizSeen) { Note 'onboarding wizard found - dismissing'; $wizSeen = $true }
        $btn = $null
        foreach ($el in (All-Elements $wiz)) {
          try { if ($el.Current.Name -eq 'Skip') { $btn = $el; break } } catch {}
        }
        if (-not $btn) {
          foreach ($el in (All-Elements $wiz)) {
            try { if ($el.Current.Name -eq 'Next') { $btn = $el; break } } catch {}
          }
        }
        if ($btn -and (Invoke-Element $btn)) { Note 'onboarding button clicked'; Start-Sleep 2 }
      }
      if ($byName.ContainsKey('Settings')) {
        Note 'first-run gate lifted (Settings reachable)'
        return $true
      }
    }
    Start-Sleep 3
  }
  return $false
}
function Dismiss-WhatsNew {
  if (Test-TextPresent "What$([char]0x2019)s new") {
    Note "What's new dialog present - closing"
    Save-Shot 'ui-whats-new.png'
    try { Click-ButtonAfterText "What$([char]0x2019)s new" 'Close' 30 | Out-Null } catch { Note "What's new close failed: $($_.Exception.Message)" }
    Start-Sleep 2
  }
}
function Dismiss-UpdatePromptIfPresent($label) {
  # The background prompt (launcherUpdate.title) asks Later / Restart
  # now once the package is staged. If it interrupts setup, answer
  # Later - the genuine user choice this rehearsal is about - and
  # record that phase 3's deferral already happened here.
  $title = "NEXORA Browser $R2Version is available"
  if (Test-TextPresent $title) {
    Note "${label}: background update prompt is up - answering Later"
    Save-Shot "ui-prompt-$label.png"
    Click-ButtonAfterText $title 'Later' 60 | Out-Null
    $script:summary.prompt_deferred_during_setup = $true
    Start-Sleep 3
    return $true
  }
  return $false
}
function Open-UpdatesCard($label) {
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window" }
  Dismiss-WhatsNew
  Dismiss-UpdatePromptIfPresent $label | Out-Null
  Click-Button 'Settings' 90 | Out-Null
  Click-Button 'Updates' 90 | Out-Null
  $el = Wait-Element 'Update status' 90
  if (-not $el) { Dump-Tree "uia-updates-open-fail-$label.txt"; Save-Shot "fail-updates-open-$label.png"; Fail "${label}: Updates card did not open" }
  Note "${label}: Settings -> Updates open"
}
function Refresh-UpdatesCard {
  # The app card reads native status on open only; bounce via About
  # to re-read it after the staged state moves underneath.
  try {
    Click-Button 'About' 30 | Out-Null
    Click-Button 'Updates' 30 | Out-Null
    Wait-Element 'Update status' 30 | Out-Null
  } catch { Note "updates card refresh failed: $($_.Exception.Message)" }
}

# ---------- staging state (read-only; the rig never writes it) ----------
function Read-State {
  if (-not (Test-Path $stateFile)) { return $null }
  try { return (Get-Content $stateFile -Raw | ConvertFrom-Json) } catch { return $null }
}
function Save-StateCopy($name) {
  if (Test-Path $stateFile) { Copy-Item $stateFile (Join-Path $ev $name) -Force }
  if (Test-Path $stagingDir) {
    Get-ChildItem $stagingDir | Select-Object Name, Length | Out-String | Set-Content (Join-Path $ev "$name.dir.txt")
  }
}
function Get-StagedPackagePath($state) {
  if (-not $state -or -not $state.staged) { return $null }
  $file = $state.staged.file
  if (-not $file) { $file = 'package.bin' }
  return (Join-Path $stagingDir $file)
}
function Assert-Staged($label) {
  $s = Read-State
  if (-not $s -or -not $s.staged) { Fail "${label}: nothing staged in state.json" }
  if ($s.staged.version -ne $R2Version) { Fail "${label}: staged version $($s.staged.version), expected $R2Version" }
  $pkg = Get-StagedPackagePath $s
  if (-not (Test-Path $pkg)) { Fail "${label}: staged package file missing: $pkg" }
  $item = Get-Item $pkg
  if ($item.Length -ne [int64]$s.staged.size) { Fail "${label}: staged size $($item.Length) != recorded $($s.staged.size)" }
  $sha = (Get-FileHash $pkg -Algorithm SHA256).Hash.ToLower()
  if ($sha -ne $s.staged.sha256) { Fail "${label}: staged sha256 $sha != recorded $($s.staged.sha256)" }
  Note "${label}: staged $R2Version verified on disk ($($item.Length) bytes, sha256 $sha)"
  return $s
}

# ---------- local API (profile creation; JWT minted in memory) ----------
function ConvertTo-Base64Url([byte[]]$bytes) {
  return [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
function Get-ApiToken {
  $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
  $secret = $settings.api_secret
  if (-not $secret) { Fail 'settings.json carries no api_secret; cannot mint an API token' }
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $header = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes('{"alg":"HS256","typ":"JWT"}'))
  $payload = ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes("{`"sub`":`"shardx-api`",`"iat`":$now,`"exp`":$($now + 3600)}"))
  $unsigned = "$header.$payload"
  $hmac = New-Object System.Security.Cryptography.HMACSHA256
  $hmac.Key = [Text.Encoding]::UTF8.GetBytes($secret)
  $sig = ConvertTo-Base64Url ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes($unsigned)))
  return "$unsigned.$sig"
}
function Invoke-Api($method, $path, $body) {
  $headers = @{ Authorization = "Bearer $(Get-ApiToken)" }
  $params = @{
    Method = $method; Uri = "http://127.0.0.1:40325$path"
    Headers = $headers; TimeoutSec = 60
  }
  if ($null -ne $body) {
    $params.Body = ($body | ConvertTo-Json -Depth 30)
    $params.ContentType = 'application/json'
  }
  try {
    $resp = Invoke-WebRequest @params -SkipHttpErrorCheck
    if ($resp.StatusCode -ge 400) { Fail "API $method $path failed: HTTP $($resp.StatusCode) $($resp.Content)" }
    if ($resp.Content) { return ($resp.Content | ConvertFrom-Json) }
    return $null
  } catch {
    if ($_.Exception.Message -like 'API *') { throw }
    Fail "API $method $path failed: $($_.Exception.Message)"
  }
}
function Find-ProfileFile($name) {
  if (-not (Test-Path $profilesDir)) { return $null }
  foreach ($f in (Get-ChildItem $profilesDir -Filter '*.json')) {
    try {
      $j = Get-Content $f.FullName -Raw | ConvertFrom-Json
      if ($j.name -eq $name) { return $f.FullName }
    } catch {}
  }
  return $null
}

# ---------- baseline / preservation snapshots ----------
function Get-RedactedSettings {
  $s = Get-Content $settingsPath -Raw | ConvertFrom-Json
  $out = [ordered]@{}
  foreach ($prop in $s.PSObject.Properties) {
    if ($prop.Name -match 'secret|token|password') { $out[$prop.Name] = '[redacted]' }
    else { $out[$prop.Name] = $prop.Value }
  }
  return $out
}
function Get-Snapshot($label) {
  $snap = [ordered]@{ label = $label }
  foreach ($name in @('S6E Rehearsal', 'S6E Control')) {
    $f = Find-ProfileFile $name
    if (-not $f) { Fail "${label}: profile file not found: $name" }
    $snap["profile:$name"] = [ordered]@{
      file = [IO.Path]::GetFileName($f)
      sha256 = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower()
    }
  }
  $snap['settings_sha256'] = (Get-FileHash $settingsPath -Algorithm SHA256).Hash.ToLower()
  $snap['settings'] = Get-RedactedSettings
  $pointer = Join-Path $catalogDir 'pointer.json'
  if (Test-Path $pointer) {
    $p = Get-Content $pointer -Raw | ConvertFrom-Json
    $snap['catalog_pointer'] = [ordered]@{
      activeReleaseId = $p.activeReleaseId; releaseSequence = $p.releaseSequence
      sha256 = (Get-FileHash $pointer -Algorithm SHA256).Hash.ToLower()
    }
    Copy-Item $pointer (Join-Path $ev "catalog-pointer-$label.json") -Force
  } else {
    $snap['catalog_pointer'] = $null
  }
  $snaps = Join-Path $catalogDir 'snapshots'
  $snap['catalog_snapshots'] = @()
  if (Test-Path $snaps) {
    $snap['catalog_snapshots'] = @(Get-ChildItem $snaps -Directory | Select-Object -ExpandProperty Name | Sort-Object)
  }
  $checkHistory = Join-Path $catalogDir 'check-history.json'
  $snap['catalog_check_history_sha256'] = $null
  if (Test-Path $checkHistory) {
    $snap['catalog_check_history_sha256'] = (Get-FileHash $checkHistory -Algorithm SHA256).Hash.ToLower()
  }
  ($snap | ConvertTo-Json -Depth 10) | Set-Content (Join-Path $ev "snapshot-$label.json")
  Note "${label}: snapshot recorded (profiles, settings, catalog pointer/snapshots)"
  return $snap
}

$script:baseline = $null
$script:overrideUa = $null

try {
  Note "evidence dir: $ev"
  Note "setup exe: $SetupExe"
  if (-not (Test-Path $SetupExe)) { Fail "R1 setup exe not found: $SetupExe" }
  $setupItem = Get-Item $SetupExe
  $script:summary.hashes['r1_setup_sha256'] = (Get-FileHash $SetupExe -Algorithm SHA256).Hash.ToLower()
  Note "R1 setup: $($setupItem.Name) $($setupItem.Length) bytes sha256 $($script:summary.hashes['r1_setup_sha256'])"
  if ($setupItem.Length -lt 5MB) { Fail 'R1 setup exe is implausibly small' }
  if (Test-Path $appData) { Note 'WARNING: app-data dir already exists on this runner; baseline may not be a clean install' }

  # ================= Phase 1: install R1 + controlled profiles =================
  Run-Phase '1-install-r1' {
    $p = Start-Process $SetupExe -ArgumentList '/S' -Wait -PassThru
    Note "silent install exit code: $($p.ExitCode)"
    if ($p.ExitCode -ne 0) { Fail 'silent install of R1 failed' }
    Start-Sleep 3
    if (-not (Test-Path $exe)) { Fail "installed exe not found: $exe" }
    $fv = Get-ExeVersion
    Note "installed exe FileVersion: $fv"
    if ($fv -ne $R1Version) { Fail "installed FileVersion $fv, expected $R1Version" }

    # First launch creates settings.json; the first-run gate then
    # downloads the engine + fingerprint library online. R2 is
    # already published, so the background update check may also
    # download/stage during this phase - genuine, and recorded.
    Start-Process $exe
    for ($i = 0; $i -lt 120 -and -not (Test-Path $settingsPath); $i++) { Start-Sleep 1 }
    if (-not (Test-Path $settingsPath)) { Fail 'settings.json was not created on first launch' }
    Force-Stop-App 'settings edit (setup, before any install phase)'
    $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
    # Rig-controlled settings, recorded in the baseline: the API for
    # health/profile creation, and tray-minimize off so an ordinary
    # window close is a genuine quit (phase 3 proves quit installs
    # nothing; a hide-to-tray would prove nothing).
    $settings.api_enabled = $true
    $settings.minimize_to_tray = $false
    $settings | ConvertTo-Json -Depth 10 | Set-Content $settingsPath
    Note 'settings: api_enabled=true, minimize_to_tray=false (rig-controlled, in baseline)'

    Start-Process $exe
    Assert-HealthVersion $R1Version 'phase1' | Out-Null
    if (-not (Activate-App)) { Fail 'could not activate the app window on first start' }
    if (-not (Wait-Gate 1500)) {
      Save-Shot 'fail-first-run-gate.png'; Dump-Tree 'uia-first-run-gate-fail.txt'
      Fail 'the main UI did not appear (first-run gate did not lift within 1500s)'
    }
    Save-Shot 'ui-01-main-r1.png'
    Dismiss-WhatsNew
    Dismiss-UpdatePromptIfPresent 'phase1' | Out-Null
    Save-StateCopy 'state-phase1.json'
    $s1 = Read-State
    if ($s1 -and $s1.staged) { Note "phase1: background check already staged $($s1.staged.version) during setup (genuine)" }
    elseif ($s1 -and $s1.last_failure) { Note "phase1: staging last_failure kind=$($s1.last_failure.kind) version=$($s1.last_failure.version)" }
    else { Note 'phase1: nothing staged yet' }

    # Controlled profiles through the local API (the profile rig's UI
    # creation path depends on catalog rows/engine descriptor timing;
    # the API is the app's own supported surface and deterministic).
    # One profile carries a manual UA override exactly as the edit
    # form stores it: navigator.user_agent verbatim +
    # ua_config.custom_override = true.
    $fpResp = Invoke-Api 'GET' '/fingerprint/new' $null
    $fp = $fpResp.fingerprint
    if (-not $fp -or -not $fp.navigator -or -not $fp.navigator.user_agent) { Fail 'GET /fingerprint/new returned no navigator.user_agent' }
    $script:overrideUa = "$($fp.navigator.user_agent) S6E-REHEARSAL-OVERRIDE"
    $fp.navigator.user_agent = $script:overrideUa
    $fp | Add-Member -NotePropertyName ua_config -NotePropertyValue ([pscustomobject]@{ schema_version = 1; mode = 'browser'; selected = $null; custom_override = $true }) -Force
    Invoke-Api 'POST' '/profiles' @{ name = 'S6E Rehearsal'; fingerprint = $fp } | Out-Null
    Note 'profile created via API: S6E Rehearsal (manual UA override)'

    $fp2 = (Invoke-Api 'GET' '/fingerprint/new' $null).fingerprint
    Invoke-Api 'POST' '/profiles' @{ name = 'S6E Control'; fingerprint = $fp2 } | Out-Null
    Note 'profile created via API: S6E Control (no override)'

    Start-Sleep 3
    $profFile = Find-ProfileFile 'S6E Rehearsal'
    if (-not $profFile) { Fail 'S6E Rehearsal profile file not stored' }
    $prof = Get-Content $profFile -Raw | ConvertFrom-Json
    if ($prof.navigator.user_agent -ne $script:overrideUa) { Fail "manual UA override not stored verbatim: $($prof.navigator.user_agent)" }
    if ($prof.ua_config.custom_override -ne $true) { Fail 'manual UA override stored without custom_override' }
    Note "manual UA override stored verbatim: $($script:overrideUa)"
    Copy-Item $profFile (Join-Path $ev 'profile-s6e-rehearsal-baseline.json') -Force
    Copy-Item (Find-ProfileFile 'S6E Control') (Join-Path $ev 'profile-s6e-control-baseline.json') -Force

    $script:baseline = Get-Snapshot 'baseline'
    $script:summary.hashes['baseline'] = $script:baseline
  }

  # ================= Phase 2: staged + ready in the Update Center =================
  Run-Phase '2-staged-ready' {
    Open-UpdatesCard 'phase2'
    Save-Shot 'ui-02-updates-initial.png'
    $readyText = "Update $R2Version is ready to install"
    $deferredText = "Update $R2Version is ready. You chose to install it later."
    $deadline = (Get-Date).AddSeconds(900)
    $lastRefresh = Get-Date
    $lastCheckClick = (Get-Date).AddMinutes(-10)
    $downloadClicked = $false
    $stagedOk = $false
    while ((Get-Date) -lt $deadline) {
      $s = Read-State
      if ($s -and $s.last_failure -and -not $s.staged) {
        Note "phase2: staging last_failure kind=$($s.last_failure.kind) version=$($s.last_failure.version)"
      }
      if ($s -and $s.staged -and $s.staged.version -eq $R2Version) { $stagedOk = $true; break }
      Dismiss-UpdatePromptIfPresent 'phase2' | Out-Null
      if (-not $downloadClicked -and (Test-TextPresent 'Download update')) {
        Note 'phase2: offer present but not downloaded - clicking Download update'
        Click-Button 'Download update' 30 | Out-Null
        $downloadClicked = $true
      } elseif ((((Get-Date) - $lastCheckClick).TotalSeconds -gt 120) -and ((Test-TextPresent 'Not checked yet') -or (Test-TextPresent 'Could not check for updates'))) {
        Note 'phase2: card idle/failed - clicking Check now'
        try { Click-Button 'Check for application updates' 15 | Out-Null } catch { Click-Button 'Check now' 15 | Out-Null }
        $lastCheckClick = Get-Date
      }
      Start-Sleep 5
    }
    if (-not $stagedOk) {
      Save-Shot 'fail-phase2-not-staged.png'; Dump-Tree 'uia-phase2-fail.txt'; Save-StateCopy 'state-phase2-fail.json'
      Fail "phase2: $R2Version was not staged within 900s"
    }
    Assert-Staged 'phase2' | Out-Null
    Save-StateCopy 'state-phase2-ready.json'
    # The card re-reads status on open; refresh until it says so.
    $uiDeadline = (Get-Date).AddSeconds(300)
    $uiOk = $false
    while ((Get-Date) -lt $uiDeadline) {
      if ((Test-TextPresent $readyText) -or (Test-TextPresent $deferredText)) { $uiOk = $true; break }
      if (((Get-Date) - $lastRefresh).TotalSeconds -gt 20) { Refresh-UpdatesCard; $lastRefresh = Get-Date }
      Start-Sleep 3
    }
    if (-not $uiOk) {
      Save-Shot 'fail-phase2-ui.png'; Dump-Tree 'uia-phase2-ui-fail.txt'
      Fail "phase2: staged on disk but the Updates card never showed ready/deferred for $R2Version"
    }
    if (Test-TextPresent $deferredText) { Note 'phase2: card shows the deferred wording (Later was already answered)' }
    else { Note 'phase2: card shows ready-to-install wording' }
    Assert-HealthVersion $R1Version 'phase2-running' | Out-Null
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'phase2: exe FileVersion changed before any install action' }
    Save-Shot 'ui-03-updates-ready.png'
  }

  # ================= Phase 3: Later + quit + relaunch =================
  Run-Phase '3-later-quit-relaunch' {
    $s = Read-State
    if ($s -and $s.deferred_version -eq $R2Version) {
      Note 'phase3: deferral already recorded (background prompt answered Later during setup)'
    } else {
      Click-Button 'Later' 60 | Out-Null
      $deadline = (Get-Date).AddSeconds(60)
      $deferred = $false
      while ((Get-Date) -lt $deadline) {
        $s = Read-State
        if ($s -and $s.deferred_version -eq $R2Version) { $deferred = $true; break }
        Start-Sleep 2
      }
      if (-not $deferred) { Save-StateCopy 'state-phase3-later-fail.json'; Fail 'phase3: Later did not persist deferred_version' }
      Note 'phase3: Later persisted deferred_version'
    }
    Save-StateCopy 'state-phase3-deferred.json'
    Save-Shot 'ui-04-updates-deferred.png'

    Quit-App-Normal 'phase3-quit'
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'phase3: ordinary quit installed something (exe version changed)' }
    $s = Read-State
    if (-not $s -or $s.deferred_version -ne $R2Version -or -not $s.staged) {
      Fail 'phase3: deferral/staged package did not persist across the quit'
    }
    Note 'phase3: quit installed nothing; deferral + staged package persisted on disk'

    Start-Process $exe
    Assert-HealthVersion $R1Version 'phase3-relaunch' | Out-Null
    if (-not (Activate-App)) { Fail 'phase3: could not activate the app window after relaunch' }
    if (-not (Wait-Gate 600)) { Save-Shot 'fail-phase3-gate.png'; Fail 'phase3: main UI did not return after relaunch' }
    Dismiss-WhatsNew
    # A deferred offer must not prompt again.
    if (Dismiss-UpdatePromptIfPresent 'phase3-relaunch') {
      Fail 'phase3: the update prompt re-asked after Later + relaunch (deferral not honoured)'
    }
    Assert-Staged 'phase3-relaunch' | Out-Null
    Open-UpdatesCard 'phase3'
    $deferredText = "Update $R2Version is ready. You chose to install it later."
    $deadline = (Get-Date).AddSeconds(300)
    $uiOk = $false; $lastRefresh = Get-Date
    while ((Get-Date) -lt $deadline) {
      if (Test-TextPresent $deferredText) { $uiOk = $true; break }
      if (((Get-Date) - $lastRefresh).TotalSeconds -gt 20) { Refresh-UpdatesCard; $lastRefresh = Get-Date }
      Start-Sleep 3
    }
    if (-not $uiOk) {
      Save-Shot 'fail-phase3-ui.png'; Dump-Tree 'uia-phase3-ui-fail.txt'
      Fail 'phase3: after relaunch the card did not show the deferred wording'
    }
    Note 'phase3: staged update restored after relaunch, card shows deferred wording'
    Save-StateCopy 'state-phase3-relaunched.json'
    Save-Shot 'ui-05-updates-deferred-relaunched.png'
  }

  # ================= Phase 4: Restart now -> installer -> R2 =================
  Run-Phase '4-restart-now-install' {
    $running = Invoke-Api 'GET' '/running' $null
    $runningCount = 0
    if ($null -ne $running) {
      if ($running -is [array]) { $runningCount = $running.Count }
      elseif ($running.PSObject.Properties['running']) { $runningCount = @($running.running).Count }
      else { $runningCount = 1 }
    }
    Note "phase4: running profiles before Restart now: $runningCount"
    if ($runningCount -ne 0) { Fail 'phase4: a profile browser is running; Restart now would close it (rig starts none)' }

    $tClick = Get-Date
    Note "phase4: clicking Restart now at $($tClick.ToString('HH:mm:ss'))"
    Click-Button 'Restart now' 60 | Out-Null
    $title = "NEXORA Browser $R2Version is available"
    $modal = Wait-Element $title 60
    if (-not $modal) { Save-Shot 'fail-phase4-no-modal.png'; Dump-Tree 'uia-phase4-no-modal.txt'; Fail 'phase4: Restart now confirmation modal did not appear' }
    Save-Shot 'ui-06-restart-confirm.png'
    $tConfirm = Get-Date
    Click-ButtonAfterText $title 'Restart now' 60 | Out-Null
    Note "phase4: confirmation accepted at $($tConfirm.ToString('HH:mm:ss')); observing installer + relaunch (no force-kill in this phase)"

    $deadline = (Get-Date).AddSeconds(900)
    $appExitedOnce = $false
    $installerSeen = $false
    $attemptCopied = $false
    $rigRelaunched = $false
    $exeNewSince = $null
    $lastTuple = ''
    $healthR2 = $null
    while ((Get-Date) -lt $deadline) {
      $appProcs = @(Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)
      if ($appProcs.Count -eq 0) { $appExitedOnce = $true }
      $installerProcs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        try { ($_.ProcessName -match 'setup') -or ($_.Path -and $_.Path -like '*update-staging*') } catch { $false }
      })
      if ($installerProcs.Count -gt 0) { $installerSeen = $true }
      $fv = Get-ExeVersion
      $h = Get-Health
      $hv = if ($h) { $h.version } else { '-' }
      $tuple = "app=$($appProcs.Count) installer=$($installerProcs.Count) exeFile=$fv health=$hv"
      if ($tuple -ne $lastTuple) {
        $obs = "[$(Get-Date -Format HH:mm:ss)] +$([int]((Get-Date) - $tConfirm).TotalSeconds)s $tuple"
        Note "phase4 observe: $obs"
        $script:summary.installer_observations += $obs
        $lastTuple = $tuple
      }
      if (-not $attemptCopied) {
        $s = Read-State
        if ($s -and $s.install_attempt) {
          Note "phase4: install_attempt recorded (version=$($s.install_attempt.version) from=$($s.install_attempt.from_version)) - initiation, not yet installation"
          Save-StateCopy 'state-phase4-attempt.json'
          $attemptCopied = $true
        }
      }
      if ($h -and $h.version -eq $R2Version) { $healthR2 = $h; break }
      if ($appExitedOnce -and $h -and $h.version -eq $R1Version -and $installerProcs.Count -eq 0 -and ((Get-Date) - $tConfirm).TotalSeconds -gt 120) {
        Save-StateCopy 'state-phase4-not-confirmed.json'
        Fail 'phase4: the old version started again after the installer ran (install not confirmed)'
      }
      # Passive install may or may not relaunch the app. If the new
      # exe is in place, no installer remains, and no app is running
      # for a sustained window, the rig launches it and says so.
      if ($fv -eq $R2Version -and $appProcs.Count -eq 0 -and $installerProcs.Count -eq 0) {
        if (-not $exeNewSince) { $exeNewSince = Get-Date }
        elseif (-not $rigRelaunched -and ((Get-Date) - $exeNewSince).TotalSeconds -gt 20) {
          Note 'phase4: new exe in place, installer gone, app not auto-relaunched - rig launches it'
          Start-Process $exe
          $rigRelaunched = $true
          $script:summary['rig_relaunched_after_install'] = $true
        }
      } else { $exeNewSince = $null }
      Start-Sleep 2
    }
    if (-not $healthR2) {
      Save-Shot 'fail-phase4-timeout.png'; Save-StateCopy 'state-phase4-timeout.json'
      Fail "phase4: health did not report $R2Version within 900s of Restart now (installer seen: $installerSeen)"
    }
    Note "phase4: health reports $R2Version at $(Get-Date -Format HH:mm:ss) (+$([int]((Get-Date) - $tConfirm).TotalSeconds)s from confirmation; installer process observed: $installerSeen; rig relaunched: $rigRelaunched)"
    $script:summary['install_seconds_from_confirm'] = [int]((Get-Date) - $tConfirm).TotalSeconds
    $script:summary['installer_process_observed'] = $installerSeen
    Save-StateCopy 'state-phase4-installed.json'
    Save-Shot 'ui-07-after-install.png'
  }

  # ================= Phase 5: R2 verified + preservation =================
  Run-Phase '5-verify-r2-preserved' {
    Assert-HealthVersion $R2Version 'phase5' | Out-Null
    $fv = Get-ExeVersion
    Note "phase5: exe FileVersion $fv"
    if ($fv -ne $R2Version) { Fail "phase5: exe FileVersion $fv, expected $R2Version" }
    if (-not (Activate-App)) { Fail 'phase5: could not activate the app window' }
    $gateOk = $false
    for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) {
      Dismiss-WhatsNew
      $gateOk = Wait-Gate 60
    }
    if (-not $gateOk) { Save-Shot 'fail-phase5-gate.png'; Dump-Tree 'uia-phase5-gate-fail.txt'; Fail 'phase5: main UI did not appear on R2' }
    Dismiss-WhatsNew
    Dismiss-UpdatePromptIfPresent 'phase5' | Out-Null

    # Staging cleanup is confirmed by the new version starting; the
    # reconcile runs on the background check / status read. Poll.
    $deadline = (Get-Date).AddSeconds(300)
    $clean = $false
    while ((Get-Date) -lt $deadline) {
      $s = Read-State
      if ($s -and -not $s.staged -and -not $s.install_attempt) {
        $leftovers = @()
        if (Test-Path $stagingDir) { $leftovers = @(Get-ChildItem $stagingDir -Filter 'package*.bin' -ErrorAction SilentlyContinue) }
        if ($leftovers.Count -eq 0) { $clean = $true; break }
      }
      Start-Sleep 5
    }
    Save-StateCopy 'state-phase5-cleanup.json'
    if (-not $clean) { Fail 'phase5: staging was not cleaned up after the confirmed install' }
    $s = Read-State
    Note "phase5: staging cleaned (staged=null, install_attempt=null, package gone; deferred_version=$($s.deferred_version) - a spent deferral for a version no longer offered is expected to remain recorded)"

    Open-UpdatesCard 'phase5'
    try { Click-Button 'Check for application updates' 30 | Out-Null } catch { Click-Button 'Check now' 30 | Out-Null }
    $deadline = (Get-Date).AddSeconds(300)
    $upToDate = $false
    while ((Get-Date) -lt $deadline) {
      if (Test-TextPresent 'Up to date') { $upToDate = $true; break }
      Start-Sleep 3
    }
    if (-not $upToDate) { Save-Shot 'fail-phase5-not-uptodate.png'; Dump-Tree 'uia-phase5-fail.txt'; Fail 'phase5: Updates card did not reach Up to date on R2' }
    Note 'phase5: Updates card shows Up to date'
    Save-Shot 'ui-08-updates-up-to-date-r2.png'

    # Preservation against the phase-1 baseline.
    $final = Get-Snapshot 'final'
    $script:summary.hashes['final'] = $final
    $diffs = @()
    foreach ($name in @('S6E Rehearsal', 'S6E Control')) {
      $b = $script:baseline["profile:$name"].sha256
      $f = $final["profile:$name"].sha256
      if ($b -ne $f) { $diffs += "profile $name changed ($b -> $f)" }
      else { Note "phase5: profile $name byte-identical across the update" }
    }
    $prof = Get-Content (Find-ProfileFile 'S6E Rehearsal') -Raw | ConvertFrom-Json
    if ($prof.navigator.user_agent -ne $script:overrideUa -or $prof.ua_config.custom_override -ne $true) {
      $diffs += 'manual UA override not preserved verbatim'
    } else { Note 'phase5: manual UA override preserved verbatim' }
    Copy-Item (Find-ProfileFile 'S6E Rehearsal') (Join-Path $ev 'profile-s6e-rehearsal-final.json') -Force

    # Settings: field-by-field on the redacted dump. Volatile fields
    # (anything time/seen/whats-new/tour shaped) may differ and are
    # listed; every other difference fails. The secret itself is
    # compared only as same/different, never printed.
    $volatile = 'last|seen|whats|tour|onboard|check'
    foreach ($prop in $script:baseline.settings.Keys) {
      $bv = "$($script:baseline.settings[$prop])"
      $fv2 = "$($final.settings[$prop])"
      if ($bv -ne $fv2) {
        if ($prop -match $volatile) { Note "phase5: volatile settings field changed (allowed, listed): $prop" }
        else { $diffs += "settings.$prop changed ($bv -> $fv2)" }
      }
    }
    foreach ($prop in $final.settings.Keys) {
      if (-not $script:baseline.settings.Contains($prop)) {
        if ($prop -match $volatile) { Note "phase5: volatile settings field added (allowed, listed): $prop" }
        else { $diffs += "settings.$prop added" }
      }
    }
    if ($script:baseline.settings_sha256 -eq $final.settings_sha256) { Note 'phase5: settings.json byte-identical across the update' }
    else { Note 'phase5: settings.json bytes differ; field diffs above are the verdict' }

    $bp = $script:baseline.catalog_pointer; $fp3 = $final.catalog_pointer
    if (($null -eq $bp) -ne ($null -eq $fp3)) { $diffs += 'catalog pointer appeared/disappeared across the update' }
    elseif ($bp -and ($bp.activeReleaseId -ne $fp3.activeReleaseId -or $bp.releaseSequence -ne $fp3.releaseSequence)) {
      $diffs += "catalog pointer changed ($($bp.activeReleaseId)/$($bp.releaseSequence) -> $($fp3.activeReleaseId)/$($fp3.releaseSequence))"
    } else { Note 'phase5: catalog pointer preserved' }
    $missingSnaps = @($script:baseline.catalog_snapshots | Where-Object { $final.catalog_snapshots -notcontains $_ })
    if ($missingSnaps.Count -gt 0) { $diffs += "catalog snapshots lost: $($missingSnaps -join ', ')" }
    else { Note "phase5: catalog snapshots preserved ($($final.catalog_snapshots.Count) present)" }
    if ($script:baseline.catalog_check_history_sha256 -ne $final.catalog_check_history_sha256) {
      Note 'phase5: catalog check-history changed (volatile: checks ran during the rehearsal; listed, not a failure)'
    }
    if ($diffs.Count -gt 0) { Fail "phase5: preservation diffs: $($diffs -join '; ')" }

    # Shortcut: at least one NEXORA Browser shortcut, pointing at the exe.
    $shortcutRoots = @(
      [Environment]::GetFolderPath('Desktop'),
      (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
      (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs')
    )
    $links = @()
    foreach ($root in $shortcutRoots) {
      if (Test-Path $root) { $links += @(Get-ChildItem $root -Recurse -Filter 'NEXORA Browser.lnk' -ErrorAction SilentlyContinue) }
    }
    if ($links.Count -eq 0) { Fail 'phase5: no NEXORA Browser shortcut found (Desktop / Start Menu)' }
    $shell = New-Object -ComObject WScript.Shell
    $targets = @($links | ForEach-Object { $shell.CreateShortcut($_.FullName).TargetPath })
    Note "phase5: shortcuts found: $(($links | Select-Object -ExpandProperty FullName) -join '; ') -> $($targets -join '; ')"
    if ($targets -notcontains $exe) { Fail "phase5: no shortcut targets the installed exe ($exe)" }

    Quit-App-Normal 'phase5-final-quit'
    Note 'phase5: R2 verified, data preserved, ordinary quit clean'
  }

  $script:summary.result = 'pass'
  Note "REHEARSAL R1 $R1Version -> R2 $R2Version : ALL PHASES PASSED"
} catch {
  $script:summary.result = 'fail'
  $script:summary.error = "$($_.Exception.Message)"
  try { Save-Shot 'fail-final.png' } catch {}
  try { Dump-Tree 'uia-fail-final.txt' } catch {}
  try { Save-StateCopy 'state-fail-final.json' } catch {}
  # Runner cleanup only, after the failure is recorded. Installer
  # processes are never touched here; the workflow's uninstall step
  # runs after evidence upload regardless.
  Force-Stop-App 'failure cleanup'
} finally {
  $script:summary.phases = $script:phases
  $script:summary['ended_at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  ($script:summary | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $ev 'summary.json')
  Note "summary.json written: result=$($script:summary.result)"
}
if ($script:summary.result -ne 'pass') { exit 1 }
exit 0

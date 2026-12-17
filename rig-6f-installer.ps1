# NEXORA - Stage 6F rig: 6F.1 installer failure+recovery, 6F.5 profile
# integrity (R1 2.3.0 -> R2 2.3.1, disposable Windows runner only).
#
# Scenarios (one fresh runner per scenario; genuine R1 install and a
# genuine staged R2 from the rehearsal channel in every scenario):
#   success       6F.1(a) installer succeeds with direct process
#                 lifecycle observation (100 ms process watch: PID,
#                 name, path, birth/death, exit code where the OS
#                 lets us read it) + 6F.1(e) staging cleaned after
#                 the new version starts + 6F.5 multiple disposable
#                 profiles (manual UA override, stored proxy config,
#                 installed extension, bookmarks, cookies, history,
#                 local storage, never-launched control) with full
#                 SHA-256 inventories of app data before the update
#                 and after R2 start, an empirical R1-relaunch
#                 volatile baseline, and a hash-verified backup copy.
#   fail-exe-lock 6F.1(c)+(d): the rig holds the installed exe open
#                 with a sharing mode that denies write/delete
#                 (genuine OS-level sharing lock, armed before
#                 Restart now; the failure manifests after the old
#                 app exits). Old version must return with the
#                 honest not-confirmed state, staged package kept
#                 byte-identical, retry offered; after the lock is
#                 released the retry must succeed.
#   fail-exe-acl  6F.1(b)+(d): an NTFS deny-write/delete ACL on the
#                 installed exe (genuine OS-level ACL, armed before
#                 Restart now; the installer fails after the old
#                 app exits, before replacing the exe). Same
#                 recovery assertions; ACL removed, retry succeeds.
#   kill-installer 6F.1(f): the watcher kills the installer process
#                 tree on sight (induced, labelled as such). The
#                 app must never claim success; whatever state
#                 results is recorded exactly, then recovery is
#                 attempted (app retry if the old version returns,
#                 otherwise the staged package is run manually and
#                 labelled manual recovery, not an app retry).
#
# Induced failures are labelled with their mechanism everywhere.
# Nothing here simulates an installed-app failure in software: the
# installer, the app, the staging state and the UI are all genuine.
# The rig never writes staging state. settings.json's API secret is
# read only to mint a JWT in memory and is never logged or copied.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$SetupExe,
  [Parameter(Mandatory = $true)]
  [ValidateSet('success', 'fail-exe-lock', 'fail-exe-acl', 'kill-installer')]
  [string]$Scenario,
  [string]$EvidenceDir = (Join-Path $env:RUNNER_TEMP 'evidence-6f'),
  [string]$R1Version = '2.3.0',
  [string]$R2Version = '2.3.1',
  [string]$ExpectedR1Sha256 = '28052fa0af18fb033b35a4ddc5b285111ccafec371754db08a88996d8f9c4e61',
  [string]$ExpectedR2Sha256 = 'f3efeaccd75b47c007b00c27e7e5321e4cec2d8365feab1c2d7ac8bdaf2533ac'
)
$ErrorActionPreference = 'Stop'
$ev = $EvidenceDir
New-Item -ItemType Directory -Force $ev | Out-Null
$notes = Join-Path $ev 'notes.txt'
$script:phases = @()
$script:summary = [ordered]@{
  rig = 'stage6f-installer-profiles'; scenario = $Scenario
  r1 = $R1Version; r2 = $R2Version
  started_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  result = 'running'; error = $null; phases = @()
  prompt_deferred_during_setup = $false
  observations = [ordered]@{}; hashes = [ordered]@{}
}
function Note($msg) {
  $line = "[$(Get-Date -Format HH:mm:ss.fff)] $msg"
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
function Sha256-File($path) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
  try { return ([BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLower() }
  finally { $fs.Dispose(); $sha.Dispose() }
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


# ---------- Win32 window/dialog inspection (NSIS error dialog) ----------
Add-Type @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class WinEnum {
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr lp);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder s, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder s, int max);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr w, IntPtr l);
  public class WinInfo { public long Hwnd; public string Title; public string Class; public int Pid; }
  static string Text(IntPtr h) { var sb = new StringBuilder(512); GetWindowText(h, sb, 512); return sb.ToString(); }
  static string Cls(IntPtr h) { var sb = new StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString(); }
  public static WinInfo[] TopWindows() {
    var list = new List<WinInfo>();
    EnumWindows((h, lp) => {
      if (IsWindowVisible(h)) {
        uint pid; GetWindowThreadProcessId(h, out pid);
        list.Add(new WinInfo { Hwnd = h.ToInt64(), Title = Text(h), Class = Cls(h), Pid = (int)pid });
      }
      return true;
    }, IntPtr.Zero);
    return list.ToArray();
  }
  // Finds a visible dialog (class #32770) containing a button with the
  // given text; returns "hwnd|pid|title|buttonHwnd" or "".
  public static string FindDialogWithButton(string buttonText) {
    string found = "";
    EnumWindows((h, lp) => {
      if (!IsWindowVisible(h) || Cls(h) != "#32770") return true;
      long btn = 0;
      EnumChildWindows(h, (c, lp2) => {
        if (Cls(c) == "Button" && Text(c).Replace("&", "") == buttonText) { btn = c.ToInt64(); return false; }
        return true;
      }, IntPtr.Zero);
      if (btn != 0) {
        uint pid; GetWindowThreadProcessId(h, out pid);
        found = h.ToInt64() + "|" + pid + "|" + Text(h) + "|" + btn;
        return false;
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static string DialogTexts(long hwnd) {
    var parts = new List<string>();
    EnumChildWindows(new IntPtr(hwnd), (c, lp) => {
      string t = Text(c);
      if (t.Length > 0) parts.Add(Cls(c) + ": " + t);
      return true;
    }, IntPtr.Zero);
    return string.Join(" || ", parts.ToArray());
  }
  public static void ClickButton(long btnHwnd) {
    SendMessage(new IntPtr(btnHwnd), 0x00F5, IntPtr.Zero, IntPtr.Zero); // BM_CLICK
  }
}
'@

# ---------- fast health probe (does not stall the process watch) ----------
$script:http = [System.Net.Http.HttpClient]::new()
$script:http.Timeout = [TimeSpan]::FromMilliseconds(700)
function Get-HealthFast {
  try {
    $s = $script:http.GetStringAsync('http://127.0.0.1:40325/health').GetAwaiter().GetResult()
    $h = $s | ConvertFrom-Json
    if ($h.ok) { return $h }
  } catch {}
  return $null
}

# ---------- installer process lifecycle watcher ----------
# Polls the process table every ~100 ms. Tracks the app, the setup
# installer (outer + NSIS temp child), the uninstaller and NSIS temp
# helpers by name; records birth/death with PID/path/exit code.
# Modes: success | failure | kill
#   success: end when health reports R2 and installer processes are gone
#            (or health R2 + 15 s).
#   failure: end when the installer was seen and is gone, plus settle;
#            dismisses an NSIS Abort/Retry/Ignore dialog with Abort
#            after screenshotting it (the genuine user choice that
#            stops a failed install; Retry would loop on the blocker).
#   kill:    kill every installer process on sight (induced failure,
#            labelled), end when they are gone plus settle.
function Watch-Install($label, $mode, $timeoutSec, $confirmElement) {
  $t0 = Get-Date
  $tracked = @{}   # pid -> @{proc; name; path; bornMs; exitCode; diedMs}
  $events = @()
  $appWasRunning = $false; $appExitedMs = $null
  $installerSeen = $false; $installerGoneMs = $null
  $healthR2Ms = $null; $healthR1AfterMs = $null
  $dialogHandled = $false; $dialogInfo = $null
  $script:ignoredDialogs = @{}; $script:handledDialogs = @{}
  $killed = @()
  $exeVersionLog = @(); $lastExeVersion = '__init__'
  $lastHealthCheck = [DateTime]::MinValue
  $lastDialogCheck = [DateTime]::MinValue
  $deadline = $t0.AddSeconds($timeoutSec)
  $result = $null
  $confirmClicked = $false
  while ((Get-Date) -lt $deadline) {
    $nowMs = [int]((Get-Date) - $t0).TotalMilliseconds
    $procs = [System.Diagnostics.Process]::GetProcesses()
    $seenNow = @{}
    $appCount = 0; $installerCount = 0
    foreach ($p in $procs) {
      $name = $null
      try { $name = $p.ProcessName } catch { continue }
      $isApp = ($name -eq 'nexora-browser')
      $isInstaller = ($name -match '(?i)setup|uninstall|^Au_$|^ns[0-9A-Fa-f]+\.tmp$|nexora.*installer')
      if (-not $isApp -and -not $isInstaller) { continue }
      $seenNow[$p.Id] = $true
      if ($isApp) { $appCount++ } else { $installerCount++ }
      if ($tracked.ContainsKey($p.Id) -and $tracked[$p.Id].kind -eq 'installer' -and
          ($tracked[$p.Id].path -like '*ntdll.dll' -or -not $tracked[$p.Id].path)) {
        try { $realPath = $p.MainModule.FileName; if ($realPath -notlike '*ntdll.dll') { $tracked[$p.Id].path = $realPath; Note "watch[$label] installer pid=$($p.Id) path resolved: $realPath" } } catch {}
      }
      if (-not $tracked.ContainsKey($p.Id)) {
        $path = $null
        try { $path = $p.MainModule.FileName } catch {}
        try { $null = $p.Handle } catch {}  # pin handle so ExitCode stays readable
        $tracked[$p.Id] = @{ proc = $p; name = $name; path = $path; bornMs = $nowMs; kind = $(if ($isApp) { 'app' } else { 'installer' }); exitCode = $null; diedMs = $null }
        $events += [ordered]@{ ms = $nowMs; event = 'birth'; kind = $tracked[$p.Id].kind; pid = $p.Id; name = $name; path = $path }
        Note "watch[$label] +${nowMs}ms birth $($tracked[$p.Id].kind) pid=$($p.Id) name=$name path=$path"
        if ($isInstaller) {
          $installerSeen = $true
          if ($mode -eq 'kill') {
            try {
              $p.Kill()
              $killed += $p.Id
              $events += [ordered]@{ ms = $nowMs; event = 'killed-by-rig'; pid = $p.Id; name = $name }
              Note "watch[$label] +${nowMs}ms KILLED installer pid=$($p.Id) name=$name (induced failure mechanism: rig terminates the installer process on sight)"
            } catch { Note "watch[$label] kill failed pid=$($p.Id): $($_.Exception.Message)" }
          }
        }
      }
    }
    foreach ($pidKey in @($tracked.Keys)) {
      $t = $tracked[$pidKey]
      if ($null -eq $t.diedMs -and -not $seenNow.ContainsKey($pidKey)) {
        $t.diedMs = $nowMs
        try { if ($t.proc.WaitForExit(0)) { $t.exitCode = $t.proc.ExitCode } } catch {}
        $events += [ordered]@{ ms = $nowMs; event = 'death'; kind = $t.kind; pid = $pidKey; name = $t.name; exitCode = $t.exitCode }
        Note "watch[$label] +${nowMs}ms death $($t.kind) pid=$pidKey name=$($t.name) exitCode=$($t.exitCode)"
      }
    }
    if ($appCount -gt 0) { $appWasRunning = $true }
    elseif ($appWasRunning -and $null -eq $appExitedMs) {
      $appExitedMs = $nowMs
      $events += [ordered]@{ ms = $nowMs; event = 'app-count-zero' }
      Note "watch[$label] +${nowMs}ms app process count reached zero"
    }
    if ($installerSeen -and $installerCount -eq 0 -and $null -eq $installerGoneMs) {
      $installerGoneMs = $nowMs
      $events += [ordered]@{ ms = $nowMs; event = 'installer-gone' }
      Note "watch[$label] +${nowMs}ms installer processes gone"
    }
    # exe version transitions (sampled; the file may be mid-replace)
    if (($nowMs % 500) -lt 120) {
      $fv = Get-ExeVersion
      $fvKey = if ($null -eq $fv) { '<missing>' } else { $fv }
      if ($fvKey -ne $lastExeVersion) {
        $lastExeVersion = $fvKey
        $exeVersionLog += [ordered]@{ ms = $nowMs; exeFileVersion = $fvKey }
        $events += [ordered]@{ ms = $nowMs; event = 'exe-version'; value = $fvKey }
        Note "watch[$label] +${nowMs}ms exe FileVersion=$fvKey"
      }
    }
    # health transitions
    if (((Get-Date) - $lastHealthCheck).TotalMilliseconds -gt 900) {
      $lastHealthCheck = Get-Date
      $h = Get-HealthFast
      if ($h -and $h.version -eq $R2Version -and $null -eq $healthR2Ms) {
        $healthR2Ms = $nowMs
        $events += [ordered]@{ ms = $nowMs; event = 'health-r2' }
        Note "watch[$label] +${nowMs}ms health reports $R2Version"
      }
      if ($h -and $h.version -eq $R1Version -and $null -ne $appExitedMs -and $null -eq $healthR1AfterMs) {
        $healthR1AfterMs = $nowMs
        $events += [ordered]@{ ms = $nowMs; event = 'health-r1-after-exit' }
        Note "watch[$label] +${nowMs}ms health reports $R1Version again after app exit"
      }
    }
    # NSIS error dialog (failure modes): only dialogs owned by a
    # tracked installer process count (a stray Windows dialog, e.g.
    # the runner's paging-file notice, must not consume handling).
    # Screenshot, record text, click Abort (genuine user choice).
    if ($mode -eq 'failure' -and $installerSeen -and
        ((Get-Date) - $lastDialogCheck).TotalMilliseconds -gt 1000) {
      $lastDialogCheck = Get-Date
      foreach ($btn in $(if ($dialogHandled) { @('Cancel', 'Close', 'Finish') } else { @('Abort') })) {
        $found = [WinEnum]::FindDialogWithButton($btn)
        if (-not $found) { continue }
        $parts = $found -split '\|', 4
        $dlgPid = [int]$parts[1]
        if (-not $tracked.ContainsKey($dlgPid) -or $tracked[$dlgPid].kind -ne 'installer') {
          if (-not $script:ignoredDialogs.ContainsKey($parts[0])) {
            $script:ignoredDialogs[$parts[0]] = $true
            Note "watch[$label] ignoring non-installer dialog title='$($parts[2])' pid=$dlgPid"
          }
          continue
        }
        if ($script:handledDialogs.ContainsKey($parts[0])) { continue }
        $script:handledDialogs[$parts[0]] = $true
        $dialogInfo = [ordered]@{ ms = $nowMs; hwnd = $parts[0]; pid = $dlgPid; title = $parts[2]; button = $btn; texts = [WinEnum]::DialogTexts([int64]$parts[0]) }
        $events += [ordered]@{ ms = $nowMs; event = 'installer-dialog'; title = $parts[2]; pid = $dlgPid; button = $btn; texts = $dialogInfo.texts }
        Note "watch[$label] +${nowMs}ms installer dialog: title='$($parts[2])' pid=$dlgPid texts: $($dialogInfo.texts)"
        try { [Win32]::ShowWindow([IntPtr][int64]$parts[0], 5) | Out-Null; [Win32]::SetForegroundWindow([IntPtr][int64]$parts[0]) | Out-Null; Start-Sleep -Milliseconds 600 } catch {}
        Save-Shot "ui-$label-installer-dialog.png"
        [WinEnum]::ClickButton([int64]$parts[3])
        Note "watch[$label] clicked '$btn' on the installer dialog (genuine user choice to stop the failed install)"
        $dialogHandled = $true
        break
      }
    }
    if ($confirmElement -and -not $confirmClicked) {
      $confirmClicked = $true
      $events += [ordered]@{ ms = $nowMs; event = 'confirm-clicked' }
      Note "watch[$label] +${nowMs}ms clicking Restart now confirmation (watch already running)"
      [void](Invoke-Element $confirmElement)
      Note "watch[$label] confirmation invoke returned at +$([int]((Get-Date) - $t0).TotalMilliseconds)ms"
    }
    # end conditions
    if ($mode -eq 'success' -and $null -ne $healthR2Ms -and
        (($installerSeen -and $installerCount -eq 0) -or ($nowMs - $healthR2Ms -gt 15000))) {
      $result = 'health-r2'; break
    }
    if ($mode -ne 'success' -and $installerSeen -and $installerCount -eq 0 -and
        $null -ne $installerGoneMs -and ($nowMs - $installerGoneMs -gt 6000)) {
      $result = 'installer-finished'; break
    }
    if ($mode -ne 'success' -and -not $installerSeen -and $nowMs -gt 120000) {
      $result = 'installer-never-seen'; break
    }
    Start-Sleep -Milliseconds 100
  }
  if (-not $result) { $result = 'timeout' }
  $procsSummary = @()
  foreach ($pidKey in $tracked.Keys) {
    $t = $tracked[$pidKey]
    if ($null -eq $t.exitCode) { try { if ($t.proc.WaitForExit(0)) { $t.exitCode = $t.proc.ExitCode } } catch {} }
    $procsSummary += [ordered]@{ pid = $pidKey; kind = $t.kind; name = $t.name; path = $t.path; bornMs = $t.bornMs; diedMs = $t.diedMs; exitCode = $t.exitCode }
  }
  $watch = [ordered]@{
    label = $label; mode = $mode; result = $result
    installerSeen = $installerSeen; appExitedMs = $appExitedMs
    installerGoneMs = $installerGoneMs; healthR2Ms = $healthR2Ms
    healthR1AfterExitMs = $healthR1AfterMs; dialog = $dialogInfo
    killedPids = $killed; processes = $procsSummary
    exeVersionLog = $exeVersionLog; events = $events
  }
  ($watch | ConvertTo-Json -Depth 8) | Set-Content (Join-Path $ev "watch-$label.json")
  Note "watch[$label] done: result=$result installerSeen=$installerSeen appExitedMs=$appExitedMs healthR2Ms=$healthR2Ms dialog=$([bool]$dialogInfo)"
  return $watch
}

# ---------- app-data inventory (SHA-256, every file) ----------
function Get-Inventory($label) {
  $files = @()
  $totalBytes = [int64]0
  $all = Get-ChildItem $appData -Recurse -File -Force -ErrorAction SilentlyContinue
  foreach ($f in $all) {
    $rel = $f.FullName.Substring($appData.Length).TrimStart('\')
    $entry = [ordered]@{ path = $rel; size = $f.Length; sha256 = $null; error = $null }
    try { $entry.sha256 = Sha256-File $f.FullName }
    catch { $entry.error = "$($_.Exception.Message)" }
    $files += $entry
    $totalBytes += $f.Length
  }
  $inv = [ordered]@{
    label = $label
    taken_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    root = $appData; fileCount = $files.Count; totalBytes = $totalBytes
    files = @($files | Sort-Object { $_.path })
  }
  ($inv | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $ev "inventory-$label.json")
  Note "inventory[$label]: $($files.Count) files, $totalBytes bytes under app data"
  return $inv
}
function Compare-Inventory($before, $after, $label) {
  $bMap = @{}; foreach ($f in $before.files) { $bMap[$f.path] = $f }
  $aMap = @{}; foreach ($f in $after.files) { $aMap[$f.path] = $f }
  $diffs = @()
  foreach ($path in $bMap.Keys) {
    if (-not $aMap.ContainsKey($path)) {
      $diffs += [ordered]@{ path = $path; change = 'removed'; beforeSize = $bMap[$path].size; beforeSha256 = $bMap[$path].sha256 }
    } elseif ($bMap[$path].sha256 -ne $aMap[$path].sha256) {
      $diffs += [ordered]@{ path = $path; change = 'changed'; beforeSize = $bMap[$path].size; afterSize = $aMap[$path].size; beforeSha256 = $bMap[$path].sha256; afterSha256 = $aMap[$path].sha256 }
    }
  }
  foreach ($path in $aMap.Keys) {
    if (-not $bMap.ContainsKey($path)) {
      $diffs += [ordered]@{ path = $path; change = 'added'; afterSize = $aMap[$path].size; afterSha256 = $aMap[$path].sha256 }
    }
  }
  $diffs = @($diffs | Sort-Object { $_.path })
  ($diffs | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $ev "inventory-diff-$label.json")
  Note "inventory diff[$label]: $($diffs.Count) differing files"
  foreach ($d in $diffs) { Note "  diff $($d.change): $($d.path)" }
  return $diffs
}
# Volatile/excluded classification. Every differing file is listed in
# the diff JSON; this only decides which diffs are explained (with a
# stated reason) and which fail the scenario. Reasons:
#  - update-staging: the update mechanism's own state; asserted
#    separately (state copies + staged hash), expected to change.
#  - catalog check-history: catalog check timestamps move when checks run.
#  - settings.json: field-diffed separately (whats-new/last-seen move).
#  - Chromium session/volatile: files Chromium rewrites on every
#    launch/quit (session restore, journals, locks, metrics, logs).
#  - empirically volatile: changed across a plain R1 quit/relaunch
#    with no update (the volatile baseline diff), so a launch write,
#    not update damage.
function Get-DiffClass($path, $volatileBaselinePaths) {
  if ($path -like 'update-staging\*') { return 'update-mechanism (asserted separately)' }
  if ($path -eq 'catalog-store\check-history.json') { return 'catalog check timestamps' }
  if ($path -eq 'settings.json') { return 'settings (field-diffed separately)' }
  $leaf = [IO.Path]::GetFileName($path)
  if ($leaf -match '-journal$|^LOG$|^LOG\.old$|\.log$|^LOCK$|^lockfile$|^Singleton' ) { return 'chromium journal/log/lock (rewritten every launch)' }
  if ($path -match '\\Sessions\\|\\Session Storage\\|Current (Session|Tabs)|Last (Session|Tabs)|^.*\\Last Version$|\\BrowserMetrics\\|\\Crashpad\\|DevToolsActivePort') { return 'chromium session/metrics (rewritten every launch)' }
  if ($volatileBaselinePaths -contains $path) { return 'empirically volatile (changed on plain R1 relaunch, no update)' }
  return $null
}

# ---------- minimal CDP client (profile browsing data) ----------
function Invoke-Cdp($wsUrl, $calls) {
  $ws = [System.Net.WebSockets.ClientWebSocket]::new()
  $ct = [Threading.CancellationToken]::None
  $ws.ConnectAsync([Uri]$wsUrl, $ct).GetAwaiter().GetResult() | Out-Null
  $results = @{}
  $id = 0
  foreach ($call in $calls) {
    $id++
    $msg = @{ id = $id; method = $call.method; params = $call.params } | ConvertTo-Json -Depth 10 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($msg)
    $ws.SendAsync([ArraySegment[byte]]::new($bytes), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $ct).GetAwaiter().GetResult() | Out-Null
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
      $buf = New-Object byte[] 262144
      $sb = [Text.StringBuilder]::new()
      do {
        $r = $ws.ReceiveAsync([ArraySegment[byte]]::new($buf), $ct).GetAwaiter().GetResult()
        [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
      } while (-not $r.EndOfMessage)
      $obj = $sb.ToString() | ConvertFrom-Json
      if ($obj.id -eq $id) { $results[$call.method] = $obj; break }
    }
  }
  try { $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, '', $ct).GetAwaiter().GetResult() | Out-Null } catch {}
  $ws.Dispose()
  return $results
}
function Get-ProfileTargetWs($cdpHttpUrl) {
  $targets = Invoke-RestMethod "$cdpHttpUrl/json/list" -TimeoutSec 10
  foreach ($t in $targets) {
    if ($t.type -eq 'page' -and $t.webSocketDebuggerUrl) { return $t.webSocketDebuggerUrl }
  }
  return $null
}

# ---------- shared flow helpers ----------
function Open-UpdatesCardRaw($label) {
  # Like Open-UpdatesCard but never answers an update prompt: after a
  # failed install the rig must see exactly what the app shows.
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window" }
  Dismiss-WhatsNew
  Click-Button 'Settings' 90 | Out-Null
  Click-Button 'Updates' 90 | Out-Null
  $el = Wait-Element 'Update status' 90
  if (-not $el) { Dump-Tree "uia-updates-open-fail-$label.txt"; Save-Shot "fail-updates-open-$label.png"; Fail "${label}: Updates card did not open" }
  Dismiss-Tips
  Note "${label}: Settings -> Updates open (raw, no prompt answered)"
}
function Get-ExeHash {
  if (-not (Test-Path $exe)) { return $null }
  try { return Sha256-File $exe } catch { return "error: $($_.Exception.Message)" }
}
function Record-State($label) {
  Save-StateCopy "state-$label.json"
  $s = Read-State
  $rec = [ordered]@{
    label = $label
    exeFileVersion = Get-ExeVersion
    exeSha256 = Get-ExeHash
    health = $null
    staged = $null; install_attempt = $null
    deferred_version = $null; last_failure = $null
  }
  $h = Get-HealthFast
  if ($h) { $rec.health = $h.version }
  if ($s) {
    if ($s.staged) {
      $pkg = Get-StagedPackagePath $s
      $rec.staged = [ordered]@{
        version = $s.staged.version; size = $s.staged.size; sha256 = $s.staged.sha256
        packagePresent = (Test-Path $pkg)
        packageSha256 = $(if (Test-Path $pkg) { Sha256-File $pkg } else { $null })
      }
    }
    $rec.install_attempt = $s.install_attempt
    $rec.deferred_version = $s.deferred_version
    $rec.last_failure = $s.last_failure
  }
  ($rec | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev "record-$label.json")
  Note "record[$label]: exe=$($rec.exeFileVersion) health=$($rec.health) staged=$(if ($rec.staged) { $rec.staged.version } else { 'null' }) attempt=$(if ($rec.install_attempt) { $rec.install_attempt.version } else { 'null' }) deferred=$($rec.deferred_version)"
  return $rec
}
function Wait-StagedReady($label) {
  Open-UpdatesCard $label
  Save-Shot "ui-$label-updates-initial.png"
  $deadline = (Get-Date).AddSeconds(900)
  $downloadClicked = $false
  $lastCheckClick = (Get-Date).AddMinutes(-10)
  $stagedOk = $false
  while ((Get-Date) -lt $deadline) {
    $s = Read-State
    if ($s -and $s.staged -and $s.staged.version -eq $R2Version) { $stagedOk = $true; break }
    Dismiss-UpdatePromptIfPresent $label | Out-Null
    if (-not $downloadClicked -and (Test-TextPresent 'Download update')) {
      Note "${label}: offer present but not downloaded - clicking Download update"
      Click-Button 'Download update' 30 | Out-Null
      $downloadClicked = $true
    } elseif ((((Get-Date) - $lastCheckClick).TotalSeconds -gt 120) -and ((Test-TextPresent 'Not checked yet') -or (Test-TextPresent 'Could not check for updates'))) {
      Note "${label}: card idle/failed - clicking Check now"
      try { Click-Button 'Check for application updates' 15 | Out-Null } catch { Click-Button 'Check now' 15 | Out-Null }
      $lastCheckClick = Get-Date
    }
    Start-Sleep 5
  }
  if (-not $stagedOk) {
    Save-Shot "fail-$label-not-staged.png"; Dump-Tree "uia-$label-fail.txt"; Save-StateCopy "state-$label-fail.json"
    Fail "${label}: $R2Version was not staged within 900s"
  }
  $s = Assert-Staged $label
  if ($s.staged.sha256 -ne $ExpectedR2Sha256) {
    Fail "${label}: staged package sha256 $($s.staged.sha256) != pinned R2 $ExpectedR2Sha256"
  }
  Note "${label}: staged package matches pinned R2 sha256"
  # Card wording: ready or deferred.
  $readyText = "Update $R2Version is ready to install"
  $deferredText = "Update $R2Version is ready. You chose to install it later."
  $uiDeadline = (Get-Date).AddSeconds(300)
  $lastRefresh = Get-Date
  $uiOk = $false
  while ((Get-Date) -lt $uiDeadline) {
    if ((Test-TextPresent $readyText) -or (Test-TextPresent $deferredText)) { $uiOk = $true; break }
    if (((Get-Date) - $lastRefresh).TotalSeconds -gt 20) { Refresh-UpdatesCard; $lastRefresh = Get-Date }
    Start-Sleep 3
  }
  if (-not $uiOk) {
    Save-Shot "fail-$label-ui.png"; Dump-Tree "uia-$label-ui-fail.txt"
    Fail "${label}: staged on disk but the Updates card never showed ready/deferred"
  }
  Assert-HealthVersion $R1Version "$label-running" | Out-Null
  Save-Shot "ui-$label-updates-ready.png"
  Record-State "$label-ready" | Out-Null
}
function Ensure-Deferred($label) {
  $s = Read-State
  if ($s -and $s.deferred_version -eq $R2Version) {
    Note "${label}: deferral already recorded (Later answered during setup)"
    return
  }
  Click-Button 'Later' 60 | Out-Null
  $deadline = (Get-Date).AddSeconds(60)
  while ((Get-Date) -lt $deadline) {
    $s = Read-State
    if ($s -and $s.deferred_version -eq $R2Version) { Note "${label}: Later persisted deferred_version"; return }
    Start-Sleep 2
  }
  Fail "${label}: Later did not persist deferred_version"
}
function Relaunch-R1($label) {
  Start-Process $exe
  Assert-HealthVersion $R1Version $label | Out-Null
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window" }
  if (-not (Wait-Gate 600)) { Save-Shot "fail-$label-gate.png"; Dump-Tree "uia-$label-gate-fail.txt"; Fail "${label}: main UI did not return" }
  Dismiss-WhatsNew
}
function Dismiss-Tips {
  if (Test-TextPresent "Don't show tips") {
    try { Click-Button "Don't show tips" 15 | Out-Null; Note 'tips overlay dismissed' } catch {}
  }
}
function Prepare-RestartNow($label) {
  # From the open Updates card: click Restart now, wait for the
  # confirmation modal, return its Restart now button element so the
  # process watcher can click it with the watch already running.
  $running = Invoke-Api 'GET' '/running' $null
  $runningCount = 0
  if ($null -ne $running) {
    if ($running -is [array]) { $runningCount = $running.Count }
    elseif ($running.PSObject.Properties['running']) { $runningCount = @($running.running).Count }
  }
  Note "${label}: running profiles before Restart now: $runningCount"
  if ($runningCount -ne 0) { Fail "${label}: a profile browser is running; rig starts none at this point" }
  Click-Button 'Restart now' 60 | Out-Null
  $title = "NEXORA Browser $R2Version is available"
  $modal = Wait-Element $title 60
  if (-not $modal) { Save-Shot "fail-$label-no-modal.png"; Dump-Tree "uia-$label-no-modal.txt"; Fail "${label}: Restart now confirmation modal did not appear" }
  Save-Shot "ui-$label-restart-confirm.png"
  $root = Get-Root
  $seen = $false
  foreach ($el in (All-Elements $root)) {
    try {
      if ($el.Current.Name -eq $title) { $seen = $true; continue }
      if ($seen -and $el.Current.Name -eq 'Restart now' -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
        Note "${label}: confirmation modal ready; watcher will click Restart now"
        return $el
      }
    } catch {}
  }
  Fail "${label}: modal Restart now button not found"
}
function Assert-StagingCleaned($label) {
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
  Record-State "$label-cleanup" | Out-Null
  if (-not $clean) { Fail "${label}: staging was not cleaned up after the confirmed install (C6)" }
  Note "${label}: staging cleaned (staged=null, install_attempt=null, package gone)"
}
function Assert-UpToDateCard($label) {
  Open-UpdatesCard $label
  try { Click-Button 'Check for application updates' 30 | Out-Null } catch { Click-Button 'Check now' 30 | Out-Null }
  $deadline = (Get-Date).AddSeconds(300)
  while ((Get-Date) -lt $deadline) {
    if (Test-TextPresent 'Up to date') {
      Note "${label}: Updates card shows Up to date"
      Save-Shot "ui-$label-up-to-date.png"
      return
    }
    Start-Sleep 3
  }
  Save-Shot "fail-$label-not-uptodate.png"; Dump-Tree "uia-$label-uptodate-fail.txt"
  Fail "${label}: Updates card did not reach Up to date on R2"
}
function New-ControlledProfile($name, $overrideUa, $extra) {
  $fp = (Invoke-Api 'GET' '/fingerprint/new' $null).fingerprint
  if (-not $fp -or -not $fp.navigator -or -not $fp.navigator.user_agent) { Fail 'GET /fingerprint/new returned no navigator.user_agent' }
  if ($overrideUa) {
    $fp.navigator.user_agent = $overrideUa
    $fp | Add-Member -NotePropertyName ua_config -NotePropertyValue ([pscustomobject]@{ schema_version = 1; mode = 'browser'; selected = $null; custom_override = $true }) -Force
  }
  $body = @{ name = $name; fingerprint = $fp }
  if ($extra) { foreach ($k in $extra.Keys) { $body[$k] = $extra[$k] } }
  $meta = Invoke-Api 'POST' '/profiles' $body
  Note "profile created via API: $name id=$($meta.id)"
  return $meta
}
function Wait-ProfileStopped($profileId, $label) {
  $deadline = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $deadline) {
    $running = Invoke-Api 'GET' '/running' $null
    $ids = @()
    if ($running -is [array]) { $ids = @($running | ForEach-Object { $_.profile_id }) }
    elseif ($running -and $running.PSObject.Properties['running']) { $ids = @($running.running | ForEach-Object { $_.profile_id }) }
    if ($ids -notcontains $profileId) { Note "${label}: profile stopped"; return }
    Start-Sleep 3
  }
  Fail "${label}: profile did not stop within 120s"
}

function Minimize-HostConsole {
  # The runner host console sits over the desktop and hides installer
  # dialogs in screenshots; minimize it (evidence hygiene only).
  try {
    foreach ($w in [WinEnum]::TopWindows()) {
      if ($w.Class -match 'CASCADIA|PseudoConsole|ConsoleWindowClass') {
        [Win32]::ShowWindow([IntPtr]$w.Hwnd, 6) | Out-Null
        Note "minimized runner host console window (hwnd=$($w.Hwnd))"
      }
    }
  } catch { Note "host console minimize failed: $($_.Exception.Message)" }
  # Dismiss the runner's paging-file notice if present; it obscures
  # installer dialogs in screenshots. Harmless OS notice, recorded.
  try {
    $found = [WinEnum]::FindDialogWithButton('OK')
    if ($found) {
      $parts = $found -split '\|', 4
      if ($parts[2] -eq 'System Properties') {
        [WinEnum]::ClickButton([int64]$parts[3])
        Note 'dismissed runner System Properties paging-file notice'
      }
    }
  } catch {}
}

# ================= main =================
$script:exeLock = $null
$script:aclApplied = $false
try {
  Note "scenario: $Scenario"
  Minimize-HostConsole
  Note "evidence dir: $ev"
  Note "setup exe: $SetupExe"
  if (-not (Test-Path $SetupExe)) { Fail "R1 setup exe not found: $SetupExe" }
  $setupItem = Get-Item $SetupExe
  $r1Sha = Sha256-File $SetupExe
  $script:summary.hashes['r1_setup_sha256'] = $r1Sha
  Note "R1 setup: $($setupItem.Name) $($setupItem.Length) bytes sha256 $r1Sha"
  if ($r1Sha -ne $ExpectedR1Sha256) { Fail "R1 setup sha256 $r1Sha != pinned $ExpectedR1Sha256" }
  if (Test-Path $appData) { Note 'WARNING: app-data dir already exists on this runner; not a clean state' }
  $installDir = Split-Path $exe -Parent

  # ---- Phase 1: genuine R1 install + first launch ----
  Run-Phase '1-install-r1' {
    $p = Start-Process $SetupExe -ArgumentList '/S' -Wait -PassThru
    Note "R1 silent install exit code: $($p.ExitCode) pid=$($p.Id)"
    $script:summary.observations['r1_install_exit_code'] = $p.ExitCode
    if ($p.ExitCode -ne 0) { Fail 'silent install of R1 failed' }
    Start-Sleep 3
    if (-not (Test-Path $exe)) { Fail "installed exe not found: $exe" }
    $fv = Get-ExeVersion
    Note "installed exe FileVersion: $fv sha256 $(Get-ExeHash)"
    if ($fv -ne $R1Version) { Fail "installed FileVersion $fv, expected $R1Version" }
    $script:summary.hashes['r1_exe_sha256'] = Get-ExeHash
    Note "install dir contents:"
    Get-ChildItem $installDir -Recurse -File | ForEach-Object {
      Note "  $($_.FullName.Substring($installDir.Length).TrimStart('\')) $($_.Length) bytes"
    }
    Start-Process $exe
    for ($i = 0; $i -lt 120 -and -not (Test-Path $settingsPath); $i++) { Start-Sleep 1 }
    if (-not (Test-Path $settingsPath)) { Fail 'settings.json was not created on first launch' }
    Force-Stop-App 'settings edit (setup, before any install phase)'
    $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
    $settings.api_enabled = $true
    $settings.minimize_to_tray = $false
    $settings | ConvertTo-Json -Depth 10 | Set-Content $settingsPath
    Note 'settings: api_enabled=true, minimize_to_tray=false (rig-controlled)'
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
    Record-State 'phase1' | Out-Null
  }

  # ---- Phase 2: controlled profiles / data ----
  $script:profiles = [ordered]@{}
  $script:overrideUa = $null
  Run-Phase '2-profiles-data' {
    if ($Scenario -eq 'success') {
      # Stored proxy (config only; the endpoint is a dead loopback
      # port on purpose - this tests config preservation, not proxy
      # traffic, and is labelled as such).
      $proxy = Invoke-Api 'POST' '/proxies' @{
        kind = 'socks5'; host = '127.0.0.1'; port = 11080
        username = 's6fuser'; password = 's6fpass'; name = 'S6F Proxy'
      }
      $script:proxyId = $proxy.id
      Note "stored proxy created: id=$($proxy.id) $($proxy.kind) $($proxy.host):$($proxy.port) (dead loopback endpoint, config-preservation only)"
      $proxyList = Invoke-Api 'GET' '/proxies' $null
      ($proxyList | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'proxies-before.json')

      # Unpacked test extension, installed through the app's API.
      $extDir = Join-Path $env:RUNNER_TEMP 's6f-extension'
      New-Item -ItemType Directory -Force $extDir | Out-Null
      @{
        manifest_version = 3; name = 'S6F Test Extension'; version = '1.2.3'
        description = 'Stage 6F disposable test extension'
        background = @{ service_worker = 'bg.js' }
        action = @{ default_title = 'S6F' }
      } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $extDir 'manifest.json')
      "chrome.runtime.onInstalled.addListener(() => {});" | Set-Content (Join-Path $extDir 'bg.js')
      $ext = Invoke-Api 'POST' '/extensions' @{ path = $extDir }
      $script:extensionId = $ext.id
      Note "extension installed via API: id=$($ext.id) name=$($ext.name) version=$($ext.version)"
      $extList = Invoke-Api 'GET' '/extensions' $null
      ($extList | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'extensions-before.json')

      # Bookmarks: one bound to the S6F folder, one global.
      $bm1 = Invoke-Api 'POST' '/bookmarks' @{ url = 'https://example.com/s6f-folder-bookmark'; title = 'S6F Folder Bookmark'; folder = 'S6F' }
      $bm2 = Invoke-Api 'POST' '/bookmarks' @{ url = 'https://example.org/s6f-global-bookmark'; title = 'S6F Global Bookmark'; folder = '' }
      Note "bookmarks created: $($bm1.id) (folder S6F), $($bm2.id) (global)"
      $bmList = Invoke-Api 'GET' '/bookmarks' $null
      ($bmList | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'bookmarks-before.json')
    }

    $fp0 = (Invoke-Api 'GET' '/fingerprint/new' $null).fingerprint
    $script:overrideUa = "$($fp0.navigator.user_agent) S6F-OVERRIDE"
    if ($Scenario -eq 'success') {
      $script:profiles['full'] = New-ControlledProfile 'S6F Full' $script:overrideUa @{
        folder = 'S6F'; notes = '6F full profile'; color = '#2FCB80'
        proxy_id = $script:proxyId; extensions = @($script:extensionId)
      }
      $script:profiles['browsing'] = New-ControlledProfile 'S6F Browsing' $null @{ folder = 'S6F' }
      $script:profiles['control'] = New-ControlledProfile 'S6F Control' $null @{}
    } else {
      $script:profiles['full'] = New-ControlledProfile 'S6F Full' $script:overrideUa @{}
    }
    Start-Sleep 3
    $profFile = Find-ProfileFile 'S6F Full'
    if (-not $profFile) { Fail 'S6F Full profile file not stored' }
    $prof = Get-Content $profFile -Raw | ConvertFrom-Json
    if ($prof.navigator.user_agent -ne $script:overrideUa) { Fail "manual UA override not stored verbatim: $($prof.navigator.user_agent)" }
    if ($prof.ua_config.custom_override -ne $true) { Fail 'manual UA override stored without custom_override' }
    Note "manual UA override stored verbatim: $($script:overrideUa)"
    Copy-Item $profFile (Join-Path $ev 'profile-s6f-full-before.json') -Force

    if ($Scenario -eq 'success') {
      # Browsing data in S6F Browsing: genuine navigation, cookie,
      # local storage and history through the profile's CDP endpoint.
      $bid = $script:profiles['browsing'].id
      $started = Invoke-Api 'POST' "/profiles/$bid/start" @{}
      Note "browsing profile started: pid=$($started.pid) cdp=$($started.cdp.http_url) cdp_error=$($started.cdp_error)"
      if (-not $started.cdp) { Fail "browsing profile start returned no CDP endpoint: $($started.cdp_error)" }
      Start-Sleep 5
      $wsUrl = Get-ProfileTargetWs $started.cdp.http_url
      if (-not $wsUrl) { Fail 'no page target on the browsing profile CDP endpoint' }
      $nav = Invoke-Cdp $wsUrl @(
        @{ method = 'Page.enable'; params = @{} },
        @{ method = 'Page.navigate'; params = @{ url = 'https://example.com/s6f-history-one' } }
      )
      Note "CDP navigate example.com: $($nav['Page.navigate'] | ConvertTo-Json -Depth 4 -Compress)"
      Start-Sleep 6
      $eval = Invoke-Cdp $wsUrl @(
        @{ method = 'Runtime.evaluate'; params = @{ expression = "document.cookie='s6f_cookie=crumb1; path=/; max-age=86400'; localStorage.setItem('s6f_key','s6f_value'); document.title + '|' + document.cookie + '|' + localStorage.getItem('s6f_key')"; returnByValue = $true } }
      )
      $evalVal = $eval['Runtime.evaluate'].result.result.value
      Note "CDP evaluate (title|cookie|localStorage): $evalVal"
      if ("$evalVal" -notmatch 's6f_cookie=crumb1') { Fail 'genuine cookie was not set in the browsing profile' }
      $nav2 = Invoke-Cdp $wsUrl @(
        @{ method = 'Page.navigate'; params = @{ url = 'https://example.org/s6f-history-two' } }
      )
      Start-Sleep 6
      $targets = Invoke-RestMethod "$($started.cdp.http_url)/json/list" -TimeoutSec 10
      ($targets | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $ev 'cdp-targets-browsing.json')
      Invoke-Api 'POST' "/profiles/$bid/stop" @{} | Out-Null
      Wait-ProfileStopped $bid 'browsing-stop'
      Start-Sleep 3
      # Imported cookie through the app's cookie API (stopped profile).
      $expires = [DateTimeOffset]::UtcNow.AddDays(30).ToUnixTimeSeconds()
      $imp = Invoke-Api 'POST' "/profiles/$bid/cookies" @{
        cookies = @(@{ domain = '.example.net'; name = 's6f_imported'; value = 'imported1'; path = '/'; expires = $expires; secure = $true })
      }
      Note "cookie import via API: imported=$($imp.imported)"
      $cookies = Invoke-Api 'GET' "/profiles/$bid/cookies" $null
      ($cookies | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'cookies-browsing-before.json')
      $cookieNames = @($cookies.cookies | ForEach-Object { $_.name })
      Note "browsing profile cookies before update: $($cookieNames -join ', ')"
      if ($cookieNames -notcontains 's6f_cookie' -or $cookieNames -notcontains 's6f_imported') {
        Fail "expected cookies missing before update: $($cookieNames -join ', ')"
      }

      # Launch S6F Full once so bookmarks/extension materialize in its
      # Chromium user-data dir. Its proxy endpoint is dead loopback,
      # so only a data: navigation is attempted (config test).
      $fid = $script:profiles['full'].id
      $startedFull = Invoke-Api 'POST' "/profiles/$fid/start" @{}
      Note "full profile started: pid=$($startedFull.pid) cdp=$($startedFull.cdp.http_url) cdp_error=$($startedFull.cdp_error)"
      Start-Sleep 8
      if ($startedFull.cdp) {
        $targetsFull = Invoke-RestMethod "$($startedFull.cdp.http_url)/json/list" -TimeoutSec 10
        ($targetsFull | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $ev 'cdp-targets-full.json')
        foreach ($t in $targetsFull) { Note "full profile CDP target: type=$($t.type) url=$($t.url)" }
      }
      Invoke-Api 'POST' "/profiles/$fid/stop" @{} | Out-Null
      Wait-ProfileStopped $fid 'full-stop'
      Start-Sleep 3
      # Where did Chromium user-data land? Record the app-data tree.
      Get-ChildItem $appData -Directory | ForEach-Object {
        $count = @(Get-ChildItem $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue).Count
        Note "app-data dir: $($_.Name) ($count files)"
      }
    }
  }

  # ---- Phase 3: stage R2, Later, quit, relaunch (deferred) ----
  Run-Phase '3-stage-later-relaunch' {
    Wait-StagedReady 'phase3'
    Ensure-Deferred 'phase3'
    Save-Shot 'ui-phase3-deferred.png'
    Record-State 'phase3-deferred' | Out-Null
    Quit-App-Normal 'phase3-quit'
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'phase3: ordinary quit installed something' }
    $rec = Record-State 'phase3-after-quit'
    if (-not $rec.staged -or $rec.deferred_version -ne $R2Version) { Fail 'phase3: deferral/staged did not persist across quit' }
    Relaunch-R1 'phase3-relaunch'
    if (Dismiss-UpdatePromptIfPresent 'phase3-relaunch') {
      Fail 'phase3: update prompt re-asked after Later + relaunch'
    }
    Assert-Staged 'phase3-relaunch' | Out-Null
    Open-UpdatesCard 'phase3'
    $deferredText = "Update $R2Version is ready. You chose to install it later."
    $deadline = (Get-Date).AddSeconds(300)
    $lastRefresh = Get-Date
    $uiOk = $false
    while ((Get-Date) -lt $deadline) {
      if (Test-TextPresent $deferredText) { $uiOk = $true; break }
      if (((Get-Date) - $lastRefresh).TotalSeconds -gt 20) { Refresh-UpdatesCard; $lastRefresh = Get-Date }
      Start-Sleep 3
    }
    if (-not $uiOk) { Save-Shot 'fail-phase3-ui.png'; Dump-Tree 'uia-phase3-ui-fail.txt'; Fail 'phase3: deferred wording not shown after relaunch' }
    Save-Shot 'ui-phase3-deferred-relaunched.png'
    Record-State 'phase3-relaunched' | Out-Null
  }

  # ---- Scenario phases ----
  if ($Scenario -eq 'success') {
    # 6F.5 inventories + 6F.1(a)/(e). The app is running R1 with the
    # deferred card open. Quit for a stable inventory, take the
    # before-inventory + hash-verified backup, relaunch+quit once to
    # measure plain-launch volatile writes, then update.
    Run-Phase '4-inventory-before' {
      Quit-App-Normal 'inv-quit'
      Start-Sleep 3
      $script:invBefore = Get-Inventory 'before'
      # Backup copy of everything hashed except the update mechanism's
      # own staging dir (its package is asserted by hash separately);
      # verify every copied file against the inventory hash.
      $backupRoot = Join-Path $env:RUNNER_TEMP 's6f-backup'
      if (Test-Path $backupRoot) { Remove-Item $backupRoot -Recurse -Force }
      New-Item -ItemType Directory -Force $backupRoot | Out-Null
      $copied = 0; $verified = 0; $skipped = @()
      foreach ($f in $script:invBefore.files) {
        if ($f.path -like 'update-staging\*') { $skipped += $f.path; continue }
        if (-not $f.sha256) { $skipped += "$($f.path) (unhashable: $($f.error))"; continue }
        $dest = Join-Path $backupRoot $f.path
        New-Item -ItemType Directory -Force (Split-Path $dest -Parent) | Out-Null
        Copy-Item (Join-Path $appData $f.path) $dest -Force
        $copied++
        if ((Sha256-File $dest) -eq $f.sha256) { $verified++ }
        else { Fail "backup copy hash mismatch: $($f.path)" }
      }
      Note "backup: $copied files copied, $verified hash-verified, skipped: $($skipped -join '; ')"
      $script:summary.observations['backup'] = [ordered]@{ copied = $copied; verified = $verified; skipped = $skipped }
      # Empirical volatile baseline: plain R1 relaunch + quit, no update.
      Relaunch-R1 'volatile-relaunch'
      Quit-App-Normal 'volatile-quit'
      Start-Sleep 3
      $script:invVolatile = Get-Inventory 'volatile-baseline'
      $script:volatileDiffs = Compare-Inventory $script:invBefore $script:invVolatile 'volatile-baseline'
      $script:volatilePaths = @($script:volatileDiffs | ForEach-Object { $_.path })
      Note "volatile baseline: $($script:volatilePaths.Count) files change on a plain R1 relaunch"
      Relaunch-R1 'pre-update-relaunch'
      Open-UpdatesCard 'pre-update'
      Record-State 'pre-update' | Out-Null
    }

    Run-Phase '5-restart-now-success' {
      $confirmBtn = Prepare-RestartNow 'success'
      $watch = Watch-Install 'success' 'success' 600 $confirmBtn
      $script:summary.observations['watch_success'] = $watch
      if ($watch.result -ne 'health-r2') {
        Save-Shot 'fail-success-watch.png'; Record-State 'success-watch-fail' | Out-Null
        Fail "success: watcher result $($watch.result), health R2 not observed"
      }
      if (-not $watch.installerSeen) { Fail 'success: installer process was never observed by the 100 ms watch' }
      Assert-HealthVersion $R2Version 'success' | Out-Null
      if ((Get-ExeVersion) -ne $R2Version) { Fail "success: exe FileVersion $(Get-ExeVersion), expected $R2Version" }
      $script:summary.hashes['r2_exe_sha256'] = Get-ExeHash
      Note "success: exe FileVersion $R2Version sha256 $(Get-ExeHash)"
      Save-Shot 'ui-success-after-install.png'
      Record-State 'success-installed' | Out-Null
      if (-not (Activate-App)) { Fail 'success: could not activate R2 window' }
      $gateOk = $false
      for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
      if (-not $gateOk) { Save-Shot 'fail-success-gate.png'; Dump-Tree 'uia-success-gate-fail.txt'; Fail 'success: main UI did not appear on R2' }
      Dismiss-WhatsNew
      Assert-StagingCleaned 'success'
      Assert-UpToDateCard 'success'
    }

    Run-Phase '6-verify-profiles-after' {
      # Identity / UA / proxy / extension / bookmarks / cookies via API.
      $list = Invoke-Api 'GET' '/profiles' $null
      ($list | ConvertTo-Json -Depth 8) | Set-Content (Join-Path $ev 'profiles-after.json')
      foreach ($key in @('full', 'browsing', 'control')) {
        $id = $script:profiles[$key].id
        $stored = Invoke-Api 'GET' "/profiles/$id" $null
        ($stored | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $ev "profile-$key-after.json")
        Note "profile $key after: name=$($stored.name) proxy_id=$($stored._meta.proxy_id) folder=$($stored._meta.folder) extensions=$($stored._meta.extensions -join ',')"
      }
      $full = Invoke-Api 'GET' "/profiles/$($script:profiles['full'].id)" $null
      if ($full.navigator.user_agent -ne $script:overrideUa) { Fail "UA override not preserved verbatim after update: $($full.navigator.user_agent)" }
      if ($full.ua_config.custom_override -ne $true) { Fail 'UA custom_override flag lost after update' }
      if ($full._meta.proxy_id -ne $script:proxyId) { Fail "proxy binding lost after update: $($full._meta.proxy_id) != $($script:proxyId)" }
      if (@($full._meta.extensions) -notcontains $script:extensionId) { Fail 'extension binding lost after update' }
      Note 'full profile: UA override verbatim, proxy binding and extension binding preserved'
      $proxyList = @(Invoke-Api 'GET' '/proxies' $null)
      ($proxyList | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'proxies-after.json')
      if (@($proxyList | ForEach-Object { $_.id }) -notcontains $script:proxyId) { Fail 'stored proxy missing after update' }
      $extList = @(Invoke-Api 'GET' '/extensions' $null)
      ($extList | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'extensions-after.json')
      $extAfter = @($extList | Where-Object { $_.id -eq $script:extensionId })
      if ($extAfter.Count -ne 1 -or $extAfter[0].version -ne '1.2.3') { Fail 'extension library entry not preserved after update' }
      Note "extension preserved: $($extAfter[0].name) $($extAfter[0].version)"
      $bmList = @(Invoke-Api 'GET' '/bookmarks' $null)
      ($bmList | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'bookmarks-after.json')
      $bmUrls = @($bmList | ForEach-Object { $_.url })
      if ($bmUrls -notcontains 'https://example.com/s6f-folder-bookmark' -or $bmUrls -notcontains 'https://example.org/s6f-global-bookmark') {
        Fail "bookmarks not preserved after update: $($bmUrls -join ', ')"
      }
      Note 'bookmarks preserved'
      $cookies = Invoke-Api 'GET' "/profiles/$($script:profiles['browsing'].id)/cookies" $null
      ($cookies | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'cookies-browsing-after.json')
      $cookieMap = @{}
      foreach ($c in $cookies.cookies) { $cookieMap[$c.name] = $c.value }
      Note "browsing cookies after update: $($cookieMap.Keys -join ', ')"
      if ($cookieMap['s6f_cookie'] -ne 'crumb1' -or $cookieMap['s6f_imported'] -ne 'imported1') {
        Fail 'cookie values not preserved after update'
      }
      Note 'cookies preserved with values'
      Copy-Item (Find-ProfileFile 'S6F Full') (Join-Path $ev 'profile-s6f-full-after.json') -Force
    }

    Run-Phase '7-inventory-after' {
      Quit-App-Normal 'inv-after-quit'
      Start-Sleep 3
      $script:invAfter = Get-Inventory 'after'
      # Diff against the volatile baseline (the state immediately
      # before the update relaunch) and against the original before.
      $diffs = Compare-Inventory $script:invVolatile $script:invAfter 'after-vs-volatile-baseline'
      $classified = @(); $unexplained = @()
      foreach ($d in $diffs) {
        $class = Get-DiffClass $d.path $script:volatilePaths
        $entry = [ordered]@{ path = $d.path; change = $d.change; class = $class }
        if ($class) { $classified += $entry } else { $unexplained += $entry }
      }
      $report = [ordered]@{
        compared = 'after (R2 started, verified, quit) vs volatile-baseline (R1, pre-update)'
        totalDiffs = $diffs.Count; classified = $classified; unexplained = $unexplained
      }
      ($report | ConvertTo-Json -Depth 6) | Set-Content (Join-Path $ev 'inventory-classification.json')
      foreach ($c in $classified) { Note "  classified diff $($c.change): $($c.path) [$($c.class)]" }
      if ($unexplained.Count -gt 0) {
        foreach ($u in $unexplained) { Note "  UNEXPLAINED diff $($u.change): $($u.path)" }
        Fail "inventory: $($unexplained.Count) unexplained file diffs across the update (see inventory-classification.json)"
      }
      Note "inventory: all $($diffs.Count) diffs classified; profile/config files byte-identical unless listed above"
      # Settings field diff (redacted).
      $settingsAfter = Get-Content $settingsPath -Raw | ConvertFrom-Json
      $redacted = [ordered]@{}
      foreach ($prop in $settingsAfter.PSObject.Properties) {
        if ($prop.Name -match 'secret|token|password') { $redacted[$prop.Name] = '[redacted]' }
        else { $redacted[$prop.Name] = $prop.Value }
      }
      ($redacted | ConvertTo-Json -Depth 8) | Set-Content (Join-Path $ev 'settings-after-redacted.json')
    }
  }


  if ($Scenario -eq 'fail-exe-lock') {
    # Proven behaviour (runs 50153656010, 50155527860, 50157769720):
    # a sharing lock on the exe does NOT make this installer fail -
    # it terminates the locking process (even a SYSTEM helper that
    # refuses close/query-end-session) and then installs genuinely.
    # This scenario asserts exactly that, honestly labelled; the
    # failure-before-replacing-the-exe case is fail-exe-acl.
    $script:summary.observations['induced_failure_mechanism'] = 'SYSTEM helper process (scheduled task) holds the installed exe open with FileShare.Read (denies write/delete sharing) and refuses close/query-end-session - genuine OS sharing lock; expected installer behaviour per prior runs: terminate the locker, then install'
    Run-Phase '4-arm-lock' {
      Note "induced mechanism: $($script:summary.observations['induced_failure_mechanism'])"
      $helperScript = Join-Path $env:RUNNER_TEMP 's6f-lock-helper.ps1'
      $signal = Join-Path $env:RUNNER_TEMP 's6f-lock-held.txt'
      if (Test-Path $signal) { Remove-Item $signal -Force }
      @'
param([string]$Exe, [string]$Signal)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @"
using System;
using System.Windows.Forms;
public class LockForm : Form {
  protected override void WndProc(ref Message m) {
    if (m.Msg == 0x0011) { m.Result = IntPtr.Zero; return; }
    if (m.Msg == 0x0010) { return; }
    base.WndProc(ref m);
  }
  protected override void OnFormClosing(FormClosingEventArgs e) { e.Cancel = true; }
}
"@
$lock = [System.IO.File]::Open($Exe, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
$form = New-Object LockForm
$form.Text = 'S6F lock helper'
Set-Content $Signal $PID
[System.Windows.Forms.Application]::Run($form)
'@ | Set-Content $helperScript
      $pwshPath = (Get-Command pwsh).Source
      $action = New-ScheduledTaskAction -Execute $pwshPath -Argument "-NoProfile -File `"$helperScript`" -Exe `"$exe`" -Signal `"$signal`""
      $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
      Register-ScheduledTask -TaskName 'S6FLockHelper' -Action $action -Principal $principal -Force | Out-Null
      Start-ScheduledTask -TaskName 'S6FLockHelper'
      $deadline = (Get-Date).AddSeconds(60)
      while (-not (Test-Path $signal) -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
      if (-not (Test-Path $signal)) { Fail 'lock helper did not acquire the exe sharing lock' }
      $script:lockHelperPid = [int](Get-Content $signal -Raw)
      Note "exe sharing lock held by SYSTEM helper pid=$($script:lockHelperPid)"
      Record-State 'lock-armed' | Out-Null
      Save-Shot 'ui-lock-armed.png'
    }
    Run-Phase '5-restart-now-locked-exe' {
      $confirmBtn = Prepare-RestartNow 'locked'
      $watch = Watch-Install 'locked' 'success' 600 $confirmBtn
      $script:summary.observations['watch_locked'] = $watch
      Save-Shot 'ui-locked-after-installer.png'
      $helperAlive = [bool](Get-Process -Id $script:lockHelperPid -ErrorAction SilentlyContinue)
      Note "locked: SYSTEM lock helper alive after installer: $helperAlive"
      $script:summary.observations['lock_helper_alive_after_installer'] = $helperAlive
      $rec = Record-State 'locked-after'
      if ($watch.result -ne 'health-r2') {
        Fail "locked: watcher result $($watch.result) - neither genuine success nor the proven locker-termination outcome"
      }
      if ($helperAlive) { Fail 'locked: helper survived yet install succeeded - lock was not actually held' }
      Assert-HealthVersion $R2Version 'locked' | Out-Null
      if ((Get-ExeVersion) -ne $R2Version) { Fail "locked: exe FileVersion $(Get-ExeVersion), expected $R2Version" }
      Note 'locked: installer terminated the SYSTEM locking process and installed genuinely (sharing lock does not block this installer; no false success - health/exe are R2)'
      if (-not (Activate-App)) { Fail 'locked: could not activate R2 window' }
      $gateOk = $false
      for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
      if (-not $gateOk) { Fail 'locked: main UI did not appear on R2' }
      Dismiss-WhatsNew
      Assert-StagingCleaned 'locked'
      Assert-UpToDateCard 'locked'
      try { Stop-ScheduledTask -TaskName 'S6FLockHelper' -ErrorAction SilentlyContinue } catch {}
      $script:lockHelperPid = $null
    }
  }

  if ($Scenario -eq 'fail-exe-acl') {
    $mechanism = if ($Scenario -eq 'fail-exe-lock') {
      'SYSTEM helper process (scheduled task) holds the installed exe open with FileShare.Read (denies write/delete sharing) and refuses close/query-end-session - genuine OS sharing lock the per-user installer cannot kill away'
    } else {
      'NTFS granular deny ACL (write-data/append/delete/write-attributes) for the current user on the installed exe (icacls /deny) - genuine OS ACL; read/execute still allowed'
    }
    $script:summary.observations['induced_failure_mechanism'] = $mechanism
    Run-Phase '4-arm-blocker' {
      Note "induced failure mechanism: $mechanism"
      $script:exeHashBeforeBlock = Get-ExeHash
      if ($Scenario -eq 'fail-exe-lock') {
        # The lock is held by a separate helper process with a window
        # that refuses close/query-end-session, so the installer's
        # Restart Manager cannot simply close the locker (an in-rig
        # lock got the rig itself terminated in run 50153656010).
        $helperScript = Join-Path $env:RUNNER_TEMP 's6f-lock-helper.ps1'
        $signal = Join-Path $env:RUNNER_TEMP 's6f-lock-held.txt'
        if (Test-Path $signal) { Remove-Item $signal -Force }
        @'
param([string]$Exe, [string]$Signal)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -ReferencedAssemblies System.Windows.Forms -TypeDefinition @"
using System;
using System.Windows.Forms;
public class LockForm : Form {
  protected override void WndProc(ref Message m) {
    if (m.Msg == 0x0011) { m.Result = IntPtr.Zero; return; } // WM_QUERYENDSESSION: refuse
    if (m.Msg == 0x0010) { return; } // WM_CLOSE: ignore
    base.WndProc(ref m);
  }
  protected override void OnFormClosing(FormClosingEventArgs e) { e.Cancel = true; }
}
"@
$lock = [System.IO.File]::Open($Exe, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
$form = New-Object LockForm
$form.Text = 'S6F lock helper'
Set-Content $Signal $PID
[System.Windows.Forms.Application]::Run($form)
'@ | Set-Content $helperScript
        # Run the helper as SYSTEM via a scheduled task: the
        # per-user installer cannot terminate a SYSTEM process, so
        # Restart Manager cannot simply kill the locker (it did kill
        # a same-user helper in run 50155527860 and then succeeded).
        $pwshPath = (Get-Command pwsh).Source
        $action = New-ScheduledTaskAction -Execute $pwshPath -Argument "-NoProfile -File `"$helperScript`" -Exe `"$exe`" -Signal `"$signal`""
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
        Register-ScheduledTask -TaskName 'S6FLockHelper' -Action $action -Principal $principal -Force | Out-Null
        Start-ScheduledTask -TaskName 'S6FLockHelper'
        Note 'lock helper started as SYSTEM via scheduled task S6FLockHelper'
        $deadline = (Get-Date).AddSeconds(60)
        while (-not (Test-Path $signal) -and (Get-Date) -lt $deadline) { Start-Sleep 1 }
        if (-not (Test-Path $signal)) { Fail 'lock helper did not acquire the exe sharing lock' }
        $script:lockHelperPid = [int](Get-Content $signal -Raw)
        Note "exe sharing lock held by SYSTEM helper pid=$($script:lockHelperPid) (FileShare.Read: others may read/execute, not write/delete; helper refuses close/query-end-session)"
      } else {
        $out = & icacls $exe /deny "$($env:USERNAME):(WD,AD,DE,WA,WEA)" 2>&1
        Note "icacls deny output: $out"
        $script:aclApplied = $true
        $acl = Get-Acl $exe
        ($acl | Format-List | Out-String) | Set-Content (Join-Path $ev 'exe-acl-armed.txt')
        Note 'exe deny-write/delete ACL armed'
      }
      Record-State 'blocker-armed' | Out-Null
      Save-Shot 'ui-blocker-armed.png'
    }

    Run-Phase '5-restart-now-blocked' {
      $confirmBtn = Prepare-RestartNow 'blocked'
      $watch = Watch-Install 'blocked' 'failure' 420 $confirmBtn
      $script:summary.observations['watch_blocked'] = $watch
      Save-Shot 'ui-blocked-after-installer.png'
      if ($script:lockHelperPid) {
        $helperAlive = [bool](Get-Process -Id $script:lockHelperPid -ErrorAction SilentlyContinue)
        Note "blocked: lock helper pid=$($script:lockHelperPid) alive after installer: $helperAlive"
        $script:summary.observations['lock_helper_alive_after_installer'] = $helperAlive
      }
      $rec = Record-State 'blocked-after'
      Note "blocked outcome: exe=$($rec.exeFileVersion) health=$($rec.health) installerSeen=$($watch.installerSeen) appExitedMs=$($watch.appExitedMs) dialog=$([bool]$watch.dialog)"
      if (-not $watch.installerSeen) { Fail 'blocked: installer process was never observed' }
      if ($null -eq $watch.appExitedMs) { Fail 'blocked: old app never exited, so failure-after-exit is not demonstrated' }
      if ($rec.exeFileVersion -ne $R1Version) {
        Fail "DEFECT-CANDIDATE blocked: exe FileVersion is $($rec.exeFileVersion) after the blocked install (expected old $R1Version intact)"
      }
      if ((Get-ExeHash) -ne $script:exeHashBeforeBlock) {
        Fail 'DEFECT-CANDIDATE blocked: exe bytes changed despite the blocker (installer replaced/corrupted the exe before failing)'
      }
      Note 'blocked: old exe intact byte-identical (failure before replacing the exe, after the old app exited)'
      if (-not $rec.staged -or $rec.staged.sha256 -ne $ExpectedR2Sha256 -or $rec.staged.packageSha256 -ne $ExpectedR2Sha256) {
        Fail 'DEFECT-CANDIDATE blocked: staged package did not survive byte-identical'
      }
      Note 'blocked: staged package survived byte-identical'
      if (-not $rec.install_attempt -or $rec.install_attempt.version -ne $R2Version) {
        Fail 'DEFECT-CANDIDATE blocked: install_attempt record missing/wrong after blocked install'
      }
      Note "blocked: install_attempt preserved (version=$($rec.install_attempt.version) from=$($rec.install_attempt.from_version))"
    }

    Run-Phase '6-old-version-returns' {
      $h = Get-HealthFast
      if (-not $h) {
        Note 'old app is not running after the blocked install; rig relaunches the old exe (recorded, not hidden)'
        $script:summary.observations['rig_relaunched_old_after_block'] = $true
        Start-Process $exe
      }
      Assert-HealthVersion $R1Version 'blocked-return' | Out-Null
      if (-not (Activate-App)) { Fail 'blocked-return: could not activate the old app window' }
      if (-not (Wait-Gate 600)) { Save-Shot 'fail-blocked-gate.png'; Dump-Tree 'uia-blocked-gate-fail.txt'; Fail 'blocked-return: main UI did not return on the old version' }
      Dismiss-WhatsNew
      Save-Shot 'ui-blocked-old-version-main.png'
      Open-UpdatesCardRaw 'blocked-return'
      $notConfirmed = "Installation of $R2Version was not confirmed"
      $noteText = 'The installer started, but this version is still running, so the update is not installed. The downloaded package is kept, and restarting now tries again.'
      $deadline = (Get-Date).AddSeconds(180)
      $lastRefresh = Get-Date
      $uiOk = $false
      while ((Get-Date) -lt $deadline) {
        if (Test-TextPresent $notConfirmed) { $uiOk = $true; break }
        if (((Get-Date) - $lastRefresh).TotalSeconds -gt 20) { Refresh-UpdatesCard; $lastRefresh = Get-Date }
        Start-Sleep 3
      }
      Save-Shot 'ui-blocked-not-confirmed.png'
      Dump-Tree 'uia-blocked-not-confirmed.txt'
      if (-not $uiOk) {
        Fail "DEFECT-CANDIDATE blocked-return: Updates card never showed the honest not-confirmed wording '$notConfirmed'"
      }
      Note "blocked-return: card shows '$notConfirmed'"
      if (Test-TextPresent $noteText) { Note 'blocked-return: card shows the kept-package/retry note verbatim' }
      else { Note 'blocked-return: WARNING kept-package note text not found verbatim (see UIA dump)' }
      if (Test-TextPresent 'Up to date') { Fail 'DEFECT blocked-return: card claims Up to date after a blocked install' }
      $retryBtn = Wait-Element 'Restart now' 30
      if (-not $retryBtn) { Fail 'DEFECT-CANDIDATE blocked-return: retry (Restart now) not offered' }
      Note 'blocked-return: retry (Restart now) is offered; no success claimed'
      Record-State 'blocked-return' | Out-Null
    }

    Run-Phase '7-remove-blocker-retry' {
      if ($script:lockHelperPid) { try { Stop-ScheduledTask -TaskName 'S6FLockHelper' -ErrorAction SilentlyContinue } catch {}; Stop-Process -Id $script:lockHelperPid -Force -ErrorAction SilentlyContinue; Note "exe sharing lock released (SYSTEM helper pid=$($script:lockHelperPid) stopped)"; $script:lockHelperPid = $null; Start-Sleep 2 }
      if ($script:aclApplied) {
        $out = & icacls $exe /remove:d "$($env:USERNAME)" 2>&1
        Note "icacls remove-deny output: $out"
        $script:aclApplied = $false
      }
      $confirmBtn = Prepare-RestartNow 'retry'
      $watch = Watch-Install 'retry' 'success' 600 $confirmBtn
      $script:summary.observations['watch_retry'] = $watch
      if ($watch.result -ne 'health-r2') {
        Save-Shot 'fail-retry-watch.png'; Record-State 'retry-watch-fail' | Out-Null
        Fail "retry: watcher result $($watch.result), health R2 not observed"
      }
      Assert-HealthVersion $R2Version 'retry' | Out-Null
      if ((Get-ExeVersion) -ne $R2Version) { Fail "retry: exe FileVersion $(Get-ExeVersion), expected $R2Version" }
      Save-Shot 'ui-retry-after-install.png'
      if (-not (Activate-App)) { Fail 'retry: could not activate R2 window' }
      $gateOk = $false
      for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
      if (-not $gateOk) { Save-Shot 'fail-retry-gate.png'; Fail 'retry: main UI did not appear on R2' }
      Dismiss-WhatsNew
      Assert-StagingCleaned 'retry'
      Assert-UpToDateCard 'retry'
      $prof = Get-Content (Find-ProfileFile 'S6F Full') -Raw | ConvertFrom-Json
      if ($prof.navigator.user_agent -ne $script:overrideUa) { Fail 'retry: UA override not preserved' }
      Note 'retry: update succeeded after blocker removal; staging cleaned; profile preserved'
    }
  }

  if ($Scenario -eq 'kill-installer') {
    $script:summary.observations['induced_failure_mechanism'] = 'rig process watcher kills every installer process (setup/uninstaller/NSIS temp) on sight at 100 ms polling - induced termination, not an installer-reported failure'
    Run-Phase '4-restart-now-kill-installer' {
      Note "induced failure mechanism: $($script:summary.observations['induced_failure_mechanism'])"
      $script:exeHashBeforeKill = Get-ExeHash
      $confirmBtn = Prepare-RestartNow 'kill'
      $watch = Watch-Install 'kill' 'kill' 420 $confirmBtn
      $script:summary.observations['watch_kill'] = $watch
      Save-Shot 'ui-kill-after.png'
      $rec = Record-State 'kill-after'
      Note "kill outcome: exe=$($rec.exeFileVersion) health=$($rec.health) installerSeen=$($watch.installerSeen) killedPids=$($watch.killedPids -join ',') appExitedMs=$($watch.appExitedMs)"
      if (-not $watch.installerSeen) { Fail 'kill: installer process was never observed, so nothing was induced' }
      if ($watch.killedPids.Count -eq 0) { Fail 'kill: no installer process was actually killed' }
      $script:killRec = $rec
    }

    Run-Phase '5-uncertain-never-success' {
      $rec = $script:killRec
      # Whatever the exe state, success must not be claimed: health
      # must not be R2-with-cleaned-staging unless the install truly
      # completed before the kill (then it is a genuine success and
      # the kill landed after completion - recorded as such).
      $exeIntactOld = ($rec.exeFileVersion -eq $R1Version -and (Get-ExeHash) -eq $script:exeHashBeforeKill)
      $script:summary.observations['kill_exe_intact_old'] = $exeIntactOld
      if ($rec.exeFileVersion -eq $R2Version) {
        Note 'kill: exe is already R2 - the install completed before the kill landed; verifying it is a genuine complete success, not a claim'
        $h = Get-HealthFast
        if (-not $h) { Start-Process $exe }
        Assert-HealthVersion $R2Version 'kill-completed' | Out-Null
        if (-not (Activate-App)) { Fail 'kill-completed: could not activate window' }
        $gateOk = $false
        for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
        if (-not $gateOk) { Fail 'kill-completed: main UI did not appear' }
        Dismiss-WhatsNew
        Assert-StagingCleaned 'kill-completed'
        Assert-UpToDateCard 'kill-completed'
        $script:summary.observations['kill_outcome'] = 'install completed before kill landed; genuine success verified'
        return
      }
      if (-not $exeIntactOld) {
        # Exe missing or changed but not R2: uncertain/corrupt state.
        # The app cannot claim success (it cannot start as R2); check
        # the staged package survives for recovery and record a
        # defect candidate with exact state. Do not hide it.
        Note "DEFECT-CANDIDATE kill: exe is neither intact $R1Version nor $R2Version (FileVersion=$($rec.exeFileVersion), hash=$(Get-ExeHash))"
        if (-not $rec.staged -or $rec.staged.packageSha256 -ne $ExpectedR2Sha256) {
          Fail 'DEFECT kill: exe damaged AND staged package did not survive byte-identical; no recovery path'
        }
        Note 'kill: staged package survived byte-identical; attempting labelled manual recovery with the staged installer'
        $manualSetup = Join-Path $env:RUNNER_TEMP 's6f-manual-recovery-setup.exe'
        Copy-Item (Get-StagedPackagePath (Read-State)) $manualSetup -Force
        $p = Start-Process $manualSetup -ArgumentList '/S' -Wait -PassThru
        Note "manual recovery install exit code: $($p.ExitCode)"
        if ($p.ExitCode -ne 0) { Fail "manual recovery install failed with exit $($p.ExitCode)" }
        Start-Sleep 3
        if ((Get-ExeVersion) -ne $R2Version) { Fail "manual recovery: exe FileVersion $(Get-ExeVersion), expected $R2Version" }
        Start-Process $exe
        Assert-HealthVersion $R2Version 'kill-manual-recovery' | Out-Null
        if (-not (Activate-App)) { Fail 'kill-manual-recovery: could not activate window' }
        $gateOk = $false
        for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
        Dismiss-WhatsNew
        Assert-StagingCleaned 'kill-manual-recovery'
        $script:summary.observations['kill_outcome'] = 'DEFECT-CANDIDATE: killed installer left exe neither intact-old nor new; app could not retry by itself; manual staged-package recovery worked'
        Fail 'DEFECT-CANDIDATE kill: installer killed mid-run left the exe neither intact-old nor new (see record-kill-after.json); manual recovery succeeded but the app itself had no retry path'
      }
      # Old exe intact: old version must return honestly.
      Note 'kill: old exe intact byte-identical'
      if (-not $rec.staged -or $rec.staged.packageSha256 -ne $ExpectedR2Sha256) {
        Fail 'DEFECT-CANDIDATE kill: staged package did not survive byte-identical'
      }
      $h = Get-HealthFast
      if (-not $h) {
        Note 'old app not running after the kill; rig relaunches the old exe (recorded)'
        $script:summary.observations['rig_relaunched_old_after_kill'] = $true
        Start-Process $exe
      }
      Assert-HealthVersion $R1Version 'kill-return' | Out-Null
      if (-not (Activate-App)) { Fail 'kill-return: could not activate old window' }
      if (-not (Wait-Gate 600)) { Save-Shot 'fail-kill-gate.png'; Fail 'kill-return: main UI did not return on old version' }
      Dismiss-WhatsNew
      Open-UpdatesCardRaw 'kill-return'
      $notConfirmed = "Installation of $R2Version was not confirmed"
      $deadline = (Get-Date).AddSeconds(180)
      $lastRefresh = Get-Date
      $uiOk = $false
      while ((Get-Date) -lt $deadline) {
        if (Test-TextPresent $notConfirmed) { $uiOk = $true; break }
        if (((Get-Date) - $lastRefresh).TotalSeconds -gt 20) { Refresh-UpdatesCard; $lastRefresh = Get-Date }
        Start-Sleep 3
      }
      Save-Shot 'ui-kill-not-confirmed.png'
      Dump-Tree 'uia-kill-not-confirmed.txt'
      if (-not $uiOk) { Fail "DEFECT-CANDIDATE kill-return: card never showed '$notConfirmed' after the killed installer" }
      if (Test-TextPresent 'Up to date') { Fail 'DEFECT kill-return: card claims Up to date after a killed installer' }
      Note 'kill-return: honest not-confirmed state shown; success never claimed'
      Record-State 'kill-return' | Out-Null
      $script:summary.observations['kill_outcome'] = 'old version returned, not-confirmed shown, retry preserved'
    }

    Run-Phase '6-retry-after-kill' {
      if ($script:summary.observations['kill_outcome'] -like '*completed before kill*') {
        Note 'retry not applicable: install had genuinely completed'
        return
      }
      $confirmBtn = Prepare-RestartNow 'kill-retry'
      $watch = Watch-Install 'kill-retry' 'success' 600 $confirmBtn
      $script:summary.observations['watch_kill_retry'] = $watch
      if ($watch.result -ne 'health-r2') { Fail "kill-retry: watcher result $($watch.result)" }
      Assert-HealthVersion $R2Version 'kill-retry' | Out-Null
      if ((Get-ExeVersion) -ne $R2Version) { Fail "kill-retry: exe FileVersion $(Get-ExeVersion)" }
      Save-Shot 'ui-kill-retry-after.png'
      if (-not (Activate-App)) { Fail 'kill-retry: could not activate R2 window' }
      $gateOk = $false
      for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
      if (-not $gateOk) { Fail 'kill-retry: main UI did not appear on R2' }
      Dismiss-WhatsNew
      Assert-StagingCleaned 'kill-retry'
      Assert-UpToDateCard 'kill-retry'
      Note 'kill-retry: retry succeeded; staging cleaned'
    }
  }

  Run-Phase 'final-quit' {
    if (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue) {
      Quit-App-Normal 'final-quit'
    } else {
      Note 'final-quit: app already quit (inventory phase); nothing to close'
    }
    Record-State 'final' | Out-Null
  }

  $script:summary.result = 'pass'
  Note "6F scenario $Scenario : ALL PHASES PASSED"
} catch {
  $script:summary.result = 'fail'
  $script:summary.error = "$($_.Exception.Message)"
  try { Save-Shot 'fail-final.png' } catch {}
  try { Dump-Tree 'uia-fail-final.txt' } catch {}
  try { Record-State 'fail-final' | Out-Null } catch {}
  try {
    $wins = [WinEnum]::TopWindows() | ForEach-Object { "$($_.Pid) $($_.Class) $($_.Title)" }
    $wins | Set-Content (Join-Path $ev 'top-windows-fail.txt')
  } catch {}
  # Cleanup only after failure is recorded: release induced blockers
  # so the workflow uninstall can proceed; stop the app.
  try { Stop-ScheduledTask -TaskName 'S6FLockHelper' -ErrorAction SilentlyContinue } catch {}; try { if ($script:lockHelperPid) { Stop-Process -Id $script:lockHelperPid -Force -ErrorAction SilentlyContinue } } catch {}
  try { if ($script:aclApplied) { & icacls $exe /remove:d "$($env:USERNAME)" | Out-Null; $script:aclApplied = $false } } catch {}
  Force-Stop-App 'failure cleanup'
} finally {
  $script:summary.phases = $script:phases
  $script:summary['ended_at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  ($script:summary | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $ev 'summary.json')
  Note "summary.json written: result=$($script:summary.result)"
}
if ($script:summary.result -ne 'pass') { exit 1 }
exit 0

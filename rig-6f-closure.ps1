# NEXORA - Stage 6F.6 + 6F.7 closure/concurrent rig (Windows runner)
#
# Disposable windows-latest runner, rehearsal channel only (R1 2.3.0
# installed from the 6E build artifact, R2 2.3.1 already published as
# the rehearsal repo's latest release; catalog seq6 read from the
# production pointer, read-only - this rig never publishes or moves
# any pointer). No staging state is seeded or faked: the app stages
# both updates through its own checks, profiles are real profile
# browsers launched through the app's local API, offline is a real
# program-scoped firewall block, and the refusing profile is a real
# profile browser whose whole process tree the rig suspends at OS
# level (NtSuspendProcess) so it cannot answer any close route.
#
# Scenarios (fail-fast; a real production defect stops the run and is
# reported as such, never worked around):
#   6F.7 concurrent app + catalog checks (double trigger, both ready)
#   6F.7 both ready: Later (app) leaves catalog untouched;
#        Discard (catalog) leaves app untouched; re-stage catalog;
#        Activate (catalog) leaves app untouched; ordinary restart
#        applies catalog seq6, app staged/deferred intact; rollback
#        + restart + re-stage seq6 for the offline scenario
#   6F.7 offline + deferred app + staged catalog: firewall block,
#        quit, relaunch offline, deferral/staged/catalog-staged
#        intact, offline checks fail honestly, nothing installs
#   6F.7 reset attempt while staged: Delete-all-data dialog opened
#        and cancelled; profiles/staged/catalog intact (reset is
#        never completed; transition overlap is labelled, not faked)
#   C2 ordinary quit with 2 local profiles: confirmation names
#        them; Cancel leaves everything untouched; confirm closes
#        them gracefully, app exits, relaunch Running 0 + health
#        immediate, no install, staged/deferred intact
#   C2 quit with a refusing profile (suspended tree): abort toast
#        only after QUIT_WAIT, app + browser alive, launch refused
#        during the closure and allowed after the abort; resume,
#        quit again succeeds
#   C1 profile refusing to close (suspended tree): Restart now
#        aborts at QUIT_WAIT, no installer, no install_attempt,
#        staged preserved, browser NOT force-killed, card back to
#        ready/Restart now; resume, retry installs (next scenario)
#   C1 several profiles open + double Restart now clicks: single
#        install, profile processes gone gracefully before the
#        installer process appears (250 ms timeline), R2 running,
#        card Up to date, catalog staged state untouched
#
# The rig never force-kills a profile browser. Force-stop of the app
# itself happens only in labelled setup/failure cleanup after the
# failure is recorded. Secrets: settings.json api_secret is read only
# to mint a JWT in memory; never logged or copied to evidence.
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$SetupExe,
  [string]$EvidenceDir = (Join-Path $env:RUNNER_TEMP 'closure-evidence'),
  [string]$R1Version = '2.3.0',
  [string]$R2Version = '2.3.1'
)
$ErrorActionPreference = 'Stop'
$ev = $EvidenceDir
New-Item -ItemType Directory -Force $ev | Out-Null
$notes = Join-Path $ev 'notes.txt'
$script:scenarios = @()
$script:summary = [ordered]@{
  rig = 'stage6f-closure-concurrent'; r1 = $R1Version; r2 = $R2Version
  started_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  result = 'running'; error = $null; scenarios = @(); hashes = [ordered]@{}
  timeline_events = @(); labels = @(); defects = @()
}
function Note($msg) {
  $line = "[$(Get-Date -Format HH:mm:ss.fff)] $msg"
  Write-Host $line
  Add-Content $notes $line
}
function Label($msg) { Note "LABEL: $msg"; $script:summary.labels += $msg }
function Fail($msg) {
  Note "FAIL: $msg"
  Write-Host "::error::$msg"
  throw $msg
}
function Run-Scenario($name, $mechanism, $body) {
  $t0 = Get-Date
  Note "=== SCENARIO $name START ($mechanism) ==="
  try {
    & $body
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $script:scenarios += [ordered]@{ name = $name; mechanism = $mechanism; status = 'pass'; seconds = $secs }
    Note "=== SCENARIO $name PASS (${secs}s) ==="
  } catch {
    $secs = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    $script:scenarios += [ordered]@{ name = $name; mechanism = $mechanism; status = 'fail'; seconds = $secs; error = "$($_.Exception.Message)" }
    Note "=== SCENARIO $name FAIL (${secs}s): $($_.Exception.Message) ==="
    throw
  }
}

$exe = Join-Path $env:LOCALAPPDATA 'NEXORA Browser\nexora-browser.exe'
$appData = Join-Path $env:APPDATA 'nexora-browser'
$settingsPath = Join-Path $appData 'settings.json'
$profilesDir = Join-Path $appData 'profiles'
$stagingDir = Join-Path $appData 'update-staging'
$stateFile = Join-Path $stagingDir 'state.json'
$catalogDir = Join-Path $appData 'catalog-store'
$catalogPointer = Join-Path $catalogDir 'pointer.json'
$catalogStagedFile = Join-Path $catalogDir 'staged.json'
$CAT_BUNDLED = '2026.11.28.3'
$CAT_SEQ5 = '2026.12.05.1'
$CAT_SEQ6 = '2026.12.05.2'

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
  [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
  [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h);
  [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h);
}
'@
function Force-Stop-App($why) {
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue
  if ($p) { $p | Stop-Process -Force -ErrorAction SilentlyContinue; Note "app force-stopped ($why) [labelled cleanup only]" }
  Get-Process 'msedgewebview2' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep 2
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
  $h = Wait-Health 90
  if (-not $h) { Fail "${label}: health endpoint did not answer" }
  Note "${label}: health name=$($h.name) version=$($h.version)"
  if ($h.version -ne $expect) { Fail "${label}: health version $($h.version), expected $expect" }
  return $h
}

# ---------- UI Automation (6E rig pattern: enumeration only) ----------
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
function Find-ByNameLike($pattern) {
  $root = Get-Root
  $hits = @()
  if (-not $root) { return $hits }
  foreach ($el in (All-Elements $root)) {
    try { if ($el.Current.Name -and $el.Current.Name -match $pattern) { $hits += $el.Current.Name } } catch {}
  }
  return ,$hits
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
function Mouse-Click-At($x, $y) {
  [Win32]::SetCursorPos([int]$x, [int]$y) | Out-Null
  Start-Sleep -Milliseconds 200
  [Win32]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
  [Win32]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
}
function Get-ButtonElement($name) {
  $root = Get-Root
  if (-not $root) { return $null }
  foreach ($el in (All-Elements $root)) {
    try {
      if ($el.Current.Name -eq $name -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) { return $el }
    } catch {}
  }
  $els = Find-ByName $root $name
  if ($els.Count -gt 0) { return $els[0] }
  return $null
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
function Wait-TextLike($pattern, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $hits = Find-ByNameLike $pattern
    if ($hits.Count -gt 0) { return $hits[0] }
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
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $el = Get-ButtonElement $name
    if ($el -and (Invoke-Element $el)) { Note "clicked button: $name"; Start-Sleep 2; return $true }
    Start-Sleep 2
  }
  Dump-Tree "uia-missing-$($name -replace '[^A-Za-z0-9]','_').txt"
  Save-Shot "fail-missing-$($name -replace '[^A-Za-z0-9]','_').png"
  Fail "UI element not found: $name"
}
function Double-Click-Button($name, $timeoutSec) {
  # Two real mouse clicks 200 ms apart on the button's centre: the
  # genuine double-trigger a person produces. Returns the button's
  # enabled state observed between the clicks when readable.
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $el = Get-ButtonElement $name
    if ($el) {
      try {
        $r = $el.Current.BoundingRectangle
        if ($r.Width -gt 0 -and $r.Height -gt 0) {
          $cx = $r.X + $r.Width / 2; $cy = $r.Y + $r.Height / 2
          Mouse-Click-At $cx $cy
          Start-Sleep -Milliseconds 200
          $enabledBetween = $null
          try { $enabledBetween = $el.Current.IsEnabled } catch {}
          Mouse-Click-At $cx $cy
          Note "double-clicked button: $name (enabled between clicks: $enabledBetween)"
          Start-Sleep 2
          return $enabledBetween
        }
      } catch { Note "double-click $name retry: $($_.Exception.Message)" }
    }
    Start-Sleep 2
  }
  Dump-Tree "uia-missing-double-$($name -replace '[^A-Za-z0-9]','_').txt"
  Save-Shot "fail-missing-double-$($name -replace '[^A-Za-z0-9]','_').png"
  Fail "UI element not found for double-click: $name"
}
function Click-ButtonAfterText($text, $buttonName, $timeoutSec) {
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
function Double-Click-ButtonAfterText($text, $buttonName, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $seen = $false
      foreach ($el in (All-Elements $root)) {
        try {
          if ($el.Current.Name -eq $text) { $seen = $true; continue }
          if ($seen -and $el.Current.Name -eq $buttonName -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            $r = $el.Current.BoundingRectangle
            if ($r.Width -gt 0 -and $r.Height -gt 0) {
              $cx = $r.X + $r.Width / 2; $cy = $r.Y + $r.Height / 2
              Mouse-Click-At $cx $cy
              Start-Sleep -Milliseconds 200
              Mouse-Click-At $cx $cy
              Note "double-clicked modal button after '$text': $buttonName"
              return $true
            }
          }
        } catch {}
      }
    }
    Start-Sleep 2
  }
  Dump-Tree 'uia-modal-double-missing.txt'
  Save-Shot 'fail-modal-double.png'
  Fail "modal button not found for double-click: '$buttonName' after '$text'"
}

function Double-Invoke-Button($name, $timeoutSec) {
  # Two rapid UIA activations of the same button. A mouse double
  # click on Restart now opens the confirmation and its second
  # click lands on the modal backdrop, cancelling it (observed in
  # runs 50158989728/50161374964) - that tests backdrop dismissal,
  # not duplicate restart requests. Duplicate requests are two
  # activations of the action itself.
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $el = Get-ButtonElement $name
    if ($el) {
      $first = Invoke-Element $el
      Start-Sleep -Milliseconds 200
      $second = $false
      try { $second = Invoke-Element $el } catch { Note "second invoke $name threw: $($_.Exception.Message)" }
      Note "double-invoked button: $name (first=$first second=$second)"
      Start-Sleep 2
      return $true
    }
    Start-Sleep 2
  }
  Fail "UI element not found for double-invoke: $name"
}
function Double-Invoke-ButtonAfterText($text, $buttonName, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      $seen = $false
      foreach ($el in (All-Elements $root)) {
        try {
          if ($el.Current.Name -eq $text) { $seen = $true; continue }
          if ($seen -and $el.Current.Name -eq $buttonName -and $el.Current.ControlType -eq [System.Windows.Automation.ControlType]::Button) {
            $first = Invoke-Element $el
            Start-Sleep -Milliseconds 200
            $second = $false
            try { $second = Invoke-Element $el } catch { Note "second modal invoke threw: $($_.Exception.Message)" }
            Note "double-invoked modal button after '$text': $buttonName (first=$first second=$second)"
            return $true
          }
        } catch {}
      }
    }
    Start-Sleep 2
  }
  Fail "modal button not found for double-invoke: '$buttonName' after '$text'"
}
function Wait-Gate($budgetSeconds) {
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
function Dismiss-UpdatePromptLater($label) {
  $title = "NEXORA Browser $R2Version is available"
  if (Test-TextPresent $title) {
    Note "${label}: background update prompt is up - answering Later"
    Save-Shot "ui-prompt-$label.png"
    Click-ButtonAfterText $title 'Later' 60 | Out-Null
    Start-Sleep 3
    return $true
  }
  return $false
}
function Open-UpdatesCard($label) {
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window" }
  Dismiss-WhatsNew
  # The background update prompt can land mid-navigation and modal-
  # block the Settings list; answer Later and retry the navigation.
  for ($attempt = 1; $attempt -le 4; $attempt++) {
    Dismiss-UpdatePromptLater $label | Out-Null
    try {
      Click-Button 'Settings' 30 | Out-Null
      Dismiss-UpdatePromptLater $label | Out-Null
      Click-Button 'Updates' 30 | Out-Null
    } catch {
      Note "${label}: Updates navigation attempt $attempt blocked ($($_.Exception.Message)); dismissing any prompt and retrying"
      Dismiss-UpdatePromptLater $label | Out-Null
      continue
    }
    $el = Wait-Element 'Update status' 30
    if ($el) { Note "${label}: Settings -> Updates open (attempt $attempt)"; return }
    Dismiss-UpdatePromptLater $label | Out-Null
  }
  Dump-Tree "uia-updates-open-fail-$label.txt"; Save-Shot "fail-updates-open-$label.png"; Fail "${label}: Updates card did not open"
}
function Refresh-UpdatesCard {
  try {
    Click-Button 'About' 30 | Out-Null
    Click-Button 'Updates' 30 | Out-Null
    Wait-Element 'Update status' 30 | Out-Null
  } catch { Note "updates card refresh failed: $($_.Exception.Message)" }
}
function Quit-App-Normal($label) {
  # Genuine ordinary quit. If the app presents a quit confirmation
  # (open team/synced/protected sessions), accept it as a person
  # would and record that it appeared.
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $p) { Fail "${label}: no app window to quit" }
  $p.CloseMainWindow() | Out-Null
  $deadline = (Get-Date).AddSeconds(240)
  $confirmSeen = $false
  while ((Get-Date) -lt $deadline) {
    if (-not (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)) {
      Note "${label}: app exited on ordinary quit (quit confirmation presented: $confirmSeen)"
      Start-Sleep 2
      return $confirmSeen
    }
    if (-not $confirmSeen -and (Test-TextPresent 'Quit NEXORA Browser?')) {
      $confirmSeen = $true
      Note "${label}: quit confirmation presented - accepting it"
      Save-Shot "ui-quit-confirm-$label.png"
      $accepted = $false
      foreach ($btn in @('Close and quit', 'Save and quit')) {
        try { Click-ButtonAfterText 'Quit NEXORA Browser?' $btn 15 | Out-Null; $accepted = $true; Note "${label}: accepted quit via '$btn'"; break } catch {}
      }
      if (-not $accepted) { Note "quit confirm click failed: no Close and quit / Save and quit button found" }
    }
    Start-Sleep 2
  }
  Save-Shot "fail-quit-$label.png"
  Dump-Tree "uia-quit-fail-$label.txt"
  Fail "${label}: app did not exit within 240s of an ordinary quit"
}
function Relaunch-App($label, $expectVersion, $healthSeconds = 90) {
  Start-Process $exe
  $deadline = (Get-Date).AddSeconds($healthSeconds)
  $h = $null; $lastDiag = Get-Date
  while ((Get-Date) -lt $deadline) {
    $h = Get-Health
    if ($h) { break }
    if (((Get-Date) - $lastDiag).TotalSeconds -gt 30) {
      $lastDiag = Get-Date
      $appProcs = @(Get-Process 'nexora-browser' -ErrorAction SilentlyContinue).Count
      $conns = @(Get-NetTCPConnection -LocalPort 40325 -State Listen -ErrorAction SilentlyContinue)
      $owners = @($conns | ForEach-Object { $op = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue; "$($_.OwningProcess)/$(if ($op) { $op.ProcessName } else { '?' })" })
      $rawErr = ''
      try { Invoke-WebRequest 'http://127.0.0.1:40325/health' -TimeoutSec 3 | Out-Null } catch { $rawErr = $_.Exception.Message }
      Note "${label}: health not answering yet (app processes=$appProcs, port 40325 listeners=$($conns.Count) owners=[$($owners -join ',')], raw error: $rawErr)"
      Save-Shot "diag-health-$label.png"
    }
    Start-Sleep 2
  }
  if (-not $h) { Fail "${label}: health endpoint did not answer within ${healthSeconds}s" }
  Note "${label}: health name=$($h.name) version=$($h.version)"
  if ($h.version -ne $expectVersion) { Fail "${label}: health version $($h.version), expected $expectVersion" }
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window after relaunch" }
  if (-not (Wait-Gate 600)) { Save-Shot "fail-gate-$label.png"; Dump-Tree "uia-gate-fail-$label.txt"; Fail "${label}: main UI did not return after relaunch" }
  Dismiss-WhatsNew
  Note "${label}: relaunched, health $expectVersion, main UI present"
}


# ---------- C2 quit helpers ----------
function Start-Quit($label) {
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window to quit" }
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  if (-not $p) { Fail "${label}: no app window to quit" }
  $p.CloseMainWindow() | Out-Null
  Note "${label}: ordinary quit requested (window close)"
}
function Wait-QuitConfirm($label, $expectNames) {
  $t = Wait-TextLike 'Quit NEXORA Browser\?' 60
  if (-not $t) { Save-Shot "fail-quit-confirm-$label.png"; Dump-Tree "uia-quit-confirm-fail-$label.txt"; Fail "${label}: quit confirmation did not appear with local profiles running" }
  $names = Find-ByNameLike 'S6F Alpha|S6F Bravo|S6F Charlie|Will be closed|closes each one|closes it before'
  Note "${label}: quit confirmation mentions: [$($names -join ' | ')]"
  Save-Shot "ui-quit-confirm-$label.png"
  foreach ($name in $expectNames) {
    if (($names -join ' ') -notmatch [regex]::Escape($name)) { Fail "${label}: quit confirmation did not name running profile $name" }
  }
  return $names
}
function Invoke-ApiRaw($method, $path, $body, $timeoutSec = 60) {
  $headers = @{ Authorization = "Bearer $(Get-ApiToken)" }
  $params = @{ Method = $method; Uri = "http://127.0.0.1:40325$path"; Headers = $headers; TimeoutSec = $timeoutSec }
  if ($null -ne $body) { $params.Body = ($body | ConvertTo-Json -Depth 30); $params.ContentType = 'application/json' }
  try {
    $resp = Invoke-WebRequest @params -SkipHttpErrorCheck
    return [ordered]@{ status = [int]$resp.StatusCode; content = "$($resp.Content)" }
  } catch {
    return [ordered]@{ status = 0; content = "$($_.Exception.Message)" }
  }
}
function Wait-AppGone($label, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    if (-not (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)) { Note "${label}: app process exited"; Start-Sleep 2; return $true }
    Start-Sleep 2
  }
  return $false
}

# ---------- staging / catalog state (read-only; rig never writes) ----------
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
function Assert-AppStaged($label, $expectDeferred) {
  $s = Read-State
  if (-not $s -or -not $s.staged) { Fail "${label}: nothing staged in state.json" }
  if ($s.staged.version -ne $R2Version) { Fail "${label}: staged version $($s.staged.version), expected $R2Version" }
  $pkg = Join-Path $stagingDir $s.staged.file
  if (-not (Test-Path $pkg)) { Fail "${label}: staged package file missing: $pkg" }
  $item = Get-Item $pkg
  if ($item.Length -ne [int64]$s.staged.size) { Fail "${label}: staged size $($item.Length) != recorded $($s.staged.size)" }
  $sha = (Get-FileHash $pkg -Algorithm SHA256).Hash.ToLower()
  if ($sha -ne $s.staged.sha256) { Fail "${label}: staged sha256 mismatch" }
  if ($expectDeferred -and $s.deferred_version -ne $R2Version) { Fail "${label}: deferred_version is $($s.deferred_version), expected $R2Version" }
  Note "${label}: app staged $R2Version verified on disk ($($item.Length) B, sha256 $sha, deferred=$($s.deferred_version), install_attempt=$($null -ne $s.install_attempt))"
  return $s
}
function Get-CatalogSnapshot($label) {
  $snap = [ordered]@{ label = $label; pointer = $null; staged = $null; snapshots = @() }
  if (Test-Path $catalogPointer) {
    $p = Get-Content $catalogPointer -Raw | ConvertFrom-Json
    $snap.pointer = [ordered]@{ activeReleaseId = $p.activeReleaseId; releaseSequence = $p.releaseSequence; sha256 = (Get-FileHash $catalogPointer -Algorithm SHA256).Hash.ToLower() }
    Copy-Item $catalogPointer (Join-Path $ev "catalog-pointer-$label.json") -Force
  }
  if (Test-Path $catalogStagedFile) {
    $snap.staged = [ordered]@{ sha256 = (Get-FileHash $catalogStagedFile -Algorithm SHA256).Hash.ToLower(); raw = (Get-Content $catalogStagedFile -Raw) }
    Copy-Item $catalogStagedFile (Join-Path $ev "catalog-staged-$label.json") -Force
  }
  $snaps = Join-Path $catalogDir 'snapshots'
  if (Test-Path $snaps) { $snap.snapshots = @(Get-ChildItem $snaps -Directory | Select-Object -ExpandProperty Name | Sort-Object) }
  Note "${label}: catalog pointer=$(if ($snap.pointer) { "$($snap.pointer.activeReleaseId)/seq$($snap.pointer.releaseSequence)" } else { 'absent' }) stagedRecord=$(if ($snap.staged) { $snap.staged.sha256 } else { 'absent' }) snapshots=[$($snap.snapshots -join ',')]"
  return $snap
}
function Assert-CatalogStagedUi($label) {
  $t = Wait-TextLike "Update downloaded and verified: $([regex]::Escape($CAT_SEQ6))" 120
  if (-not $t) { Save-Shot "fail-catalog-staged-$label.png"; Dump-Tree "uia-catalog-staged-fail-$label.txt"; Fail "${label}: catalog card does not show seq6 staged" }
  Note "${label}: catalog card shows staged: $t"
}
function Assert-ActiveCatalogUi($expectId, $label) {
  $t = Wait-TextLike "^$([regex]::Escape($expectId))$" 90
  if (-not $t) { Save-Shot "fail-active-catalog-$label.png"; Dump-Tree "uia-active-catalog-fail-$label.txt"; Fail "${label}: active catalog $expectId not shown" }
  Note "${label}: active catalog shown: $expectId"
}

# ---------- local API ----------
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
function Invoke-Api($method, $path, $body, $timeoutSec = 60) {
  $headers = @{ Authorization = "Bearer $(Get-ApiToken)" }
  $params = @{ Method = $method; Uri = "http://127.0.0.1:40325$path"; Headers = $headers; TimeoutSec = $timeoutSec }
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
$script:profileIds = @{}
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
function Create-Profile($name) {
  $fp = (Invoke-Api 'GET' '/fingerprint/new' $null).fingerprint
  if (-not $fp) { Fail "GET /fingerprint/new returned no fingerprint for $name" }
  $resp = Invoke-Api 'POST' '/profiles' @{ name = $name; fingerprint = $fp }
  $id = $null
  if ($resp -and $resp.id) { $id = $resp.id }
  if (-not $id) {
    $list = Invoke-Api 'GET' '/profiles' $null
    $items = if ($list -is [array]) { $list } elseif ($list.profiles) { $list.profiles } else { @($list) }
    foreach ($it in $items) { if ($it.name -eq $name) { $id = $it.id } }
  }
  if (-not $id) {
    $f = Find-ProfileFile $name
    if ($f) { $id = [IO.Path]::GetFileNameWithoutExtension($f) }
  }
  if (-not $id) { Fail "could not resolve profile id for $name" }
  $script:profileIds[$name] = $id
  Note "profile created via API: $name (id $id)"
  return $id
}
function Get-RunningProfiles {
  $r = Invoke-Api 'GET' '/running' $null
  if ($null -eq $r) { return @() }
  if ($r -is [array]) { return @($r) }
  if ($r.PSObject.Properties['running']) { return @($r.running) }
  return @($r)
}
function Launch-Profile($name) {
  $id = $script:profileIds[$name]
  Note "launching profile browser via API: $name ($id)"
  $resp = Invoke-Api 'POST' "/profiles/$id/start" @{} 180
  Note "start response for ${name}: $($resp | ConvertTo-Json -Depth 4 -Compress)"
  $deadline = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $deadline) {
    foreach ($r in (Get-RunningProfiles)) {
      if ($r.profile_id -eq $id -or $r.id -eq $id) {
        $pid_ = $r.pid
        $proc = Get-Process -Id $pid_ -ErrorAction SilentlyContinue
        Note "profile running: $name pid=$pid_ process=$(if ($proc) { $proc.ProcessName } else { 'not found by pid' }) path=$(if ($proc) { try { $proc.Path } catch { '?' } })"
        if (-not $proc) { Fail "profile $name reports pid $pid_ but no such process" }
        return [ordered]@{ name = $name; id = $id; pid = [int]$pid_; process = $proc.ProcessName }
      }
    }
    Start-Sleep 2
  }
  Fail "profile $name did not appear in /running within 120s of start"
}
function Wait-ProfilesGone($launched, $timeoutSec, $label) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $alive = @($launched | Where-Object { Get-Process -Id $_.pid -ErrorAction SilentlyContinue })
    if ($alive.Count -eq 0) { Note "${label}: all profile browser processes gone"; return $true }
    Start-Sleep 2
  }
  $alive = @($launched | Where-Object { Get-Process -Id $_.pid -ErrorAction SilentlyContinue })
  Note "${label}: still alive after ${timeoutSec}s: $(($alive | ForEach-Object { "$($_.name)/pid$($_.pid)" }) -join ', ')"
  return $false
}
function Get-ProcessTreePids($rootPid) {
  $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Select-Object ProcessId, ParentProcessId, Name
  $tree = @([int]$rootPid)
  $frontier = @([int]$rootPid)
  while ($frontier.Count -gt 0) {
    $next = @()
    foreach ($p in $all) {
      if ($frontier -contains [int]$p.ParentProcessId -and $tree -notcontains [int]$p.ProcessId) {
        $tree += [int]$p.ProcessId; $next += [int]$p.ProcessId
      }
    }
    $frontier = $next
  }
  return $tree
}
function Suspend-Tree($pids, $label) {
  foreach ($pid_ in $pids) {
    $h = [Win32]::OpenProcess(0x0800, $false, [int]$pid_)
    if ($h -eq [IntPtr]::Zero) { Note "${label}: OpenProcess failed for pid $pid_ (already gone?)"; continue }
    $rc = [Win32]::NtSuspendProcess($h)
    [Win32]::CloseHandle($h) | Out-Null
    Note "${label}: NtSuspendProcess pid $pid_ rc=$rc"
  }
}
function Resume-Tree($pids, $label) {
  foreach ($pid_ in $pids) {
    if (-not (Get-Process -Id $pid_ -ErrorAction SilentlyContinue)) { continue }
    $h = [Win32]::OpenProcess(0x0800, $false, [int]$pid_)
    if ($h -eq [IntPtr]::Zero) { Note "${label}: OpenProcess failed for pid $pid_"; continue }
    $rc = [Win32]::NtResumeProcess($h)
    [Win32]::CloseHandle($h) | Out-Null
    Note "${label}: NtResumeProcess pid $pid_ rc=$rc"
  }
}

# ---------- firewall (offline; staging-rig pattern) ----------
$script:fwRules = @()
function Engage-Offline {
  $wvPaths = @()
  $wvRoot = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\EdgeWebView\Application'
  if (Test-Path $wvRoot) {
    $wvPaths = @(Get-ChildItem $wvRoot -Recurse -Filter 'msedgewebview2.exe' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
  }
  $targets = @($exe) + $wvPaths
  $i = 0
  foreach ($t in $targets) {
    $i++
    $rule = "S6F-CLOSURE-BLOCK-$i"
    netsh advfirewall firewall add rule name="$rule" dir=out action=block program="$t" enable=yes | Out-Null
    $script:fwRules += $rule
    Note "firewall outbound block: $rule -> $t"
  }
  (netsh advfirewall firewall show rule name="S6F-CLOSURE-BLOCK-1" verbose | Out-String) | Set-Content (Join-Path $ev 'firewall-rules.txt')
  Note 'OFFLINE ENGAGED: app + WebView2 outbound blocked (loopback API unaffected)'
}
function Disengage-Offline {
  foreach ($rule in $script:fwRules) {
    netsh advfirewall firewall delete rule name="$rule" | Out-Null
    Note "firewall rule removed: $rule"
  }
  $script:fwRules = @()
  Note 'OFFLINE DISENGAGED'
}

# ---------- timeline polling (closure ordering evidence) ----------
function Get-InstallerProcs {
  $hits = @()
  foreach ($p in (Get-Process -ErrorAction SilentlyContinue)) {
    try {
      $path = $p.Path
      if ($p.ProcessName -match 'setup' -or ($path -and $path -like '*update-staging*') -or ($path -and $path -like '*\Temp\*' -and $p.ProcessName -match 'NEXORA|Au_|Un_')) {
        $hits += [ordered]@{ pid = $p.Id; name = $p.ProcessName; path = $path }
      }
    } catch {}
  }
  return $hits
}
function New-Timeline($file) {
  return [ordered]@{ file = (Join-Path $ev $file); t0 = Get-Date; last = ''; events = @() }
}
function Timeline-Sample($tl, $launched, $extra) {
  $now = Get-Date
  $ms = [int](($now - $tl.t0).TotalMilliseconds)
  $alive = @()
  foreach ($l in $launched) {
    if (Get-Process -Id $l.pid -ErrorAction SilentlyContinue) { $alive += $l.name }
  }
  $installers = @(Get-InstallerProcs)
  $appCount = @(Get-Process 'nexora-browser' -ErrorAction SilentlyContinue).Count
  $fv = Get-ExeVersion
  $s = Read-State
  $attempt = if ($s -and $s.install_attempt) { "$($s.install_attempt.version)<-$($s.install_attempt.from_version)@$($s.install_attempt.initiated_at)" } else { '-' }
  $tuple = "profilesAlive=[$($alive -join ',')] installers=[$(( $installers | ForEach-Object { "$($_.name)/pid$($_.pid)" }) -join ',')] app=$appCount exeFile=$fv attempt=$attempt $extra"
  if ($tuple -ne $tl.last) {
    $line = "+${ms}ms [$($now.ToString('HH:mm:ss.fff'))] $tuple"
    Add-Content $tl.file $line
    Note "timeline: $line"
    $tl.events += [ordered]@{ ms = $ms; at = $now.ToString('HH:mm:ss.fff'); profilesAlive = $alive; installers = $installers; appCount = $appCount; exeFile = $fv; attempt = $attempt }
    $script:summary.timeline_events += $line
    $tl.last = $tuple
  }
  return [ordered]@{ ms = $ms; alive = $alive; installers = $installers; appCount = $appCount; exeFile = $fv; attempt = $attempt }
}

$script:profileNames = @('S6F Alpha', 'S6F Bravo', 'S6F Charlie')

try {
  Note "evidence dir: $ev"
  Note "setup exe: $SetupExe"
  if (-not (Test-Path $SetupExe)) { Fail "R1 setup exe not found: $SetupExe" }
  $setupItem = Get-Item $SetupExe
  $script:summary.hashes['r1_setup_sha256'] = (Get-FileHash $SetupExe -Algorithm SHA256).Hash.ToLower()
  Note "R1 setup: $($setupItem.Name) $($setupItem.Length) bytes sha256 $($script:summary.hashes['r1_setup_sha256'])"
  if (Test-Path $appData) { Note 'WARNING: app-data dir already exists on this runner; baseline may not be a clean install' }

  Run-Scenario 'setup-r1-profiles' 'silent NSIS install of rehearsal R1; first-run gate online; 3 profiles via local API' {
    $p = Start-Process $SetupExe -ArgumentList '/S' -Wait -PassThru
    Note "silent install exit code: $($p.ExitCode)"
    if ($p.ExitCode -ne 0) { Fail 'silent install of R1 failed' }
    Start-Sleep 3
    if (-not (Test-Path $exe)) { Fail "installed exe not found: $exe" }
    if ((Get-ExeVersion) -ne $R1Version) { Fail "installed FileVersion $(Get-ExeVersion), expected $R1Version" }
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
    Assert-HealthVersion $R1Version 'setup' | Out-Null
    if (-not (Activate-App)) { Fail 'could not activate the app window on first start' }
    if (-not (Wait-Gate 1500)) {
      Save-Shot 'fail-first-run-gate.png'; Dump-Tree 'uia-first-run-gate-fail.txt'
      Fail 'the main UI did not appear (first-run gate did not lift within 1500s)'
    }
    Save-Shot 'ui-01-main-r1.png'
    Dismiss-WhatsNew
    foreach ($name in $script:profileNames) { Create-Profile $name | Out-Null }
    $script:summary.hashes['profiles'] = @($script:profileNames | ForEach-Object {
      $f = Find-ProfileFile $_
      [ordered]@{ name = $_; id = $script:profileIds[$_]; file = [IO.Path]::GetFileName($f); sha256 = (Get-FileHash $f -Algorithm SHA256).Hash.ToLower() }
    })
    Get-CatalogSnapshot 'setup' | Out-Null
  }

  Run-Scenario '6f7-both-ready-concurrent-checks-independence' 'app background/manual check stages R2; catalog check stages seq6 from production pointer (read-only); double-click both Check buttons; Later/Discard/Activate act on one pipeline only' {
    Open-UpdatesCard 'both-ready'
    Save-Shot 'ui-02-updates-initial.png'
    # Drive both pipelines to ready through their own checks. The
    # app may already have staged in the background (prompt may be
    # up); the catalog stages on its check.
    $deadline = (Get-Date).AddSeconds(1200)
    $appReady = $false; $catReady = $false
    $lastAppCheck = (Get-Date).AddMinutes(-10); $lastCatCheck = (Get-Date).AddMinutes(-10)
    $downloadClicked = $false
    while ((Get-Date) -lt $deadline -and -not ($appReady -and $catReady)) {
      $s = Read-State
      if ($s -and $s.staged -and $s.staged.version -eq $R2Version) { $appReady = $true }
      if (Test-Path $catalogStagedFile) {
        $raw = Get-Content $catalogStagedFile -Raw
        if ($raw -match [regex]::Escape($CAT_SEQ6)) { $catReady = $true }
      }
      if ($appReady -and $catReady) { break }
      Dismiss-UpdatePromptLater 'both-ready' | Out-Null
      if (-not $appReady) {
        if (-not $downloadClicked -and (Test-TextPresent 'Download update')) {
          Note 'app offer present, not downloaded - clicking Download update (app card)'
          Click-Button 'Download update' 30 | Out-Null
          $downloadClicked = $true
        } elseif (((Get-Date) - $lastAppCheck).TotalSeconds -gt 90) {
          Note 'clicking app Check now'
          try { Click-Button 'Check for application updates' 20 | Out-Null } catch { Note "app check click: $($_.Exception.Message)" }
          $lastAppCheck = Get-Date
        }
      }
      if (-not $catReady -and ((Get-Date) - $lastCatCheck).TotalSeconds -gt 90) {
        Note 'clicking catalog Check now'
        try { Click-Button 'Check for catalog updates' 20 | Out-Null } catch { Note "catalog check click: $($_.Exception.Message)" }
        $lastCatCheck = Get-Date
      }
      Start-Sleep 5
    }
    if (-not $appReady) { Save-Shot 'fail-app-not-staged.png'; Save-StateCopy 'state-app-not-staged.json'; Fail 'app update was not staged within 1200s' }
    if (-not $catReady) { Save-Shot 'fail-catalog-not-staged.png'; Get-CatalogSnapshot 'fail-not-staged' | Out-Null; Fail 'catalog seq6 was not staged within 1200s' }
    Refresh-UpdatesCard
    Assert-AppStaged 'both-ready' $false | Out-Null
    Assert-CatalogStagedUi 'both-ready'
    Assert-ActiveCatalogUi $CAT_BUNDLED 'both-ready-bundled-active'
    $catBefore = Get-CatalogSnapshot 'both-ready'
    if ($catBefore.pointer) { Fail 'catalog pointer exists before any activation (expected absent on fresh install)' }
    Save-Shot 'ui-03-both-ready.png'
    Save-StateCopy 'state-both-ready.json'
    Label 'both pipelines ready simultaneously: app staged 2.3.1 (not installed), catalog seq6 staged (bundled seq3 still active, pointer absent)'

    # Independence 1: Later on the app leaves the catalog untouched.
    $catHashBeforeLater = (Get-CatalogSnapshot 'before-later').staged.sha256
    $s = Read-State
    if ($s.deferred_version -eq $R2Version) {
      Note 'deferral already recorded (background prompt answered Later while staging)'
    } else {
      Click-Button 'Later' 60 | Out-Null
      $dl = (Get-Date).AddSeconds(60)
      while ((Get-Date) -lt $dl -and (Read-State).deferred_version -ne $R2Version) { Start-Sleep 2 }
      if ((Read-State).deferred_version -ne $R2Version) { Fail 'Later did not persist deferred_version' }
      Note 'Later persisted deferred_version'
    }
    $catAfterLater = Get-CatalogSnapshot 'after-later'
    if ($catAfterLater.staged.sha256 -ne $catHashBeforeLater) { Fail 'catalog staged record changed when the app was deferred' }
    if ($catAfterLater.pointer) { Fail 'catalog pointer appeared when the app was deferred' }
    Assert-CatalogStagedUi 'after-later'
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'exe version changed after Later (something installed)' }
    Save-Shot 'ui-05-after-later-catalog-staged.png'
    Label 'independence: Later (app) left catalog staged record byte-identical, pointer absent, nothing installed'

    # Concurrent checks: double-trigger each pipeline's check while
    # both are ready. No duplicate staging, no corruption, no
    # cross-effect; the button disables while its check runs.
    $appShaBefore = (Read-State).staged.sha256
    Double-Click-Button 'Check for application updates' 60 | Out-Null
    $t = Wait-TextLike "Update $R2Version is ready" 300
    if (-not $t) { Refresh-UpdatesCard; $t = Wait-TextLike "Update $R2Version is ready" 120 }
    if (-not $t) { Save-Shot 'fail-concurrent-app-check.png'; Dump-Tree 'uia-concurrent-app-fail.txt'; Fail 'app card did not return to ready/deferred after double check trigger' }
    Note "concurrent app checks: card back to '$t'"
    Assert-AppStaged 'after-concurrent-app-checks' $false | Out-Null
    if ((Read-State).staged.sha256 -ne $appShaBefore) { Fail 'staged package changed after concurrent app checks' }
    $pkgs = @(Get-ChildItem $stagingDir -Filter 'package*.bin')
    Note "staged package files on disk: $($pkgs.Count) [$($pkgs.Name -join ', ')]"
    if ($pkgs.Count -ne 1) { Fail "expected exactly one staged package file, found $($pkgs.Count)" }

    Double-Click-Button 'Check for catalog updates' 60 | Out-Null
    Assert-CatalogStagedUi 'after-concurrent-catalog-checks'
    $catAfterChecks = Get-CatalogSnapshot 'after-concurrent-checks'
    if ($catAfterChecks.pointer) { Fail 'catalog pointer appeared after concurrent catalog checks (activation without approval)' }
    if (-not $catAfterChecks.staged) { Fail 'catalog staged record lost after concurrent catalog checks' }
    Assert-AppStaged 'catalog-checks-did-not-touch-app' $false | Out-Null
    Save-Shot 'ui-04-after-concurrent-checks.png'
    Label 'concurrent double-trigger checks on both pipelines: single staged package, catalog staged record intact, no pointer, no cross-effect (duplicate network requests not directly counted - no proxy in rig)'

    # Independence 2: Discard catalog leaves the app untouched.
    Click-Button 'Discard downloaded update' 60 | Out-Null
    $dl = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $dl -and (Test-Path $catalogStagedFile)) { Start-Sleep 2 }
    if (Test-Path $catalogStagedFile) { Fail 'catalog staged record remained after Discard' }
    $catDiscarded = Get-CatalogSnapshot 'after-discard'
    if ($catDiscarded.pointer) { Fail 'catalog pointer appeared after Discard' }
    Assert-ActiveCatalogUi $CAT_BUNDLED 'after-discard-bundled'
    Assert-AppStaged 'after-catalog-discard' $true | Out-Null
    Save-Shot 'ui-06-after-catalog-discard.png'
    Label 'independence: Discard (catalog) left app staged+deferred intact, bundled catalog still active'

    # Re-stage catalog, then Activate: app untouched; ordinary
    # restart applies seq6 and installs nothing.
    Click-Button 'Check for catalog updates' 60 | Out-Null
    Assert-CatalogStagedUi 'restaged'
    Assert-AppStaged 'catalog-restaged' $true | Out-Null
    Click-Button 'Activate update' 60 | Out-Null
    $t = Wait-TextLike "Catalog $([regex]::Escape($CAT_SEQ6)) is activated\." 300
    if (-not $t) { Save-Shot 'fail-catalog-activate.png'; Dump-Tree 'uia-catalog-activate-fail.txt'; Fail 'catalog activation pending text did not appear' }
    Note "catalog activated (pending next launch): $t"
    $catActivated = Get-CatalogSnapshot 'activated'
    if (-not $catActivated.pointer -or $catActivated.pointer.activeReleaseId -ne $CAT_SEQ6 -or $catActivated.pointer.releaseSequence -ne 6) {
      Fail "catalog pointer after activation is not seq6: $($catActivated.pointer | ConvertTo-Json -Compress)"
    }
    Assert-AppStaged 'after-catalog-activate' $true | Out-Null
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'exe version changed after catalog activation' }
    Save-Shot 'ui-07-catalog-activated-app-deferred.png'
    Label 'independence: Activate (catalog) committed pointer seq6 pending restart; app staged+deferred untouched, nothing installed'

    Quit-App-Normal 'catalog-activate-restart' | Out-Null
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'ordinary restart after catalog activation installed the app update' }
    Relaunch-App 'catalog-seq6-active' $R1Version
    Open-UpdatesCard 'catalog-seq6-active'
    Assert-ActiveCatalogUi $CAT_SEQ6 'seq6-active-after-restart'
    Assert-AppStaged 'seq6-active' $true | Out-Null
    $t = Wait-TextLike "Update $R2Version is ready\. You chose to install it later\." 180
    if (-not $t) { Refresh-UpdatesCard; $t = Wait-TextLike "Update $R2Version is ready\. You chose to install it later\." 120 }
    if (-not $t) { Save-Shot 'fail-deferred-after-catalog-restart.png'; Fail 'app card did not show deferred wording after catalog restart' }
    Save-Shot 'ui-08-seq6-active-app-deferred.png'
    Label 'ordinary restart applied catalog seq6; app deferral+staged intact, no install, no re-ask prompt'

    # Roll back to seq5 and re-stage seq6 so the offline scenario
    # has a genuinely staged catalog again.
    Click-Button 'Roll back to previous catalog' 60 | Out-Null
    $t = Wait-TextLike "Rolled back to catalog $([regex]::Escape($CAT_SEQ5))\." 300
    if (-not $t) { Save-Shot 'fail-catalog-rollback.png'; Dump-Tree 'uia-catalog-rollback-fail.txt'; Fail 'catalog rollback pending text did not appear' }
    Note "catalog rollback pending: $t"
    Quit-App-Normal 'catalog-rollback-restart' | Out-Null
    Relaunch-App 'catalog-seq5-active' $R1Version
    Open-UpdatesCard 'catalog-seq5-active'
    Assert-ActiveCatalogUi $CAT_SEQ5 'seq5-active-after-rollback'
    Assert-AppStaged 'seq5-active' $true | Out-Null
    Click-Button 'Check for catalog updates' 60 | Out-Null
    Assert-CatalogStagedUi 'seq6-restaged-for-offline'
    $catOfflineReady = Get-CatalogSnapshot 'seq6-staged-active5'
    if ($catOfflineReady.pointer.activeReleaseId -ne $CAT_SEQ5) { Fail 'pointer moved while staging seq6 over active seq5' }
    Assert-AppStaged 'offline-scenario-ready' $true | Out-Null
    Save-Shot 'ui-09-seq6-staged-active5-app-deferred.png'
    Label 'catalog seq6 staged over active seq5 (pointer still seq5); app deferred+staged - ready for offline scenario'
  }

  Run-Scenario '6f7-offline-deferred-and-staged-catalog' 'program-scoped firewall block on app+WebView2; quit; relaunch offline; offline checks; unblock' {
    Engage-Offline
    try {
      Quit-App-Normal 'offline-quit' | Out-Null
      if ((Get-ExeVersion) -ne $R1Version) { Fail 'quit under firewall installed something' }
      Assert-AppStaged 'offline-after-quit' $true | Out-Null
      Relaunch-App 'offline-relaunch' $R1Version
      if (Dismiss-UpdatePromptLater 'offline-relaunch') {
        Fail 'update prompt re-asked offline after Later (deferral not honoured)'
      }
      Assert-AppStaged 'offline-relaunched' $true | Out-Null
      Open-UpdatesCard 'offline'
      $t = Wait-TextLike "Update $R2Version is ready\. You chose to install it later\." 180
      if (-not $t) { Refresh-UpdatesCard; $t = Wait-TextLike "Update $R2Version is ready\. You chose to install it later\." 120 }
      if (-not $t) { Save-Shot 'fail-offline-deferred-ui.png'; Dump-Tree 'uia-offline-fail.txt'; Fail 'offline: app card did not show deferred wording after relaunch' }
      Note "offline: app card shows '$t'"
      Assert-CatalogStagedUi 'offline-staged-restored'
      Assert-ActiveCatalogUi $CAT_SEQ5 'offline-active5'
      $catOff = Get-CatalogSnapshot 'offline'
      if ($catOff.pointer.activeReleaseId -ne $CAT_SEQ5 -or -not $catOff.staged) { Fail 'offline: catalog pointer/staged record not intact' }
      Save-Shot 'ui-10-offline-deferred-staged-catalog.png'
      Label 'offline relaunch: deferral+staged app update intact, catalog seq6 staged restored over active seq5, nothing installed, no re-ask'

      # Offline checks must be honest and destroy nothing. With a
      # staged package the native offer path legitimately answers
      # from the revalidated staged metadata after the check
      # timeout (C2 offline fallback): the card returns to the
      # deferred wording, never 'Up to date'. A failure wording is
      # equally honest. Either is accepted and recorded; claiming
      # up-to-date or losing the staged state is the failure.
      Click-Button 'Check for application updates' 60 | Out-Null
      $checkingSeen = Wait-TextLike 'Checking for updates' 60
      Note "offline app check: checking state observed: $checkingSeen"
      $t = Wait-TextLike "Could not check for updates|Update $R2Version is ready\. You chose to install it later\." 300
      if (-not $t) { Save-Shot 'fail-offline-app-check.png'; Dump-Tree 'uia-offline-app-check-fail.txt'; Fail 'offline app check neither failed honestly nor returned the deferred staged state' }
      if (Test-TextPresent 'Up to date') { Fail 'offline app check claimed Up to date' }
      Note "offline app check reported: $t"
      Assert-AppStaged 'offline-after-failed-app-check' $true | Out-Null
      Save-Shot 'ui-11-offline-app-check-failed.png'
      Refresh-UpdatesCard
      $t = Wait-TextLike "Update $R2Version is ready\. You chose to install it later\." 180
      if (-not $t) { Save-Shot 'fail-offline-deferred-after-check.png'; Fail 'deferred wording did not return after offline check failure + refresh' }
      Note 'offline: deferred state restored on card refresh after failed check'

      Click-Button 'Check for catalog updates' 60 | Out-Null
      Start-Sleep 10
      $hits = Find-ByNameLike 'Network unavailable|Update downloaded and verified|Check failed'
      Note "offline catalog check status candidates: [$($hits -join ' | ')]"
      $dl = (Get-Date).AddSeconds(240)
      $catOk = $false
      while ((Get-Date) -lt $dl) {
        $hits = Find-ByNameLike "Update downloaded and verified: $([regex]::Escape($CAT_SEQ6))"
        if ($hits.Count -gt 0) { $catOk = $true; break }
        Start-Sleep 3
      }
      if (-not $catOk) { Save-Shot 'fail-offline-catalog-check.png'; Dump-Tree 'uia-offline-catalog-check-fail.txt'; Fail 'offline catalog check lost the staged seq6 state' }
      $catOff2 = Get-CatalogSnapshot 'offline-after-checks'
      if ($catOff2.pointer.activeReleaseId -ne $CAT_SEQ5 -or -not $catOff2.staged) { Fail 'offline catalog check corrupted pointer/staged record' }
      Assert-AppStaged 'offline-final' $true | Out-Null
      if ((Get-ExeVersion) -ne $R1Version) { Fail 'exe version changed while offline' }
      Save-Shot 'ui-12-offline-after-checks.png'
      Label 'offline checks: app check honest (deferred staged state via C2 offline fallback or failure wording, never up-to-date), catalog staged state preserved, deferral intact, no install'
    } finally {
      Disengage-Offline
    }
  }

  Run-Scenario '6f7-reset-attempt-while-staged' 'Settings > Storage > Delete all data dialog opened while app+catalog staged, then cancelled; reset never completed' {
    Open-UpdatesCard 'reset-attempt-pre'
    Assert-AppStaged 'reset-attempt-pre' $true | Out-Null
    Click-Button 'Storage' 60 | Out-Null
    $el = Wait-Element 'Delete all data' 90
    if (-not $el) { Save-Shot 'fail-reset-ui.png'; Dump-Tree 'uia-reset-ui-fail.txt'; Fail 'Delete all data button not found in Settings > Storage' }
    Click-Button 'Delete all data' 60 | Out-Null
    $t = Wait-TextLike 'Delete all data\?' 120
    if (-not $t) {
      $hits = Find-ByNameLike 'Nothing was moved|Couldn|Wait for'
      Save-Shot 'fail-reset-dialog.png'; Dump-Tree 'uia-reset-dialog-fail.txt'
      Fail "reset warning dialog did not appear (other text: [$($hits -join ' | ')])"
    }
    Note "reset warning dialog presented while staged: $t"
    Save-Shot 'ui-13-reset-dialog-while-staged.png'
    Dump-Tree 'uia-reset-dialog.txt'
    Click-ButtonAfterText 'Delete all data?' 'Cancel' 60 | Out-Null
    Start-Sleep 3
    if (Test-TextPresent 'Delete all data?') { Fail 'reset dialog did not close on Cancel' }
    foreach ($name in $script:profileNames) {
      if (-not (Find-ProfileFile $name)) { Fail "profile $name missing after cancelled reset attempt" }
    }
    Assert-AppStaged 'after-reset-cancel' $true | Out-Null
    $cat = Get-CatalogSnapshot 'after-reset-cancel'
    if ($cat.pointer.activeReleaseId -ne $CAT_SEQ5 -or -not $cat.staged) { Fail 'catalog state changed after cancelled reset attempt' }
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'exe version changed after reset attempt' }
    Open-UpdatesCard 'after-reset-cancel'
    Assert-CatalogStagedUi 'after-reset-cancel'
    Save-Shot 'ui-14-after-reset-cancel.png'
    Label 'reset attempt while staged: dialog presented, cancelled, profiles/app-staged/catalog-staged all intact; reset-vs-install-transition overlap NOT directly exercised (transition is brief and modal UI blocks navigation; mutual exclusion rests on the shared migrate lock proven in 6B.1) - labelled NOT VERIFIED for the overlap itself'
  }

  Run-Scenario 'c2-quit-confirm-cancel-confirm-relaunch' 'C2: 2 local profiles running; ordinary quit confirmation names them; Cancel leaves app+browsers untouched; confirm closes gracefully, app exits, relaunch Running 0 + health immediate, no install' {
    $launched = @()
    foreach ($name in @('S6F Alpha', 'S6F Bravo')) { $launched += Launch-Profile $name }
    $running = Get-RunningProfiles
    Note "running profiles before ordinary quit: $($running.Count)"
    if ($running.Count -lt 2) { Fail 'fewer than 2 profiles running before C2 quit' }
    Save-Shot 'ui-15-profiles-running.png'
    # Cancel path: confirmation names both, Cancel = untouched.
    Start-Quit 'c2-quit-cancel'
    Wait-QuitConfirm 'c2-quit-cancel' @('S6F Alpha', 'S6F Bravo') | Out-Null
    Click-ButtonAfterText 'Quit NEXORA Browser?' 'Cancel' 60 | Out-Null
    Start-Sleep 3
    if (Test-TextPresent 'Quit NEXORA Browser?') { Fail 'quit confirmation did not close on Cancel' }
    if (-not (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)) { Fail 'app exited although quit was cancelled' }
    foreach ($l in $launched) {
      if (-not (Get-Process -Id $l.pid -ErrorAction SilentlyContinue)) { Fail "profile $($l.name) was closed although quit was cancelled" }
    }
    $h = Get-Health
    if (-not $h -or $h.version -ne $R1Version) { Fail 'health not answering R1 after cancelled quit' }
    if ((Get-RunningProfiles).Count -lt 2) { Fail 'running profiles dropped after cancelled quit' }
    Assert-AppStaged 'c2-after-cancel' $true | Out-Null
    Save-Shot 'ui-15b-quit-cancelled-untouched.png'
    Label 'C2 cancel: quit confirmation named both local profiles; Cancel left app, both browsers, health and staged/deferred untouched'
    # Confirm path: graceful close, app exits, nothing installs.
    Start-Quit 'c2-quit-confirm'
    Wait-QuitConfirm 'c2-quit-confirm' @('S6F Alpha', 'S6F Bravo') | Out-Null
    $tConfirm = Get-Date
    Click-ButtonAfterText 'Quit NEXORA Browser?' 'Close and quit' 60 | Out-Null
    if (-not (Wait-AppGone 'c2-quit-confirm' 180)) { Save-Shot 'fail-c2-quit-confirm.png'; Fail 'app did not exit after confirmed quit with local profiles' }
    $quitSecs = [math]::Round(((Get-Date) - $tConfirm).TotalSeconds, 1)
    $gone = Wait-ProfilesGone $launched 30 'c2-after-confirmed-quit'
    if (-not $gone) { Fail 'profile browsers survived the confirmed quit (orphaned)' }
    Note "C2 confirm: app exited ${quitSecs}s after confirmation; both profile browsers gone gracefully (no rig kill)"
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'confirmed quit installed the staged update' }
    Assert-AppStaged 'c2-after-quit' $true | Out-Null
    # Relaunch: health immediate, Running 0, no re-ask.
    $tLaunch = Get-Date
    Start-Process $exe
    $h = Wait-Health 60
    $healthSecs = [math]::Round(((Get-Date) - $tLaunch).TotalSeconds, 1)
    if (-not $h) { Fail 'health did not answer within 60s of relaunch after C2 quit' }
    Note "C2 relaunch: /health answered in ${healthSecs}s (version $($h.version))"
    if ($healthSecs -gt 45) { Fail "health took ${healthSecs}s after relaunch - not immediate" }
    if ($h.version -ne $R1Version) { Fail "health version $($h.version) after relaunch, expected $R1Version" }
    if (-not (Activate-App)) { Fail 'could not activate app window after C2 relaunch' }
    if (-not (Wait-Gate 600)) { Save-Shot 'fail-c2-relaunch-gate.png'; Fail 'main UI did not return after C2 relaunch' }
    Dismiss-WhatsNew
    if (Dismiss-UpdatePromptLater 'c2-relaunch') { Fail 'update prompt re-asked after C2 quit/relaunch (deferral lost)' }
    $runningAfter = Get-RunningProfiles
    Note "running profiles after C2 relaunch: $($runningAfter.Count)"
    if ($runningAfter.Count -ne 0) { Fail "Running is $($runningAfter.Count) after relaunch, expected 0" }
    foreach ($name in $script:profileNames) {
      if (-not (Find-ProfileFile $name)) { Fail "profile $name missing after C2 quit/relaunch" }
    }
    Assert-AppStaged 'c2-final' $true | Out-Null
    Open-UpdatesCard 'c2-final'
    Assert-CatalogStagedUi 'c2-final'
    Save-Shot 'ui-16-after-c2-quit-relaunch.png'
    Label "C2 confirm: graceful exit in ${quitSecs}s, relaunch health in ${healthSecs}s, Running 0, staged/deferred/catalog intact, no install, no re-ask"
  }

  Run-Scenario 'c2-quit-refusing-abort-retry' 'C2: suspended profile tree; quit confirmation names profiles; abort toast only after QUIT_WAIT with app+browser alive; launch refused during closure, allowed after abort; resume then quit succeeds' {
    $alpha = Launch-Profile 'S6F Alpha'
    $bravo = Launch-Profile 'S6F Bravo'
    $launched = @($alpha, $bravo)
    $tree = Get-ProcessTreePids $alpha.pid
    Note "suspending S6F Alpha process tree pids: [$($tree -join ', ')] (main pid $($alpha.pid))"
    Suspend-Tree $tree 'c2-refuse-induce'
    Start-Sleep 2
    if (-not (Get-Process -Id $alpha.pid -ErrorAction SilentlyContinue)) { Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'suspended profile vanished before quit (induction failed)' }
    Label 'C2 refusal induced genuinely: profile browser tree suspended at OS level; it cannot answer any close route. Rig does not kill it.'
    Save-Shot 'ui-16b-c2-refuse-profiles-running.png'
    Start-Quit 'c2-refuse-quit'
    Wait-QuitConfirm 'c2-refuse-quit' @('S6F Alpha', 'S6F Bravo') | Out-Null
    $tConfirm = Get-Date
    Click-ButtonAfterText 'Quit NEXORA Browser?' 'Close and quit' 60 | Out-Null
    Note 'C2 refuse: quit confirmed; closure under way (QUIT_WAIT=120s native bound)'
    # Launch must be refused while the closure is under way.
    Start-Sleep 8
    $charlieId = $script:profileIds['S6F Charlie']
    $raw = Invoke-ApiRaw 'POST' "/profiles/$charlieId/start" @{} 60
    Note "C2 refuse: launch attempt during quit closure -> HTTP $($raw.status): $($raw.content)"
    if ($raw.status -ge 200 -and $raw.status -lt 300) {
      Resume-Tree $tree 'c2-refuse-cleanup'
      Fail 'profile launch was allowed during the quit closure'
    }
    if ($raw.content -notmatch 'quitting') { Note 'launch refusal did not carry the quitting reason verbatim (recorded above)' }
    $runningDuring = Get-RunningProfiles
    if (@($runningDuring | Where-Object { $_.profile_id -eq $charlieId -or $_.id -eq $charlieId }).Count -gt 0) {
      Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'Charlie is running although its launch was refused during quit closure'
    }
    Label 'C2: profile launch refused during the quit closure, Charlie not running'
    # Abort toast only after QUIT_WAIT; app + suspended browser alive.
    $abortToast = $null
    $deadline = (Get-Date).AddSeconds(300)
    while ((Get-Date) -lt $deadline) {
      if (-not (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue)) {
        Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'app exited although a profile refused to close on quit'
      }
      if (-not (Get-Process -Id $alpha.pid -ErrorAction SilentlyContinue)) {
        Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'suspended profile was force-terminated during quit closure'
      }
      $hits = Find-ByNameLike 'did not quit|did not close'
      if ($hits.Count -gt 0) { $abortToast = ($hits -join ' | '); break }
      Start-Sleep 2
    }
    $elapsed = [math]::Round(((Get-Date) - $tConfirm).TotalSeconds, 1)
    if (-not $abortToast) {
      Save-Shot 'fail-c2-refuse-no-abort.png'; Dump-Tree 'uia-c2-refuse-no-abort.txt'
      Resume-Tree $tree 'c2-refuse-cleanup'
      Fail "no quit-abort toast within 300s (elapsed ${elapsed}s)"
    }
    Note "C2 refuse: abort toast after ${elapsed}s: $abortToast"
    if ($elapsed -lt 90) { Resume-Tree $tree 'c2-refuse-cleanup'; Fail "quit aborted after only ${elapsed}s - it did not wait QUIT_WAIT for the refusing profile" }
    Save-Shot 'ui-16c-c2-quit-abort-toast.png'
    if (-not (Get-Health)) { Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'health dead after quit abort' }
    Assert-AppStaged 'c2-refuse-after-abort' $true | Out-Null
    if ((Get-ExeVersion) -ne $R1Version) { Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'exe version changed during refused quit' }
    Label "C2 refuse: quit aborted after QUIT_WAIT (${elapsed}s), honest toast, app + suspended browser alive, nothing forced, staged intact"
    # Launch allowed again after the abort.
    $charlie = Launch-Profile 'S6F Charlie'
    Note "C2 refuse: launch allowed after abort (Charlie pid $($charlie.pid)); stopping it via API (person stop)"
    Invoke-Api 'POST' "/profiles/$($charlie.id)/stop" @{} 60 | Out-Null
    if (-not (Wait-ProfilesGone @($charlie) 60 'c2-charlie-stopped')) { Resume-Tree $tree 'c2-refuse-cleanup'; Fail 'Charlie did not stop after post-abort launch' }
    Label 'C2: launch refusal released after the quit abort'
    # Resume: the queued graceful close lands, or quit again succeeds.
    Resume-Tree $tree 'c2-refuse-unblock'
    $gone = Wait-ProfilesGone $launched 60 'c2-refuse-after-resume'
    if (-not $gone) {
      Note 'profiles still running after resume; quitting again (confirmation names whoever is still open)'
      $still = @($launched | Where-Object { Get-Process -Id $_.pid -ErrorAction SilentlyContinue } | ForEach-Object { $_.name })
      Start-Quit 'c2-refuse-retry-quit'
      Wait-QuitConfirm 'c2-refuse-retry-quit' $still | Out-Null
      Click-ButtonAfterText 'Quit NEXORA Browser?' 'Close and quit' 60 | Out-Null
      if (-not (Wait-AppGone 'c2-refuse-retry-quit' 180)) { Fail 'app did not exit on quit retry after resume' }
      if (-not (Wait-ProfilesGone $launched 30 'c2-refuse-retry-gone')) { Fail 'profile browsers survived quit retry after resume' }
    } else {
      Note 'unblocked profiles closed gracefully after resume; quitting the app normally'
      Quit-App-Normal 'c2-refuse-final-quit' | Out-Null
    }
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'exe version changed across refused-quit retry' }
    Assert-AppStaged 'c2-refuse-final' $true | Out-Null
    Relaunch-App 'c2-refuse-relaunch' $R1Version 120
    if (Dismiss-UpdatePromptLater 'c2-refuse-relaunch') { Fail 'update prompt re-asked after refused-quit relaunch' }
    if ((Get-RunningProfiles).Count -ne 0) { Fail 'Running not 0 after refused-quit relaunch' }
    Open-UpdatesCard 'c2-refuse-final'
    Save-Shot 'ui-16d-c2-refuse-recovered.png'
    Label 'C2 refuse recovery: resume -> quit succeeds, relaunch Running 0, staged/deferred intact'
  }

  Run-Scenario '6f6-profile-refusing-to-close' 'suspend whole process tree of one running profile (NtSuspendProcess, OS-level hang); Restart now must abort honestly with no installer and no forced termination; resume unblocks' {
    Open-UpdatesCard 'refuse-pre'
    Assert-AppStaged 'refuse-pre' $true | Out-Null
    $alpha = Launch-Profile 'S6F Alpha'
    $bravo = Launch-Profile 'S6F Bravo'
    $launched = @($alpha, $bravo)
    $tree = Get-ProcessTreePids $alpha.pid
    Note "suspending S6F Alpha process tree pids: [$($tree -join ', ')] (main pid $($alpha.pid))"
    Suspend-Tree $tree 'refuse-induce'
    Start-Sleep 2
    if (-not (Get-Process -Id $alpha.pid -ErrorAction SilentlyContinue)) { Fail 'suspended profile process vanished before Restart now (induction failed)' }
    Label 'refusal induced genuinely: profile browser tree suspended at OS level; it cannot answer bus/CDP/WM_CLOSE close routes. Rig does not kill it.'
    Save-Shot 'ui-17-refuse-profiles-running.png'

    Click-Button 'Restart now' 60 | Out-Null
    $title = "NEXORA Browser $R2Version is available"
    if (-not (Wait-Element $title 60)) { Save-Shot 'fail-refuse-no-modal.png'; Dump-Tree 'uia-refuse-no-modal.txt'; Resume-Tree $tree 'refuse-cleanup'; Fail 'Restart now confirmation modal did not appear (refuse scenario)' }
    $modalNames = Find-ByNameLike 'S6F Alpha|S6F Bravo|profiles close first'
    Note "restart confirmation modal mentions: [$($modalNames -join ' | ')]"
    Save-Shot 'ui-18-refuse-restart-confirm.png'
    if (($modalNames -join ' ') -notmatch 'S6F Alpha' -or ($modalNames -join ' ') -notmatch 'S6F Bravo') {
      Resume-Tree $tree 'refuse-cleanup'
      Fail 'restart confirmation did not name both running profiles'
    }
    $tl = New-Timeline 'timeline-refuse.txt'
    $tConfirm = Get-Date
    Click-ButtonAfterText $title 'Restart now' 60 | Out-Null
    Note "refuse: confirmation accepted at $($tConfirm.ToString('HH:mm:ss.fff')); polling for honest abort (toast) vs installer"
    $abortToast = $null; $installerSeen = $false; $alphaKilled = $false
    $deadline = (Get-Date).AddSeconds(300)
    $lastToastPoll = Get-Date
    while ((Get-Date) -lt $deadline) {
      $sample = Timeline-Sample $tl $launched ''
      if ($sample.installers.Count -gt 0) { $installerSeen = $true; break }
      if ($sample.alive -notcontains 'S6F Alpha') { $alphaKilled = $true; break }
      if ($sample.exeFile -eq $R2Version) { break }
      if (((Get-Date) - $lastToastPoll).TotalMilliseconds -gt 700) {
        $lastToastPoll = Get-Date
        $hits = Find-ByNameLike "Couldn.t update the launcher|Some profiles didn.t stop|still running|still open|has not finished closing|did not close"
        if ($hits.Count -gt 0) { $abortToast = ($hits -join ' | '); break }
      }
      Start-Sleep -Milliseconds 250
    }
    $elapsed = [math]::Round(((Get-Date) - $tConfirm).TotalSeconds, 1)
    if ($installerSeen -or (Get-ExeVersion) -eq $R2Version) {
      Save-Shot 'fail-refuse-installer-ran.png'; Save-StateCopy 'state-refuse-defect.json'
      Resume-Tree $tree 'refuse-defect-cleanup'
      Fail "DEFECT: installer started although a profile refused to close (installerSeen=$installerSeen exe=$(Get-ExeVersion) after ${elapsed}s)"
    }
    if ($alphaKilled) {
      Save-Shot 'fail-refuse-alpha-killed.png'; Save-StateCopy 'state-refuse-defect.json'
      Resume-Tree $tree 'refuse-defect-cleanup'
      Fail "DEFECT: suspended profile process was terminated by the app instead of the install aborting (after ${elapsed}s, no abort toast seen first)"
    }
    if (-not $abortToast) {
      Save-Shot 'fail-refuse-no-abort.png'; Dump-Tree 'uia-refuse-no-abort.txt'; Save-StateCopy 'state-refuse-no-abort.json'
      Resume-Tree $tree 'refuse-cleanup'
      Fail "no honest abort toast within 300s of Restart now with a refusing profile (elapsed ${elapsed}s)"
    }
    Note "refuse: honest abort after ${elapsed}s: $abortToast"
    if ($elapsed -lt 90) {
      Resume-Tree $tree 'refuse-cleanup'
      Fail "install aborted after only ${elapsed}s - it did not wait QUIT_WAIT for the refusing profile"
    }
    Save-Shot 'ui-19-refuse-abort-toast.png'
    # Card must be back to ready/Restart now on its own (no refresh,
    # no stuck Installing) while the refusing browser is still up.
    $cardReady = Wait-TextLike "Update $R2Version is ready" 60
    $restartBtn = Get-ButtonElement 'Restart now'
    if (-not $cardReady -or -not $restartBtn) {
      Save-Shot 'fail-refuse-card-not-ready.png'; Dump-Tree 'uia-refuse-card-fail.txt'
      Resume-Tree $tree 'refuse-cleanup'
      Fail "card did not return to ready/Restart now after the abort (ready='$cardReady' restartButton=$($null -ne $restartBtn))"
    }
    if (Test-TextPresent "Installing update $R2Version") {
      Resume-Tree $tree 'refuse-cleanup'; Fail 'card stuck on Installing after the abort'
    }
    Note "refuse: card back to '$cardReady' with Restart now offered, no refresh needed"
    Save-Shot 'ui-19b-refuse-card-ready.png'
    # Unblock: resume and let the queued graceful close land. This
    # is the retry precondition; the retry install itself is the
    # next scenario (3 profiles, double Restart now).
    Resume-Tree $tree 'refuse-unblock'
    $s = Read-State
    if ($s -and $s.install_attempt) { Fail 'install_attempt recorded although installation aborted on profile closure' }
    Assert-AppStaged 'refuse-after-abort' $true | Out-Null
    if ((Get-ExeVersion) -ne $R1Version) { Fail 'exe version changed after aborted install' }
    $cat = Get-CatalogSnapshot 'refuse-after-abort'
    if ($cat.pointer.activeReleaseId -ne $CAT_SEQ5 -or -not $cat.staged) { Fail 'catalog state changed during aborted install' }
    Label "C1 refuse: aborted at QUIT_WAIT (${elapsed}s), honest toast, no installer, no install_attempt, staged+deferred preserved, catalog untouched, suspended browser NOT force-killed, card back to ready/Restart now; resume -> retry installs in the next scenario"
    $gone = Wait-ProfilesGone $launched 60 'refuse-after-resume'
    if (-not $gone) { Fail 'profile browsers did not close gracefully after unblock (retry precondition unmet; no API stop used)' }
    Note 'refuse: unblocked profiles closed; retry precondition met'
    Refresh-UpdatesCard
    $t = Wait-TextLike "Update $R2Version is ready" 180
    if (-not $t) { Save-Shot 'fail-refuse-retry-ui.png'; Dump-Tree 'uia-refuse-retry-fail.txt'; Fail 'card did not return to ready/deferred after abort (retry not offered)' }
    Note "refuse: retry offered on card: $t"
    Save-Shot 'ui-20-refuse-retry-ready.png'
    Save-StateCopy 'state-refuse-aborted.json'
  }

  Run-Scenario '6f6-closure-install-double-restart' '3 real profile browsers open; double-click Restart now on card and in confirmation; 250ms timeline: profiles gone before installer appears; single install to R2' {
    Open-UpdatesCard 'closure-pre'
    Assert-AppStaged 'closure-pre' $true | Out-Null
    $launched = @()
    foreach ($name in $script:profileNames) { $launched += Launch-Profile $name }
    $running = Get-RunningProfiles
    Note "running profiles before Restart now: $($running.Count)"
    if ($running.Count -lt 3) { Fail 'fewer than 3 profiles running before closure install' }
    Save-Shot 'ui-21-three-profiles-running.png'
    $tl = New-Timeline 'timeline-closure.txt'
    Timeline-Sample $tl $launched 'pre-click' | Out-Null
    # Profile browser windows steal foreground; mouse clicks must
    # land on the launcher, so bring it forward first.
    if (-not (Activate-App)) { Fail 'could not activate launcher window before double Restart now' }
    Start-Sleep 1
    Double-Invoke-Button 'Restart now' 60 | Out-Null
    $title = "NEXORA Browser $R2Version is available"
    if (-not (Wait-Element $title 60)) { Save-Shot 'fail-closure-no-modal.png'; Dump-Tree 'uia-closure-no-modal.txt'; Fail 'Restart now confirmation modal did not appear (closure scenario)' }
    $modalNames = Find-ByNameLike 'S6F Alpha|S6F Bravo|S6F Charlie|profiles close first'
    Note "restart confirmation modal mentions: [$($modalNames -join ' | ')]"
    Save-Shot 'ui-22-closure-restart-confirm.png'
    foreach ($name in $script:profileNames) {
      if (($modalNames -join ' ') -notmatch [regex]::Escape($name)) { Fail "restart confirmation did not name running profile $name" }
    }
    Label 'restart confirmation names all 3 running profiles; no unsaved-changes or team-session confirmation was presented before it (none exist in rig state - those paths NOT VERIFIED here)'
    $tConfirm = Get-Date
    if (-not (Activate-App)) { Fail 'could not activate launcher window before modal double-click' }
    Double-Invoke-ButtonAfterText $title 'Restart now' 60 | Out-Null
    Note "closure: confirmation double-clicked at $($tConfirm.ToString('HH:mm:ss.fff')); timeline polling"
    $profilesGoneMs = $null; $installerFirstMs = $null; $installerPids = @{}
    $exeNewMs = $null; $healthR2 = $null; $duplicateModalHandled = $false
    $deadline = (Get-Date).AddSeconds(300)
    $lastModalPoll = Get-Date
    $lastDiag = Get-Date
    while ((Get-Date) -lt $deadline) {
      $sample = Timeline-Sample $tl $launched ''
      if ($null -eq $profilesGoneMs -and $sample.alive.Count -eq 0) {
        $profilesGoneMs = $sample.ms
        Note "closure: all profile browser processes gone at +${profilesGoneMs}ms from timeline start"
      }
      foreach ($inst in $sample.installers) {
        if (-not $installerPids.ContainsKey($inst.pid)) {
          $installerPids[$inst.pid] = $sample.ms
          Note "closure: installer process first seen pid $($inst.pid) $($inst.name) $($inst.path) at +$($sample.ms)ms"
        }
      }
      if ($null -eq $installerFirstMs -and $sample.installers.Count -gt 0) { $installerFirstMs = $sample.ms }
      if ($null -eq $exeNewMs -and $sample.exeFile -eq $R2Version) { $exeNewMs = $sample.ms }
      $h = Get-Health
      if ($h -and $h.version -eq $R2Version) { $healthR2 = $h; break }
      # A duplicate confirmation from the double click must never
      # be confirmed a second time: answer Later and record it.
      if (-not $duplicateModalHandled -and ((Get-Date) - $lastModalPoll).TotalSeconds -gt 3 -and $sample.appCount -gt 0) {
        $lastModalPoll = Get-Date
        if (Test-TextPresent $title) {
          $duplicateModalHandled = $true
          Note 'closure: duplicate restart confirmation presented after double click - answering Later (never a second install confirmation)'
          Save-Shot 'ui-23-duplicate-confirm.png'
          try { Click-ButtonAfterText $title 'Later' 30 | Out-Null } catch { Note "duplicate modal Later failed: $($_.Exception.Message)" }
        }
      }
      if (((Get-Date) - $lastDiag).TotalSeconds -gt 15) {
        $lastDiag = Get-Date
        $toasts = Find-ByNameLike 'Installing launcher|Couldn.t update|still running|Another update operation'
        $runCount = -1
        try { $runCount = (Get-RunningProfiles).Count } catch {}
        $pidInfo = @($launched | ForEach-Object { $pp = Get-Process -Id $_.pid -ErrorAction SilentlyContinue; "$($_.name)/pid$($_.pid)=$(if ($pp) { $pp.ProcessName } else { 'gone' })" })
        Note "closure diag: toasts=[$($toasts -join ' | ')] apiRunning=$runCount pids=[$($pidInfo -join ', ')]"
        if (($toasts -join ' ') -match 'still running|did not close') {
          Note 'closure: apply aborted on profile closure - ending wait early to fail with the timeline'
          break
        }
      }
      Start-Sleep -Milliseconds 250
    }
    if (-not $healthR2) {
      Save-Shot 'fail-closure-timeout.png'; Save-StateCopy 'state-closure-timeout.json'; Dump-Tree 'uia-closure-timeout.txt'
      Fail "DEFECT closure-install: health did not report $R2Version within 300s of double Restart now with 3 profiles running (profilesGoneMs=$profilesGoneMs installerFirstMs=$installerFirstMs exeNewMs=$exeNewMs)"
    }
    Note "closure: health $R2Version; profilesGoneMs=$profilesGoneMs installerFirstMs=$installerFirstMs exeNewMs=$exeNewMs installerPids=[$($installerPids.Keys -join ',')] duplicateModal=$duplicateModalHandled"
    $script:summary.hashes['closure_timeline'] = [ordered]@{
      profiles_gone_ms = $profilesGoneMs; installer_first_ms = $installerFirstMs
      exe_new_ms = $exeNewMs; installer_pids = @($installerPids.Keys)
      duplicate_modal_handled = $duplicateModalHandled
    }
    if ($null -eq $profilesGoneMs) { Fail 'profile processes were never observed gone during install' }
    if ($null -ne $installerFirstMs -and $installerFirstMs -lt $profilesGoneMs) {
      Fail "DEFECT: installer process appeared at +${installerFirstMs}ms before profile processes were gone at +${profilesGoneMs}ms"
    }
    if ($null -eq $installerFirstMs) {
      Label 'installer process itself not captured in 250ms polling (passive NSIS between samples); ordering rests on profiles-gone timestamp preceding exe-version change and R2 health, plus install_attempt record - labelled'
      if ($null -ne $exeNewMs -and $exeNewMs -lt $profilesGoneMs) { Fail 'DEFECT: exe replaced before profile processes were gone' }
    } else {
      Label "timestamp ordering proven: profile processes gone at +${profilesGoneMs}ms, installer first seen at +${installerFirstMs}ms"
    }
    if ($installerPids.Count -gt 1) {
      Note "multiple installer pids observed (NSIS parent/child possible): [$($installerPids.Keys -join ', ')] - single-install judged by one install_attempt + one version transition"
    }
    Save-StateCopy 'state-closure-installed.json'
    Save-Shot 'ui-24-after-install.png'
  }

  Run-Scenario 'verify-r2-preserved' 'R2 health/FileVersion; staging cleaned; profiles + catalog staged state preserved across app install' {
    Assert-HealthVersion $R2Version 'verify-r2' | Out-Null
    if ((Get-ExeVersion) -ne $R2Version) { Fail "exe FileVersion $(Get-ExeVersion), expected $R2Version" }
    if (-not (Activate-App)) { Fail 'could not activate the app window on R2' }
    $gateOk = $false
    for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) { Dismiss-WhatsNew; $gateOk = Wait-Gate 60 }
    if (-not $gateOk) { Save-Shot 'fail-r2-gate.png'; Dump-Tree 'uia-r2-gate-fail.txt'; Fail 'main UI did not appear on R2' }
    Dismiss-WhatsNew
    $deadline = (Get-Date).AddSeconds(300)
    $clean = $false
    while ((Get-Date) -lt $deadline) {
      $s = Read-State
      if ($s -and -not $s.staged -and -not $s.install_attempt) {
        $leftovers = @(Get-ChildItem $stagingDir -Filter 'package*.bin' -ErrorAction SilentlyContinue)
        if ($leftovers.Count -eq 0) { $clean = $true; break }
      }
      Start-Sleep 5
    }
    Save-StateCopy 'state-r2-cleanup.json'
    if (-not $clean) { Fail 'staging was not cleaned up after the confirmed install' }
    Note 'staging cleaned after confirmed install (staged=null, install_attempt=null, package gone)'
    foreach ($name in $script:profileNames) {
      if (-not (Find-ProfileFile $name)) { Fail "profile $name missing after app install" }
    }
    Note 'all 3 profiles preserved across the app install'
    Open-UpdatesCard 'verify-r2'
    Assert-CatalogStagedUi 'r2-catalog-still-staged'
    Assert-ActiveCatalogUi $CAT_SEQ5 'r2-active5'
    $cat = Get-CatalogSnapshot 'r2-final'
    if ($cat.pointer.activeReleaseId -ne $CAT_SEQ5 -or -not $cat.staged) { Fail 'catalog staged state was disturbed by the app install' }
    Label 'app install left catalog untouched: seq6 still staged over active seq5, pointer seq5'
    try { Click-Button 'Check for application updates' 30 | Out-Null } catch { Note "R2 app check click: $($_.Exception.Message)" }
    $t = Wait-TextLike 'Up to date' 300
    if (-not $t) { Save-Shot 'fail-r2-not-uptodate.png'; Dump-Tree 'uia-r2-fail.txt'; Fail 'Updates card did not reach Up to date on R2' }
    Note 'R2 Updates card: Up to date; catalog still staged (independence after install)'
    Save-Shot 'ui-25-r2-uptodate-catalog-staged.png'
    Quit-App-Normal 'r2-final-quit' | Out-Null
    Note 'R2 verified, data preserved, ordinary quit clean'
  }

  if ($script:summary.defects.Count -gt 0) {
    $script:summary.result = 'defect-found'
    Note "6F.6 + 6F.7 CLOSURE/CONCURRENT: COMPLETED WITH $($script:summary.defects.Count) DEFECT(S) RECORDED"
  } else {
    $script:summary.result = 'pass'
    Note "6F.6 + 6F.7 CLOSURE/CONCURRENT: ALL SCENARIOS PASSED"
  }
} catch {
  $script:summary.result = 'fail'
  $script:summary.error = "$($_.Exception.Message)"
  try { Save-Shot 'fail-final.png' } catch {}
  try { Dump-Tree 'uia-fail-final.txt' } catch {}
  try { Save-StateCopy 'state-fail-final.json' } catch {}
  try { Get-CatalogSnapshot 'fail-final' | Out-Null } catch {}
  try { Disengage-Offline } catch {}
  Force-Stop-App 'failure cleanup'
} finally {
  $script:summary.scenarios = $script:scenarios
  $script:summary['ended_at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  ($script:summary | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $ev 'summary.json')
  Note "summary.json written: result=$($script:summary.result)"
}
if ($script:summary.result -ne 'pass') { exit 1 }
exit 0

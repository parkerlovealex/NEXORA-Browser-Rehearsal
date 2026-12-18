# NEXORA - Stage 6F catalog rig: 6F.3 (offline restart with a pending
# staged catalog) and 6F.8 (staged catalog preservation across a
# genuine R1 -> R2 app update). Disposable Windows runner only.
#
# Mechanism, honestly labelled:
# - App: rehearsal R1 2.3.0 (endpoint/pubkey overlay only; catalog
#   pipeline is production's, untouched by the overlay). R2 2.3.1 is
#   the rehearsal repo's latest release, so the app's genuine
#   background check may stage it at any point; the rig answers
#   Later whenever the prompt appears (6F.3 never installs it;
#   6F.8 installs it via Restart now with the catalog staged).
# - Catalog: the app's own Settings -> Updates catalog card against
#   the LIVE production pointer (read-only fetch by the app; this
#   rig never publishes, never moves the pointer, and activation is
#   local to this runner's app data). Bundled seq 3
#   (2026.11.28.3) -> chain 4/5/6 downloaded+verified STAGED,
#   latest 2026.12.05.2, pointer absent until Activate update.
# - Offline (6F.3): program-scoped Windows Firewall outbound block
#   rules on the app exe + every msedgewebview2.exe (Stage 3D/4D
#   technique) + a 1s network monitor asserting zero non-loopback
#   TCP observations from app/WebView2 PIDs + dropped-packet log.
# - Hashes: every file under catalog-store (relative path, size,
#   SHA-256) snapshotted before/after each transition and compared
#   exactly, except check-history.json (volatile bookkeeping of
#   checks that ran; listed, never silently ignored).
#
# UIA helpers copied/adapted from rig.ps1 (6E, enumeration only).
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('6F3', '6F8')][string]$Block,
  [Parameter(Mandatory = $true)][string]$SetupExe,
  [string]$EvidenceDir = (Join-Path $env:RUNNER_TEMP '6f-catalog-evidence'),
  [string]$R1Version = '2.3.0',
  [string]$R2Version = '2.3.1',
  [string]$BundledId = '2026.11.28.3',
  [string]$StagedId = '2026.12.05.2',
  [int]$StagedSeq = 6
)
$ErrorActionPreference = 'Stop'
$ev = $EvidenceDir
New-Item -ItemType Directory -Force $ev | Out-Null
$notes = Join-Path $ev 'notes.txt'
$script:phases = @()
$script:summary = [ordered]@{
  rig = 'stage6f-catalog'; block = $Block; r1 = $R1Version; r2 = $R2Version
  bundled_catalog = $BundledId; staged_catalog = $StagedId; staged_seq = $StagedSeq
  started_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  result = 'running'; error = $null; phases = @()
  ordering = [ordered]@{}; card_texts = [ordered]@{}; hashes = [ordered]@{}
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
function Stamp($key) {
  if (-not $script:summary.ordering.Contains($key)) {
    $script:summary.ordering[$key] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Note "ordering: $key at $($script:summary.ordering[$key])"
  }
}

# ---------- paths ----------
$exe = Join-Path $env:LOCALAPPDATA 'NEXORA Browser\nexora-browser.exe'
$appData = Join-Path $env:APPDATA 'nexora-browser'
$settingsPath = Join-Path $appData 'settings.json'
$stagingDir = Join-Path $appData 'update-staging'
$stateFile = Join-Path $stagingDir 'state.json'
$catalogDir = Join-Path $appData 'catalog-store'

# ---------- process / window helpers (6E rig pattern) ----------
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
  $p = Get-Process 'nexora-browser' -ErrorAction SilentlyContinue
  if ($p) { $p | Stop-Process -Force -ErrorAction SilentlyContinue; Note "app force-stopped ($why)" }
  Get-Process 'msedgewebview2' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
  Start-Sleep 2
}
function Quit-App-Normal($label) {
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
  $h = Wait-Health 120
  if (-not $h) { Fail "${label}: health endpoint did not answer" }
  Note "${label}: health name=$($h.name) version=$($h.version)"
  if ($h.name -ne 'nexora-browser') { Fail "${label}: health name mismatch: $($h.name)" }
  if ($h.version -ne $expect) { Fail "${label}: health version $($h.version), expected $expect" }
  return $h
}

# ---------- UI Automation helpers (6E rig pattern) ----------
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
function Wait-TextLike($pattern, $timeoutSec) {
  $deadline = (Get-Date).AddSeconds($timeoutSec)
  while ((Get-Date) -lt $deadline) {
    $root = Get-Root
    if ($root) {
      foreach ($el in (All-Elements $root)) {
        try {
          $n = $el.Current.Name
          if ($n -and $n -match $pattern) { return $n }
        } catch {}
      }
    }
    Start-Sleep 2
  }
  return $null
}
function Click-Button($name, $timeoutSec) {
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
  $title = "NEXORA Browser $R2Version is available"
  if (Test-TextPresent $title) {
    Note "${label}: background app-update prompt is up - answering Later"
    Save-Shot "ui-prompt-$label.png"
    Click-ButtonAfterText $title 'Later' 60 | Out-Null
    Stamp 'app_prompt_answered_later'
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
  $t = $null
  for ($attempt = 1; $attempt -le 4 -and -not $t; $attempt++) {
    Dismiss-UpdatePromptIfPresent $label | Out-Null
    try {
      Click-Button 'Settings' 30 | Out-Null
      Dismiss-UpdatePromptIfPresent $label | Out-Null
      Click-Button 'Updates' 30 | Out-Null
    } catch {
      Note "${label}: Updates navigation attempt $attempt blocked ($($_.Exception.Message)); dismissing any prompt and retrying"
      Dismiss-UpdatePromptIfPresent $label | Out-Null
      continue
    }
    $t = Wait-TextLike 'Device catalog' 30
    if (-not $t) { Dismiss-UpdatePromptIfPresent $label | Out-Null }
  }
  if (-not $t) { Dump-Tree "uia-updates-open-fail-$label.txt"; Save-Shot "fail-updates-open-$label.png"; Fail "${label}: Update Center did not open" }
  $app = Wait-TextLike 'Current version' 60
  if (-not $app) { Dump-Tree "uia-app-card-fail-$label.txt"; Save-Shot "fail-app-card-$label.png"; Fail "${label}: application update card not shown" }
  Note "${label}: Settings -> Updates open (app card + catalog card)"
}
function Collect-CardTexts($label) {
  # Verbatim update/catalog wording on screen, for the failure-
  # wording judgement. Recorded, not pattern-matched away.
  $root = Get-Root
  $texts = @()
  if ($root) {
    foreach ($el in (All-Elements $root)) {
      try {
        $n = $el.Current.Name
        if ($n -and $n -match 'update|catalog|version|download|verif|activat|fail|offline|network|check|ready|later|restart|discard|roll') {
          if ($texts -notcontains $n) { $texts += $n }
        }
      } catch {}
    }
  }
  $script:summary.card_texts[$label] = $texts
  $texts | Set-Content (Join-Path $ev "card-texts-$label.txt")
  Note "${label}: card texts recorded ($($texts.Count))"
  foreach ($t in $texts) { Note "  text: $t" }
  return $texts
}

# ---------- app-update staging state (read-only) ----------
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

# ---------- catalog store snapshots / assertions ----------
function Get-CatalogSnapshot($label) {
  $files = [ordered]@{}
  if (Test-Path $catalogDir) {
    foreach ($f in (Get-ChildItem $catalogDir -Recurse -File | Sort-Object FullName)) {
      $rel = $f.FullName.Substring($catalogDir.Length + 1) -replace '\\', '/'
      $files[$rel] = [ordered]@{
        size = $f.Length
        sha256 = (Get-FileHash $f.FullName -Algorithm SHA256).Hash.ToLower()
      }
    }
  }
  $pointer = $null
  $pf = Join-Path $catalogDir 'pointer.json'
  if (Test-Path $pf) {
    try {
      $p = Get-Content $pf -Raw | ConvertFrom-Json
      $pointer = [ordered]@{ activeReleaseId = $p.activeReleaseId; releaseSequence = $p.releaseSequence; previousReleaseId = $p.previousReleaseId }
    } catch { $pointer = 'unparseable' }
    Copy-Item $pf (Join-Path $ev "catalog-pointer-$label.json") -Force
  }
  $staged = $null
  $sf = Join-Path $catalogDir 'staged.json'
  if (Test-Path $sf) {
    try {
      $rec = Get-Content $sf -Raw | ConvertFrom-Json
      $steps = @($rec.steps)
      $staged = [ordered]@{
        baseline_id = $rec.baseline.releaseId; baseline_seq = $rec.baseline.releaseSequence
        baseline_source = $rec.baseline.source
        steps = @($steps | ForEach-Object { "$($_.releaseId)/seq$($_.releaseSequence)" })
        latest = $steps[$steps.Count - 1].releaseId
        staged_at = $rec.stagedAt
      }
    } catch { $staged = 'unparseable' }
    Copy-Item $sf (Join-Path $ev "catalog-staged-$label.json") -Force
  }
  $snap = [ordered]@{ label = $label; pointer = $pointer; staged = $staged; files = $files }
  ($snap | ConvertTo-Json -Depth 10) | Set-Content (Join-Path $ev "catalog-snapshot-$label.json")
  $script:summary.hashes[$label] = $snap
  Note "${label}: catalog snapshot recorded ($($files.Count) files, pointer=$(if ($pointer) { "$($pointer.activeReleaseId)/seq$($pointer.releaseSequence)" } else { 'absent' }), staged=$(if ($staged) { $staged.latest } else { 'absent' }))"
  return $snap
}
function Compare-CatalogSnapshots($a, $b, $label) {
  # Exact byte comparison of every catalog-store file, except
  # check-history.json (volatile check bookkeeping; listed).
  $diffs = @(); $volatile = @()
  $keys = @(@($a.files.Keys) + @($b.files.Keys) | Sort-Object -Unique)
  foreach ($k in $keys) {
    $av = $a.files[$k]; $bv = $b.files[$k]
    $same = ($null -ne $av) -and ($null -ne $bv) -and ($av.sha256 -eq $bv.sha256) -and ($av.size -eq $bv.size)
    if (-not $same) {
      $desc = "$k ($($a.label): $(if ($av) { $av.sha256 } else { 'absent' }) -> $($b.label): $(if ($bv) { $bv.sha256 } else { 'absent' }))"
      if ($k -eq 'check-history.json') { $volatile += $desc } else { $diffs += $desc }
    }
  }
  foreach ($v in $volatile) { Note "${label}: volatile catalog file changed (listed, allowed): $v" }
  if ($diffs.Count -gt 0) {
    Fail "${label}: catalog store changed where it must not: $($diffs -join '; ')"
  }
  Note "${label}: catalog store byte-identical ($($a.label) -> $($b.label), check-history excepted/listed)"
}
function Assert-StagedCatalog($label) {
  $sf = Join-Path $catalogDir 'staged.json'
  if (-not (Test-Path $sf)) { Fail "${label}: staged.json missing" }
  $rec = Get-Content $sf -Raw | ConvertFrom-Json
  $steps = @($rec.steps)
  $latest = $steps[$steps.Count - 1]
  if ($latest.releaseId -ne $StagedId -or $latest.releaseSequence -ne $StagedSeq) {
    Fail "${label}: staged latest $($latest.releaseId)/seq$($latest.releaseSequence), expected $StagedId/seq$StagedSeq"
  }
  if ($rec.baseline.releaseId -ne $BundledId) {
    Fail "${label}: staged baseline $($rec.baseline.releaseId), expected bundled $BundledId"
  }
  Note "${label}: staged catalog OK ($($steps.Count) steps, latest $StagedId seq $StagedSeq, baseline $BundledId)"
}
function Assert-NoPointer($label) {
  if (Test-Path (Join-Path $catalogDir 'pointer.json')) {
    Fail "${label}: pointer.json exists where the bundled catalog must still be active: $(Get-Content (Join-Path $catalogDir 'pointer.json') -Raw)"
  }
  Note "${label}: no pointer (bundled catalog still active, nothing auto-activated)"
}
function Assert-PointerSeq($label) {
  $deadline = (Get-Date).AddSeconds(120)
  while ((Get-Date) -lt $deadline) {
    $pf = Join-Path $catalogDir 'pointer.json'
    if (Test-Path $pf) {
      try {
        $p = Get-Content $pf -Raw | ConvertFrom-Json
        if ($p.activeReleaseId -eq $StagedId -and $p.releaseSequence -eq $StagedSeq) {
          Note "${label}: pointer OK active=$($p.activeReleaseId) seq=$($p.releaseSequence) previous=$($p.previousReleaseId)"
          return
        }
      } catch {}
    }
    Start-Sleep 2
  }
  Fail "${label}: pointer did not reach $StagedId seq $StagedSeq"
}
function Assert-ActiveShown($expectId, $label) {
  $t = Wait-TextLike "^$([regex]::Escape($expectId))$" 90
  if (-not $t) {
    Save-Shot "fail-active-$label.png"; Dump-Tree "uia-active-fail-$label.txt"
    Fail "${label}: active catalog value not shown, expected $expectId"
  }
  Note "${label}: active catalog shown: $t"
}
function Wait-CatalogStagedUi($label, $timeoutSec) {
  $t = Wait-TextLike "Update downloaded and verified: $([regex]::Escape($StagedId))" $timeoutSec
  if (-not $t) {
    Save-Shot "fail-catalog-staged-$label.png"; Dump-Tree "uia-catalog-staged-fail-$label.txt"
    Fail "${label}: staged catalog status not shown within ${timeoutSec}s"
  }
  Note "${label}: status reached: $t"
  Stamp 'catalog_staged_shown'
}

# ---------- offline engage / disengage (Stage 3D/4D technique) ----------
$script:wvRuleCount = 0
$script:monJob = $null
$script:monLog = $null
function Engage-Offline {
  $wv2Paths = @()
  foreach ($proc in (Get-Process 'msedgewebview2' -ErrorAction SilentlyContinue)) {
    try { if ($proc.Path) { $wv2Paths += $proc.Path } } catch {}
  }
  if ($wv2Paths.Count -eq 0) {
    $wv2Paths = @(Get-ChildItem 'C:\Program Files (x86)\Microsoft\EdgeWebView\Application\*\msedgewebview2.exe' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
  }
  $wv2Paths = @($wv2Paths | Sort-Object -Unique)
  if ($wv2Paths.Count -eq 0) { Fail 'no WebView2 exe found to block; offline cannot be proven' }
  Note "WebView2 paths to block: $($wv2Paths -join '; ')"
  netsh advfirewall firewall add rule name="S6F-BLOCK-APP" dir=out action=block program="$exe" enable=yes | Out-Null
  $script:wvRuleCount = 0
  foreach ($wv in $wv2Paths) {
    $script:wvRuleCount++
    netsh advfirewall firewall add rule name="S6F-BLOCK-WV2-$($script:wvRuleCount)" dir=out action=block program="$wv" enable=yes | Out-Null
  }
  netsh advfirewall set allprofiles logging droppedconnections enable maxfilesize 32767 | Out-Null
  $ruleDump = netsh advfirewall firewall show rule name="S6F-BLOCK-APP" verbose | Out-String
  $ruleDump += netsh advfirewall firewall show rule name="S6F-BLOCK-WV2-1" verbose | Out-String
  $ruleDump | Set-Content (Join-Path $ev 'firewall-rules.txt')
  if ($ruleDump -notmatch 'Action:\s+Block') { Fail 'firewall block rule did not verify as Action: Block' }
  Note 'firewall outbound block rules installed for the app and WebView2 (verified Action: Block)'
  $script:monLog = Join-Path $ev 'net-monitor.log'
  $monitorScript = {
    param($logPath)
    while ($true) {
      try {
        $pids = @(Get-Process -Name 'nexora-browser', 'msedgewebview2' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
        if ($pids.Count -gt 0) {
          $conns = Get-NetTCPConnection -ErrorAction SilentlyContinue | Where-Object { $pids -contains $_.OwningProcess -and $_.RemoteAddress -notin @('127.0.0.1', '::1', '0.0.0.0', '::') }
          foreach ($c in $conns) {
            Add-Content $logPath "[$(Get-Date -Format HH:mm:ss)] pid=$($c.OwningProcess) $($c.LocalAddress):$($c.LocalPort) -> $($c.RemoteAddress):$($c.RemotePort) state=$($c.State)"
          }
        }
      } catch {}
      Start-Sleep -Seconds 1
    }
  }
  $script:monJob = Start-Job -ScriptBlock $monitorScript -ArgumentList $script:monLog
  Note 'OFFLINE ENGAGED: firewall blocks app + WebView2 outbound; network monitor running'
  Stamp 'offline_engaged'
}
function Disengage-Offline {
  $fwLog = Join-Path $env:SystemRoot 'System32\LogFiles\Firewall\pfirewall.log'
  if (Test-Path $fwLog) { Copy-Item $fwLog (Join-Path $ev 'pfirewall.log') -Force; Note 'firewall dropped-packet log copied' }
  netsh advfirewall firewall delete rule name="S6F-BLOCK-APP" | Out-Null
  for ($i = 1; $i -le $script:wvRuleCount; $i++) { netsh advfirewall firewall delete rule name="S6F-BLOCK-WV2-$i" | Out-Null }
  if ($script:monJob) { Stop-Job $script:monJob -ErrorAction SilentlyContinue; Remove-Job $script:monJob -Force -ErrorAction SilentlyContinue }
  $monCount = 0
  if ($script:monLog -and (Test-Path $script:monLog)) {
    $monLines = @(Get-Content $script:monLog)
    $monCount = $monLines.Count
    Note "network monitor recorded $monCount non-loopback connection observations during the offline phase"
    $monLines | Select-Object -First 50 | ForEach-Object { Note "monitor: $_" }
  } else {
    Note 'network monitor recorded ZERO non-loopback connection observations during the offline phase (log file was never created)'
  }
  $script:summary['offline_monitor_observations'] = $monCount
  Note 'OFFLINE DISENGAGED: firewall block rules removed'
  Stamp 'offline_disengaged'
  if ($monCount -ne 0) { Fail 'the network monitor saw non-loopback connections from the app while it was meant to be offline' }
}

# ---------- shared setup ----------
function Install-R1-And-Launch {
  $p = Start-Process $SetupExe -ArgumentList '/S' -Wait -PassThru
  Note "silent install exit code: $($p.ExitCode)"
  if ($p.ExitCode -ne 0) { Fail 'silent install of R1 failed' }
  Start-Sleep 3
  if (-not (Test-Path $exe)) { Fail "installed exe not found: $exe" }
  $fv = Get-ExeVersion
  Note "installed exe FileVersion: $fv"
  if ($fv -ne $R1Version) { Fail "installed FileVersion $fv, expected $R1Version" }
  Start-Process $exe
  for ($i = 0; $i -lt 120 -and -not (Test-Path $settingsPath); $i++) { Start-Sleep 1 }
  if (-not (Test-Path $settingsPath)) { Fail 'settings.json was not created on first launch' }
  Force-Stop-App 'settings edit (setup)'
  $settings = Get-Content $settingsPath -Raw | ConvertFrom-Json
  $settings.api_enabled = $true
  $settings.minimize_to_tray = $false
  $settings | ConvertTo-Json -Depth 10 | Set-Content $settingsPath
  Note 'settings: api_enabled=true, minimize_to_tray=false (rig-controlled)'
  Start-Process $exe
  Assert-HealthVersion $R1Version 'install' | Out-Null
  if (-not (Activate-App)) { Fail 'could not activate the app window on first start' }
  if (-not (Wait-Gate 1500)) {
    Save-Shot 'fail-first-run-gate.png'; Dump-Tree 'uia-first-run-gate-fail.txt'
    Fail 'the main UI did not appear (first-run gate did not lift within 1500s)'
  }
  Save-Shot 'ui-01-main-r1.png'
  Dismiss-WhatsNew
  Dismiss-UpdatePromptIfPresent 'install' | Out-Null
  $s = Read-State
  if ($s -and $s.staged) { Note "install: background check already staged app $($s.staged.version) during setup (genuine)"; Stamp 'app_update_staged' }
  else { Note 'install: app update not staged yet' }
}
function Stage-Catalog($label) {
  Open-UpdatesCard $label
  Assert-ActiveShown $BundledId "$label-bundled"
  Save-Shot "ui-$label-updates-initial.png"
  if (Test-Path (Join-Path $catalogDir 'staged.json')) {
    Note "${label}: catalog already staged before any click (background check; genuine)"
    Stamp 'catalog_staged_before_click'
  } else {
    Click-Button 'Check for catalog updates' 60 | Out-Null
    Stamp 'catalog_check_clicked'
  }
  # Poll disk + UI; answer the app prompt Later whenever it lands.
  $deadline = (Get-Date).AddSeconds(1200)
  $stagedOnDisk = $false
  while ((Get-Date) -lt $deadline) {
    Dismiss-UpdatePromptIfPresent $label | Out-Null
    $s = Read-State
    if ($s -and $s.staged -and $s.staged.version -eq $R2Version) { Stamp 'app_update_staged' }
    if (Test-Path (Join-Path $catalogDir 'staged.json')) {
      try {
        $rec = Get-Content (Join-Path $catalogDir 'staged.json') -Raw | ConvertFrom-Json
        $steps = @($rec.steps)
        if ($steps[$steps.Count - 1].releaseId -eq $StagedId) { $stagedOnDisk = $true; break }
      } catch {}
    }
    Start-Sleep 5
  }
  if (-not $stagedOnDisk) {
    Save-Shot "fail-$label-catalog-not-staged.png"; Dump-Tree "uia-$label-catalog-fail.txt"
    Fail "${label}: catalog $StagedId was not staged on disk within 1200s"
  }
  Stamp 'catalog_staged_on_disk'
  Wait-CatalogStagedUi $label 300
  Assert-StagedCatalog $label
  Assert-NoPointer $label
  Assert-ActiveShown $BundledId "$label-still-bundled"
  Collect-CardTexts "$label-staged" | Out-Null
  Save-Shot "ui-$label-catalog-staged.png"
}
function Activate-Catalog($label) {
  Dismiss-UpdatePromptIfPresent $label | Out-Null
  Click-Button 'Activate update' 60 | Out-Null
  Stamp 'catalog_activate_clicked'
  $t = Wait-TextLike "Catalog $([regex]::Escape($StagedId)) is activated\." 900
  if (-not $t) {
    Save-Shot "fail-$label-activate.png"; Dump-Tree "uia-$label-activate-fail.txt"
    Fail "${label}: catalog activation status not shown"
  }
  Note "${label}: status reached: $t"
  Assert-PointerSeq $label
  if (Test-Path (Join-Path $catalogDir 'staged.json')) { Fail "${label}: staged.json still present after activation" }
  Note "${label}: staged record cleared after activation"
  Collect-CardTexts "$label-activated" | Out-Null
  Save-Shot "ui-$label-catalog-activated.png"
}
function Restart-And-Assert-Active($expectVersion, $label) {
  Quit-App-Normal "$label-quit"
  Start-Process $exe
  Assert-HealthVersion $expectVersion "$label-relaunch" | Out-Null
  if (-not (Activate-App)) { Fail "${label}: could not activate the app window after relaunch" }
  if (-not (Wait-Gate 600)) { Save-Shot "fail-$label-gate.png"; Dump-Tree "uia-$label-gate-fail.txt"; Fail "${label}: main UI did not return after relaunch" }
  Dismiss-WhatsNew
  Dismiss-UpdatePromptIfPresent $label | Out-Null
  Open-UpdatesCard $label
  Assert-ActiveShown $StagedId "$label-active-$StagedSeq"
  Assert-PointerSeq $label
  Collect-CardTexts "$label-final" | Out-Null
  Save-Shot "ui-$label-final-active.png"
}

$script:snapA = $null
try {
  Note "block: $Block; evidence dir: $ev; setup exe: $SetupExe"
  if (-not (Test-Path $SetupExe)) { Fail "R1 setup exe not found: $SetupExe" }
  $setupItem = Get-Item $SetupExe
  $script:summary.hashes['r1_setup_sha256'] = (Get-FileHash $SetupExe -Algorithm SHA256).Hash.ToLower()
  Note "R1 setup: $($setupItem.Name) $($setupItem.Length) bytes sha256 $($script:summary.hashes['r1_setup_sha256'])"
  if ($setupItem.Length -lt 5MB) { Fail 'R1 setup exe is implausibly small' }
  if (Test-Path $appData) { Note 'WARNING: app-data dir already exists on this runner; baseline may not be a clean install' }

  if ($Block -eq '6F3') {
    Run-Phase '6f3-1-install-r1' { Install-R1-And-Launch }
    Run-Phase '6f3-2-stage-catalog' {
      Stage-Catalog '6f3'
      $script:snapA = Get-CatalogSnapshot '6f3-a-before-offline'
      Save-StateCopy 'app-state-6f3-a.json'
      $s = Read-State
      Note "6f3: app-update state at staging: staged=$(if ($s -and $s.staged) { $s.staged.version } else { 'none' }) deferred=$(if ($s) { $s.deferred_version } else { 'none' })"
    }
    Run-Phase '6f3-3-offline-restart' {
      Quit-App-Normal '6f3-pre-offline-quit'
      if (Get-Process 'nexora-browser' -ErrorAction SilentlyContinue) { Fail '6f3: app still running before offline engage' }
      Engage-Offline
      try {
        Start-Process $exe
        Assert-HealthVersion $R1Version '6f3-offline-launch' | Out-Null
        Stamp 'offline_relaunch_health'
        if (-not (Activate-App)) { Fail '6f3: could not activate the app window offline' }
        if (-not (Wait-Gate 600)) {
          Save-Shot 'fail-6f3-offline-gate.png'; Dump-Tree 'uia-6f3-offline-gate-fail.txt'
          Fail '6f3: main UI did not appear on offline restart (gate did not lift within 600s)'
        }
        Dismiss-WhatsNew
        if (Dismiss-UpdatePromptIfPresent '6f3-offline') {
          Note '6f3: app-update prompt appeared offline and was answered Later (recorded)'
        }
        Open-UpdatesCard '6f3-offline'
        Wait-CatalogStagedUi '6f3-offline' 300
        Assert-StagedCatalog '6f3-offline'
        Assert-NoPointer '6f3-offline'
        Assert-ActiveShown $BundledId '6f3-offline-still-bundled'
        if (-not (Test-TextPresent 'Activate update')) { Fail '6f3: Activate update action missing offline (staged state not restored for approval)' }
        Collect-CardTexts '6f3-offline' | Out-Null
        Save-Shot 'ui-6f3-offline-updates.png'
        $snapB = Get-CatalogSnapshot '6f3-b-offline'
        Compare-CatalogSnapshots $script:snapA $snapB '6f3-offline-restart'
        # Give background checks time to fail offline, then re-verify
        # wording + bytes: a failed check must preserve the staged
        # chain and must not invent a catalog failure.
        Note '6f3: waiting 75s offline for background checks to fail, then re-verifying'
        Start-Sleep 75
        Dismiss-UpdatePromptIfPresent '6f3-offline-wait' | Out-Null
        Wait-CatalogStagedUi '6f3-offline-after-wait' 120
        Assert-NoPointer '6f3-offline-after-wait'
        Assert-ActiveShown $BundledId '6f3-offline-after-wait-bundled'
        $texts = Collect-CardTexts '6f3-offline-after-wait'
        Save-Shot 'ui-6f3-offline-after-wait.png'
        $catalogFail = @($texts | Where-Object { $_ -match 'catalog' -and $_ -match 'fail|could not|unavailable|error' })
        if ($catalogFail.Count -gt 0) {
          Fail "6f3: spurious catalog failure wording offline while a verified staged update is pending: $($catalogFail -join ' | ')"
        }
        Note '6f3: no catalog failure wording offline; staged state intact after background-check window'
        $snapB2 = Get-CatalogSnapshot '6f3-b2-offline-after-wait'
        Compare-CatalogSnapshots $script:snapA $snapB2 '6f3-offline-after-wait'
        Save-StateCopy 'app-state-6f3-offline.json'
      } finally {
        Disengage-Offline
      }
    }
    Run-Phase '6f3-4-activate-after-restore' {
      Note '6f3: network restored; activating the staged catalog in the same session'
      Activate-Catalog '6f3'
      $snapC = Get-CatalogSnapshot '6f3-c-after-activation'
      $script:summary['snap_c_files'] = @($snapC.files.Keys)
    }
    Run-Phase '6f3-5-restart-new-catalog' {
      Restart-And-Assert-Active $R1Version '6f3'
      Get-CatalogSnapshot '6f3-d-final' | Out-Null
      Quit-App-Normal '6f3-final-quit'
    }
  } else {
    Run-Phase '6f8-1-install-r1' { Install-R1-And-Launch }
    Run-Phase '6f8-2-stage-catalog-and-app' {
      Stage-Catalog '6f8'
      # The app update must also be genuinely staged + deferred
      # before Restart now, with ordering recorded honestly.
      $deadline = (Get-Date).AddSeconds(900)
      $ready = $false
      $lastCheckClick = (Get-Date).AddMinutes(-10)
      while ((Get-Date) -lt $deadline) {
        Dismiss-UpdatePromptIfPresent '6f8' | Out-Null
        $s = Read-State
        if ($s -and $s.staged -and $s.staged.version -eq $R2Version) {
          Stamp 'app_update_staged'
          if ($s.deferred_version -eq $R2Version) { $ready = $true; break }
          if (Test-TextPresent 'Later') {
            Note '6f8: app update staged, not yet deferred - clicking Later on the card'
            try { Click-Button 'Later' 30 | Out-Null; Stamp 'app_prompt_answered_later' } catch { Note "6f8: Later click failed: $($_.Exception.Message)" }
          }
        } elseif ((Test-TextPresent 'Download update')) {
          Note '6f8: app offer present but not downloaded - clicking Download update'
          Click-Button 'Download update' 30 | Out-Null
          Start-Sleep 5
        } elseif ((((Get-Date) - $lastCheckClick).TotalSeconds -gt 120) -and ((Test-TextPresent 'Not checked yet') -or (Test-TextPresent 'Could not check for updates'))) {
          Note '6f8: app card idle/failed - clicking Check for application updates'
          try { Click-Button 'Check for application updates' 15 | Out-Null } catch { Click-Button 'Check now' 15 | Out-Null }
          $lastCheckClick = Get-Date
        }
        Start-Sleep 5
      }
      if (-not $ready) {
        Save-Shot 'fail-6f8-app-not-staged.png'; Dump-Tree 'uia-6f8-app-fail.txt'; Save-StateCopy 'app-state-6f8-fail.json'
        Fail "6f8: app $R2Version was not staged+deferred within 900s"
      }
      $s = Read-State
      $pkg = Join-Path $stagingDir $(if ($s.staged.file) { $s.staged.file } else { 'package.bin' })
      if (-not (Test-Path $pkg)) { Fail "6f8: staged app package missing: $pkg" }
      $pkgSha = (Get-FileHash $pkg -Algorithm SHA256).Hash.ToLower()
      if ($pkgSha -ne $s.staged.sha256) { Fail '6f8: staged app package hash mismatch' }
      Note "6f8: app $R2Version staged+deferred (package sha256 $pkgSha); catalog staged $StagedId unactivated"
      $script:summary.hashes['app_package_sha256'] = $pkgSha
      Save-StateCopy 'app-state-6f8-before-update.json'
      # Catalog must still be staged (the app staging must not have
      # touched it) before we snapshot.
      Wait-CatalogStagedUi '6f8-before-update' 120
      Assert-StagedCatalog '6f8-before-update'
      Assert-NoPointer '6f8-before-update'
      $script:snapA = Get-CatalogSnapshot '6f8-a-before-app-update'
      Collect-CardTexts '6f8-before-update' | Out-Null
      Save-Shot 'ui-6f8-both-staged.png'
    }
    Run-Phase '6f8-3-restart-now-app-update' {
      Note '6f8: clicking Restart now (app card) with the catalog staged unactivated'
      Click-Button 'Restart now' 60 | Out-Null
      $title = "NEXORA Browser $R2Version is available"
      $modal = Wait-Element $title 60
      if (-not $modal) { Save-Shot 'fail-6f8-no-modal.png'; Dump-Tree 'uia-6f8-no-modal.txt'; Fail '6f8: Restart now confirmation modal did not appear' }
      Collect-CardTexts '6f8-restart-confirm' | Out-Null
      Save-Shot 'ui-6f8-restart-confirm.png'
      $tConfirm = Get-Date
      Click-ButtonAfterText $title 'Restart now' 60 | Out-Null
      Stamp 'app_restart_now_confirmed'
      Note "6f8: confirmation accepted at $($tConfirm.ToString('HH:mm:ss')); observing installer + relaunch (no force-kill in this phase)"
      $deadline = (Get-Date).AddSeconds(900)
      $appExitedOnce = $false; $installerSeen = $false; $attemptCopied = $false
      $rigRelaunched = $false; $exeNewSince = $null; $healthR2 = $null; $lastTuple = ''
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
          Note "6f8 observe: +$([int]((Get-Date) - $tConfirm).TotalSeconds)s $tuple"
          $lastTuple = $tuple
        }
        if (-not $attemptCopied) {
          $s = Read-State
          if ($s -and $s.install_attempt) {
            Note "6f8: install_attempt recorded (version=$($s.install_attempt.version) from=$($s.install_attempt.from_version))"
            Save-StateCopy 'app-state-6f8-attempt.json'
            $attemptCopied = $true
          }
        }
        if ($h -and $h.version -eq $R2Version) { $healthR2 = $h; break }
        if ($appExitedOnce -and $h -and $h.version -eq $R1Version -and $installerProcs.Count -eq 0 -and ((Get-Date) - $tConfirm).TotalSeconds -gt 120) {
          Save-StateCopy 'app-state-6f8-not-confirmed.json'
          Fail '6f8: the old version started again after the installer ran (install not confirmed)'
        }
        if ($fv -eq $R2Version -and $appProcs.Count -eq 0 -and $installerProcs.Count -eq 0) {
          if (-not $exeNewSince) { $exeNewSince = Get-Date }
          elseif (-not $rigRelaunched -and ((Get-Date) - $exeNewSince).TotalSeconds -gt 20) {
            Note '6f8: new exe in place, installer gone, app not auto-relaunched - rig launches it'
            Start-Process $exe
            $rigRelaunched = $true
            $script:summary['rig_relaunched_after_install'] = $true
          }
        } else { $exeNewSince = $null }
        Start-Sleep 2
      }
      if (-not $healthR2) {
        Save-Shot 'fail-6f8-timeout.png'; Save-StateCopy 'app-state-6f8-timeout.json'
        Fail "6f8: health did not report $R2Version within 900s of Restart now (installer seen: $installerSeen)"
      }
      Stamp 'r2_health'
      Note "6f8: health reports $R2Version (+$([int]((Get-Date) - $tConfirm).TotalSeconds)s; installer observed: $installerSeen; rig relaunched: $rigRelaunched)"
      $script:summary['install_seconds_from_confirm'] = [int]((Get-Date) - $tConfirm).TotalSeconds
      $script:summary['installer_process_observed'] = $installerSeen
      Save-StateCopy 'app-state-6f8-installed.json'
      # Hash the catalog store immediately on R2 start, before any
      # UI interaction: the app update must not have silently
      # activated, discarded or corrupted the staged catalog.
      $snapB1 = Get-CatalogSnapshot '6f8-b1-r2-start'
      Compare-CatalogSnapshots $script:snapA $snapB1 '6f8-across-app-update-immediate'
      Assert-NoPointer '6f8-r2-start'
      Assert-StagedCatalog '6f8-r2-start'
      Save-Shot 'ui-6f8-after-install.png'
    }
    Run-Phase '6f8-4-catalog-preserved-on-r2' {
      Assert-HealthVersion $R2Version '6f8-r2' | Out-Null
      if ((Get-ExeVersion) -ne $R2Version) { Fail '6f8: exe FileVersion is not R2' }
      if (-not (Activate-App)) { Fail '6f8: could not activate the app window on R2' }
      $gateOk = $false
      for ($try = 0; $try -lt 6 -and -not $gateOk; $try++) {
        Dismiss-WhatsNew
        $gateOk = Wait-Gate 60
      }
      if (-not $gateOk) { Save-Shot 'fail-6f8-gate.png'; Dump-Tree 'uia-6f8-gate-fail.txt'; Fail '6f8: main UI did not appear on R2' }
      Dismiss-WhatsNew
      Open-UpdatesCard '6f8-r2'
      Wait-CatalogStagedUi '6f8-r2' 300
      Assert-StagedCatalog '6f8-r2'
      Assert-NoPointer '6f8-r2'
      Assert-ActiveShown $BundledId '6f8-r2-still-bundled'
      if (-not (Test-TextPresent 'Activate update')) { Fail '6f8: Activate update action missing on R2 (staged state not restored)' }
      Collect-CardTexts '6f8-r2-preserved' | Out-Null
      Save-Shot 'ui-6f8-r2-catalog-preserved.png'
      $snapB2 = Get-CatalogSnapshot '6f8-b2-r2-updates-open'
      Compare-CatalogSnapshots $script:snapA $snapB2 '6f8-across-app-update-ui'
    }
    Run-Phase '6f8-5-activate-on-r2' {
      Activate-Catalog '6f8'
      Get-CatalogSnapshot '6f8-c-after-activation' | Out-Null
    }
    Run-Phase '6f8-6-restart-new-catalog' {
      Restart-And-Assert-Active $R2Version '6f8'
      Get-CatalogSnapshot '6f8-d-final' | Out-Null
      Quit-App-Normal '6f8-final-quit'
    }
  }

  $script:summary.result = 'pass'
  Note "STAGE 6F BLOCK $Block : ALL PHASES PASSED"
} catch {
  $script:summary.result = 'fail'
  $script:summary.error = "$($_.Exception.Message)"
  try { Save-Shot 'fail-final.png' } catch {}
  try { Dump-Tree 'uia-fail-final.txt' } catch {}
  try { Save-StateCopy 'app-state-fail-final.json' } catch {}
  try { Get-CatalogSnapshot 'fail-final' | Out-Null } catch {}
  # If the offline phase failed mid-way, never leave block rules up.
  try {
    netsh advfirewall firewall delete rule name="S6F-BLOCK-APP" | Out-Null
    for ($i = 1; $i -le $script:wvRuleCount; $i++) { netsh advfirewall firewall delete rule name="S6F-BLOCK-WV2-$i" | Out-Null }
    if ($script:monJob) { Stop-Job $script:monJob -ErrorAction SilentlyContinue; Remove-Job $script:monJob -Force -ErrorAction SilentlyContinue }
  } catch {}
  Force-Stop-App 'failure cleanup'
} finally {
  $script:summary.phases = $script:phases
  $script:summary['ended_at'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  ($script:summary | ConvertTo-Json -Depth 12) | Set-Content (Join-Path $ev 'summary.json')
  Note "summary.json written: result=$($script:summary.result)"
}
if ($script:summary.result -ne 'pass') { exit 1 }
exit 0

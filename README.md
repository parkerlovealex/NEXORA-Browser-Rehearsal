# Stage 6E — controlled R1 → R2 update rehearsal

Proves the genuine end-to-end self-update of the installed NEXORA
Browser — background check, silent download, signature + signed-version
verification, durable staging, **Later** across quit/relaunch,
**Restart now**, passive NSIS install, confirmation by the new version
starting, staging cleanup, and profile/settings/catalog preservation —
on a channel isolated from production. This is the proof Stage 6B
deliberately did not claim (no genuine newer production-signed package
existed to stage).

## Layout in the rehearsal repo (`parkerlovealex/NEXORA-Browser-Rehearsal`)

| File | Place at |
|---|---|
| `rehearsal.yml` | `.github/workflows/rehearsal.yml` |
| `rig.ps1` | repo root |
| `overlay.py` | repo root |
| `README-rehearsal.md` | repo root (optional) |

Required repo secret: `TAURI_SIGNING_PRIVATE_KEY` (rehearsal-only key,
no password). The production signing key is never present here.

## How a run works

Dispatch the workflow manually (input: exact app-repo commit, default
the accepted 6D-era HEAD `2d486bfd…`). Three jobs:

1. **build** (matrix R1 `2.3.0`, R2 `2.3.1`, windows-latest) —
   checks out `parkerlovealex/NEXORA-Browser` at the pinned SHA and
   this repo for scripts. `overlay.py` first asserts the checkout is
   production-configured **exactly** (production endpoint, production
   pubkey by SHA-256 `d25e3442…`, `requireSignedVersion: true`,
   `installMode: passive`, `createUpdaterArtifacts: true`, one
   consistent version), then overlays only version + endpoint
   (→ this repo) + pubkey (→ rehearsal key), then asserts no
   production trust string survives. `productName`/`identifier` stay
   production's, so install dir and app-data dir are the real ones.
   Locked CLI 2.13.0 is verified (signed-version recording needs
   ≥ 2.11.5), catalog integrity is checked source + dist, and
   `tauri build --bundles nsis` signs with the rehearsal key. The
   `.sig` trusted comment must carry `version: <target>` — the app
   would refuse the package otherwise, so the build fails there
   instead of publishing a broken R2.
2. **publish-r2** — writes `latest.json` (production shape;
   `windows-x86_64-nsis` and `windows-x86_64` name the same
   package+signature; asset name dot-normalized like production) and
   recreates release `v2.3.1-rehearsal` with the installer +
   `latest.json`. **Not a prerelease**: the endpoint is
   `releases/latest/download/latest.json`. The job verifies
   `releases/latest` resolves to the tag and `latest.json` fetches
   unauthenticated with the right version. Re-runs delete + recreate,
   so they are idempotent.
3. **rehearsal** (windows-latest, 300 min) — installs R1 silently on
   the fresh runner and runs `rig.ps1` against the live rehearsal
   endpoint. R2 is already published, so the app's real background
   check (~8 s after launch, download-first, then prompt) may stage
   during setup; the rig handles and records whatever state it finds
   (including answering the background prompt with **Later**).
   Evidence (notes, screenshots, staging-state copies, snapshots,
   `summary.json`) uploads `always()`; the test install is removed
   afterwards.

## Rig phases (`rig.ps1`, fail-fast)

1. Silent-install R1, FileVersion `2.3.0`; first launch online
   (first-run gate downloads engine + fingerprint library; onboarding
   dismissed via UIA). Rig-controlled settings recorded in the
   baseline: `api_enabled=true` (health + profile API),
   `minimize_to_tray=false` (so an ordinary close is a genuine quit).
   Two controlled profiles created through the local API — one with a
   manual UA override stored exactly as the edit form stores it
   (`navigator.user_agent` verbatim + `ua_config.custom_override`) —
   then baseline hashes (profiles, settings, catalog pointer/
   snapshots).
2. Settings → Updates: wait/trigger (Check now / Download update if
   the card offers them) until `2.3.1` is staged and verified on disk
   (size + SHA-256 against `state.json`) and the card shows
   “Update 2.3.1 is ready to install” (or the deferred wording).
   Running version still `2.3.0`.
3. **Later** (unless already deferred in setup), ordinary quit —
   nothing installs, deferral + staged package persist — relaunch:
   health `2.3.0`, no re-prompt, staged restored, card shows
   “Update 2.3.1 is ready. You chose to install it later.”
4. **Restart now** + confirmation modal (no profile browser running,
   checked via API). Installer/app/health transitions are observed and
   timestamped — installer launch is never reported as installation —
   until health reports `2.3.1`. Nothing is force-killed in this phase
   except cleanup after a timeout failure. If the passive installer
   does not auto-relaunch, the rig launches the new exe after a
   sustained idle window and records that it did.
5. R2 verified: health + FileVersion `2.3.1`; staging cleaned
   (`staged`/`install_attempt` null, package gone); card reaches
   “Up to date” after Check now; profiles byte-identical, UA override
   verbatim, settings field-diffed (volatile fields listed, others
   fail), catalog pointer/snapshots preserved; shortcut exists and
   targets the installed exe; clean ordinary quit.
6. `summary.json`: per-phase pass/fail + timings, hashes,
   installer observations, whether Later happened during setup,
   install seconds from confirmation.

Secrets: `settings.json` holds the local API signing secret; the rig
reads it only to mint a JWT in memory. It is never logged or copied
into evidence (settings evidence is a redacted field dump + hash).

## Isolation guarantees

- Production repo, releases, tags and workflow are never written.
- A rehearsal build cannot update from production (endpoint + key
  overlaid, asserted), and a production install cannot see or verify
  a rehearsal package (different repo, different key).
- The only write credential used is this repo's own `github.token`
  (`contents: write`) plus the rehearsal signing secret.
- Runs are serialized (`concurrency`, never cancel-in-progress) so
  two dispatches cannot race the R2 release or kill an install.

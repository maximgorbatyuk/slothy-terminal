# Release Guide

## Prerequisites

Before your first release, complete the one-time setup below. For subsequent releases, skip straight to [Releasing a New Version](#releasing-a-new-version).

### One-Time Setup

#### 1. Apple credentials

Create `.env` from the example and fill in your values:

```bash
cp .env.example .env
```

Required variables:

```
APPLE_ID=your@email.com
APP_SPECIFIC_PASSWORD=xxxx-xxxx-xxxx-xxxx
TEAM_ID=EKKL63HDHJ
```

Generate an app-specific password at [appleid.apple.com](https://appleid.apple.com).

#### 2. Sparkle signing tools

Download and extract Sparkle tools (used for signing DMGs for auto-updates):

```bash
mkdir -p sparkle-tools
curl -L -o /tmp/Sparkle.tar.xz https://github.com/sparkle-project/Sparkle/releases/latest/download/Sparkle-2.8.1.tar.xz
tar -xJf /tmp/Sparkle.tar.xz -C sparkle-tools --strip-components=1
rm /tmp/Sparkle.tar.xz
```

If you don't have signing keys yet:

```bash
./sparkle-tools/bin/generate_keys
```

Copy the public key and set it in Xcode → Target → Info → `SUPublicEDKey`.

#### 3. Xcode package resolution

Xcode resolves the pinned official libghostty-vt binary during the build. A clean checkout needs network access to the package hosts on the first build.

---

## Releasing a New Version

The release pipeline is driven by `scripts/release.sh`, which is **idempotent on `VERSION`**: a partial / failed run can be re-invoked with the same version and it will resume rather than re-bump the build number. Two files have to be prepared by hand before running it; everything else is automated.

### Step 1 — Prepare `CHANGELOG.md`

Add a `[VERSION]` entry to `CHANGELOG.md`. The release script greps for `[$VERSION]` during preflight and aborts if it's missing.

### Step 2 — Prepare `appcast.xml`

Add a new `<item>` at the top of the `<channel>` section with **placeholders** for the values the script will fill in:

```xml
<item>
  <title>Version 2026.2.6</title>
  <pubDate>Sun, 16 Feb 2026 12:00:00 +0000</pubDate>
  <sparkle:version>BUILD_NUMBER</sparkle:version>
  <sparkle:shortVersionString>2026.2.6</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
  <description><![CDATA[
    <h2>What's New</h2>
    <ul>
      <li>Your changes here</li>
    </ul>
  ]]></description>
  <enclosure
    url="https://github.com/maximgorbatyuk/slothy-terminal/releases/download/v2026.2.6/SlothyTerminal-2026.2.6.dmg"
    type="application/octet-stream"
    sparkle:edSignature="SIGNATURE_HERE"
    length="FILE_SIZE_IN_BYTES"
  />
</item>
```

Leave the three placeholders **as literal strings** — `BUILD_NUMBER`, `SIGNATURE_HERE`, `FILE_SIZE_IN_BYTES`. The script's preflight check requires `SIGNATURE_HERE` to be present; it substitutes all three after the build.

Set `<pubDate>` to the current date in RFC 2822 format and the marketing version to the version you intend to ship.

### Step 3 — Run `release.sh`

```bash
./scripts/release.sh 2026.2.6
# or, to auto-bump the patch segment of the current MARKETING_VERSION:
./scripts/release.sh
```

What the script does, in order:

1. **Preflight** — verifies `gh` is installed and authenticated, `sparkle-tools/bin/sign_update` exists, `appcast.xml` carries the `SIGNATURE_HERE` placeholder, and `CHANGELOG.md` has a `[VERSION]` entry. If a GitHub release `vVERSION` already exists, the script exits cleanly (status 0) without touching anything.
2. **Pre-release commit** — if the working tree is dirty, stages everything and commits as `"Commit before release VERSION"`. This is destructive in the sense that *any* uncommitted file is swept in — review `git status` before invoking.
3. **Bump Xcode project version** — rewrites `MARKETING_VERSION` and increments `CURRENT_PROJECT_VERSION` in `project.pbxproj`. If `MARKETING_VERSION` is already `VERSION` (a resumed run), reuses the existing build number instead of advancing it.
4. **Build, sign, notarize** — invokes `scripts/build-release.sh`. Reuses an existing stapled DMG at `build/SlothyTerminal-VERSION.dmg` if its `CFBundleVersion` matches the bumped build number — re-runs skip the 5–15 min build when nothing has changed.
5. **Sparkle signing** — runs `sparkle-tools/bin/sign_update` against the DMG.
6. **Substitute placeholders in `appcast.xml`** — replaces `BUILD_NUMBER`, `SIGNATURE_HERE`, and `FILE_SIZE_IN_BYTES` with the real values. Verifies the substitution succeeded; aborts if any placeholder remains.
7. **Extract release notes** from the `[VERSION]` section of `CHANGELOG.md`.
8. **Commit release files** — `git add` the bumped `project.pbxproj`, updated `appcast.xml`, and the changelog; commit as `"chore: release VERSION"`.
9. **Push and merge to main** — pushes the release branch and fast-forwards `main` (this is why the GitHub release tag lands on `main`'s tip, not on the working branch).
10. **Create the GitHub release** — `gh release create vVERSION` with the extracted notes and uploads the DMG.

Output is colorized step-by-step. Pipe to `tee` with `FORCE_COLOR=1` if you want a coloured log:

```bash
FORCE_COLOR=1 ./scripts/release.sh 2026.2.6 2>&1 | tee build/release.log
```

### Step 4 — Verify

Open the app and go to **SlothyTerminal → Check for Updates**. Sparkle should detect the new version and offer to install.

### Re-running after a failure

Because `release.sh` is idempotent on `VERSION`, the safest recovery from a failed run is to re-invoke it with the same `VERSION`. The Xcode version bump, DMG cache, appcast substitution, and GitHub-release-existence check all short-circuit on second invocation. If you want to force a fresh build, delete `build/SlothyTerminal-VERSION.dmg` before re-running.

If you genuinely need a brand-new build number against the same `VERSION` (e.g. the DMG you shipped was bad), revert the pbxproj bump manually before re-running.

---

## Updating libghostty-vt

The Xcode target links the `GhosttyVt` product from `Vendor/GhosttyVt/Package.swift`. The manifest pins the official binary URL and SHA-256. The root SwiftPM test package excludes the app terminal runtime.

1. Pick a numbered [libghostty-vt release](https://lib.ghostty.org/vt/release-notes.html).
2. Download its XCFramework ZIP, `SHA256SUMS`, and `SHA256SUMS.minisig`. Verify the checksum file with the public key in [Ghostty's installation guide](https://lib.ghostty.org/vt/installing.html), then verify the ZIP against the signed checksum file.
3. Update the URL and checksum together in `Vendor/GhosttyVt/Package.swift`. Review the linked libraries in Ghostty's release dependency manifest and refresh `SlothyTerminal/Resources/Licenses/GHOSTTY_LICENSE` as needed.
4. Run the SwiftPM suite and build the Xcode app from a clean checkout. Use [Testing](testing.md) to exercise terminal behavior in the new build.

## Quick Reference

| Step | Command |
|------|---------|
| Resolve Xcode packages | `xcodebuild -project SlothyTerminal.xcodeproj -scheme SlothyTerminal -resolvePackageDependencies` |
| Full release (auto-bump patch) | `./scripts/release.sh` |
| Full release (explicit version) | `./scripts/release.sh 2026.2.6` |
| Build + notarize DMG only | `./scripts/build-release.sh VERSION` |
| Sign DMG manually | `./sparkle-tools/bin/sign_update build/SlothyTerminal-VERSION.dmg` |
| Get file size | `stat -f%z build/SlothyTerminal-VERSION.dmg` |
| Inspect script log w/ colour | `FORCE_COLOR=1 ./scripts/release.sh VERSION 2>&1 \| tee build/release.log` |

## Versioning Scheme

- **Marketing Version** (`MARKETING_VERSION`): `YYYY.M.PATCH` (e.g. `2026.2.6`). Shown to users. Rewritten by `release.sh` Step 3.
- **Build Number** (`CURRENT_PROJECT_VERSION`): monotonically increasing integer. Auto-incremented by `release.sh` Step 3 (or reused on a resumed run with the same `MARKETING_VERSION`).
- **Git Tag**: `vYYYY.M.PATCH` (e.g. `v2026.2.6`). Created implicitly by `gh release create`.

Both values are written into `project.pbxproj` for the Debug and Release configurations simultaneously — `release.sh` uses a global `sed`, so manual edits should follow the same pattern.

---

## Copy-Paste Release Sequence

Replace `VERSION` with the target version (e.g. `2026.2.6`).

```bash
# 1. Go to the project
cd ~/projects/macos/SlothyTerminal

# 2. Prepare CHANGELOG.md and the appcast entry with its placeholders.

# 3. Run the release pipeline
./scripts/release.sh VERSION
```

`release.sh` handles version bump, build/notarize/sign, appcast substitution, commit, push, merge to `main`, and `gh release create`.

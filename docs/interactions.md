# Interactions

Everything the app talks to that lives outside its own process. There is no first-party backend.

## libghostty-vt and the terminal PTY

- **Process I/O** — `TerminalPTY` opens a Darwin pseudo-terminal, launches the agent or shell, and handles I/O, window-size changes, and process exit.
- **Emulation** — `TerminalVT` feeds raw PTY bytes into `ghostty_terminal_vt_write`, handles terminal events, and passes terminal replies and encoded input back to the PTY.
- **AppKit** — `GhosttySurfaceView` handles system input and clipboard integration. `TerminalRenderer` draws the cells, cursor, and selection using the VT state.

Xcode resolves the official `GhosttyVt` binary package. See [Release Guide](release.md) for version and checksum updates.

## STTextView + tree-sitter (in-process, SPM dependencies)

The file editor (`Views/Editor/`) is backed by two SPM packages resolved into the Xcode target:

- **STTextView** — AppKit text view exposed to SwiftUI via `STTextViewSwiftUI.TextView`. Drives the line numbers, line highlight, and wrapping. Plugin API is **add-only** — `SyntaxHighlightingPlugin` is installed once at first `makeNSView` and never replaced; language / theme changes mutate the coordinator in place. See `docs/gotchas.md`.
- **SwiftTreeSitter** + bundled grammars (`TreeSitterSwift`, `TreeSitterMarkdown`) — used for capture-driven syntax highlighting. `EditorLanguage.loadHighlightsQuery()` resolves the per-grammar `queries/highlights.scm` resource from the SPM-generated bundle and feeds it to `Query` for rendering. The bundle-name match uses an exact suffix so `TreeSitterMarkdownInline` doesn't shadow `TreeSitterMarkdown`.

Both dependencies are intentionally absent from the SPM test target — only the Xcode target links them.

## Spawned subprocesses

| Process | Spawned by | Purpose | Notes |
|---|---|---|---|
| `claude` | `TerminalPTY`, command from `ClaudeAgent` | Claude CLI / TUI session | Path resolution prefers Mach-O over Node wrapper. `ANTHROPIC_API_KEY` is forwarded if present in the app environment. |
| `opencode` | `TerminalPTY`, command from `OpenCodeAgent` | OpenCode CLI / TUI session | Uses `OPENCODE_PATH` or a PATH lookup. Initial prompts use `--prompt`. |
| `$SHELL` (default `/bin/zsh`) | `TerminalPTY`, command from `TerminalAgent` | Plain shell | Used as a host for Claude/OpenCode tabs too (see `AgentType.needsShellHost`). |
| `git` | `Services/GitProcessRunner.swift` via `Process` (not a PTY) | Repo operations powering the Git client view | Stdout / stderr captured, default 30s timeout, run inside `Task.detached`. Used by `GitService`, `GitStatsService`, `GitWorkingTreeService`. |
| Python scripts | `Services/PythonScriptScanner.swift` | Discover repo-local Python helpers for the prompts UI | Read-only filesystem scan; nothing executed. |

All four agent classes (terminal/claude/opencode plus `TerminalView.makeLaunchEnvironment`) inject the required `TERM=xterm-256color`, `COLORTERM=truecolor`, `TERM_PROGRAM=SlothyTerminal`, `TERM_PROGRAM_VERSION` environment variables. Without them, shells launched from the app mishandle escape sequences. See `docs/gotchas.md`.

For interactive zsh sessions, `TerminalShellIntegration` supplies hooks that report the working directory (OSC 7) and prompt state (OSC 133). Explicit commands and other shells can emit their own terminal hooks.

## Outbound HTTP

| Endpoint | Caller | Purpose | Auth |
|---|---|---|---|
| `https://raw.githubusercontent.com/maximgorbatyuk/slothy-terminal/main/appcast.xml` | Sparkle (in-process), URL set as `SUFeedURL` in `Info.plist` | Auto-update feed | EdDSA signature on each enclosure verified against `SUPublicEDKey`. |
| Cursor dashboard endpoints (`/api/dashboard/get-filtered-usage-events`, `/api/dashboard/get-current-period-usage`) | `Services/CursorUsageProvider.swift` | Per-event and aggregated usage for the Cursor stats popover | `WorkosCursorSessionToken` cookie composed from a userID + JWT (the JWT is read from Cursor.app's SQLite state DB or the Keychain). |
| Other AI-provider usage endpoints | provider-specific files in `Services/` | Token / spend snapshots for `claude`, `codex`, `opencode` | Credentials per provider, all stored via `UsageKeychainStore`. See `docs/authentication.md`. |
| GitHub Releases | `gh` CLI invoked from `scripts/release.sh` (build-time only) | Create release, upload DMG | The user's `gh auth login` session. |
| Apple notarization service | `xcrun notarytool` invoked from `scripts/build-release.sh` (build-time only) | Sign + staple the DMG | `.env` Apple ID + app-specific password, stored in a Keychain notarization profile. |
| `https://release.files.ghostty.org/libghostty-vt/` | Xcode SwiftPM package resolution (build-time only) | Download the official VT static XCFramework | Artifact SHA-256 pinned in `Vendor/GhosttyVt/Package.swift`. |

The app has no telemetry, analytics, or crash-reporting endpoint.

## OS integration

| Mechanism | Code | Purpose |
|---|---|---|
| `NSServices` (Finder Services menu) | `Info.plist` declares two services; selectors live in `Services/FinderServicesProvider.swift`; cold-launch requests are queued in `Services/FinderServiceRequestQueue.swift` and drained when the SwiftUI scene appears. | Right-click a folder in Finder → *New SlothyTerminal Tab Here* / *…Window Here*. |
| `NSWorkspace.urlForApplication(withBundleIdentifier:)` | `Services/ExternalAppManager.swift` | Detects installed editors (VS Code, Cursor, Xcode, JetBrains, Sublime, BBEdit, Nova, etc.) and surfaces the *Open in…* menu in the title bar. |
| Drag-and-drop | various `Views/` files | Workspace reordering, file paths into prompts. |
| Bundled fonts | `Resources/Fonts/`, registered at launch by `AppDelegate.assertBundledFontsRegistered()` | Custom UI font option. `ATSApplicationFontsPath` quirk documented inline in `Info.plist` — do not change to `"Fonts"`. |
| Sparkle | `Services/UpdateManager.swift` | Wraps `SPUStandardUpdaterController` and exposes the *Check for Updates…* menu item. |

## Filesystem touchpoints

- An app-private temporary zsh startup directory provides the terminal hooks for interactive zsh sessions. The user's startup files still load from their normal location.
- `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` — Cursor.app's SQLite token store, read by `CursorUsageProvider` if the user picks auto-detect.
- `~/Library/Preferences/<bundle id>.plist` — `UserDefaults` storage used by Sparkle and by `ConfigManager` for the JSON config blob.
- `~/Library/Application Support/SlothyTerminal/directory-tree-state.json` — sidebar directory-tree expansion state, read/written by `DirectoryTreeExpansionStore` (debounced writes, flushed synchronously at app termination).
- macOS Keychain — service `com.slothyterminal.usage` (see `docs/authentication.md`).
- Arbitrary user files via the editor — `FileEditorService` reads and writes whatever path the user double-clicks in the Files sidebar or saves to. Writes are atomic and follow symlinks so a symlinked dotfile stays linked. Reads enforce a 10 MB cap and a NUL-byte binary sniff before decoding.

## What this section is not

There are no inbound webhooks, message queues, scheduled jobs, or background daemons. There is no event bus other than `NotificationCenter` and SwiftUI's own observation. Cross-component messaging that you'd reach for an event bus to express in a server app is, in this codebase, a method on `AppState` or an `@Observable` change.

# CLAUDE.md — Silica

Guidance for AI coding agents (Claude Code and similar) working in this repository.
Read it fully before changing code. If anything here disagrees with the actual repo, **the repo wins**: fix this file in the same change.

## What Silica is

A text and code editor for macOS, written in **Swift** with **SwiftUI + AppKit**.
- Repo: https://github.com/perez987/Silica
- Default UI language: **English**, with a full **Spanish** translation.
- Platform: macOS only (no iOS targets), macOS 15 or later. Liquid Glass needs macOS 26.
- It is a fork of https://github.com/dqhieu/Silica. Features are ported from there by hand: this fork has **no** git support, split panes, configurable shortcuts or test target, so leave those parts out, and localize what comes in.

## Repository layout

```
Silica/
├── Xcode-project/
│   ├── Silica.xcodeproj
│   ├── Silica/              # App sources
│   │   ├── App/             # Entry point, app delegate, menu commands
│   │   ├── Editor/          # AppKit text view, gutter, folding, minimap; Outline/, Preview/, Syntax/
│   │   ├── Models/          # Workspace, buffers, settings, search and replace
│   │   ├── Support/         # Glue for AppKit, Finder, file watching, updates
│   │   ├── Terminal/        # Integrated terminal (libghostty-vt)
│   │   ├── Views/           # SwiftUI views
│   │   ├── Resources/       # `silica` command-line tool, third-party licenses
│   │   └── en.lproj/, es.lproj/
│   └── Vendor/GhosttyVt/    # Swift package for the prebuilt libghostty-vt
├── Scripts/
│   ├── release.sh           # Builds, signs, creates the DMG and notarizes it
│   ├── publish.sh           # Publishes the DMG as a GitHub release and updates appcast.xml
│   └── dmg-arrow.swift      # Draws the arrow of the DMG window
├── Distribute/              # Generated DMG output (git-ignored)
├── appcast.xml              # Sparkle update feed, read from `main` by installed copies
└── CLAUDE.md
```

The `Silica/` folder is synchronized with the Xcode target: new source files are picked up without editing `project.pbxproj`.

## Development environment

The project is worked on across several machines; code must build on all of them:

| Machine | Architecture | macOS | Xcode |
|---|---|---|---|
| Mac Pro (main, holds the repo) | Intel x86_64 | Tahoe (26) | 26 (sometimes 27) |
| Mac M4 (secondary) | Apple Silicon | 27 | 27 |

Resulting rules:
- **Do not use Xcode 27 / macOS 27-only APIs** without guarding them with `if #available(macOS 27, *)`.
- `#available` is not enough for a symbol that the Xcode 26 SDK doesn't have: that code also goes inside `#if !SILICA_MACOS_26_SDK`, a condition the project sets when building with the macOS 26 SDK (see `SettingsView.swift`).
- Do not raise the deployment target (15.0) or Swift version (5 mode) unless explicitly asked.
- Build with **Universal (x86_64 + arm64)** in mind.
- The Intel Mac Pro has **no Homebrew**. Do not suggest `brew install`; tools are installed from their source repo (`make install`) or via `npm`.

## Build and test

From the repo root:

```bash
# List available schemes
xcodebuild -list -project Xcode-project/Silica.xcodeproj

# Debug build
xcodebuild -project Xcode-project/Silica.xcodeproj -scheme Silica -configuration Debug build
```

- After any code change, **build** before calling the task done, without new warnings.
- There is no test target: try the change in the running app, in light and dark appearance if it touches the UI.
- Release builds are optimized differently and have crashed where Debug didn't (Xcode 26); build Release too for risky changes.
- If you cannot build (e.g. a Linux environment without Xcode), say so clearly in your summary and review the code with extra care.

## Architecture and conventions

- **SwiftUI** for app structure, windows, menus and settings.
- **AppKit** (`NSTextView`, `NSScrollView`, `NSTextFinder`, …) for the editor, wrapped with `NSViewRepresentable` / `NSViewControllerRepresentable`.
- Code is `@MainActor` by default (`SWIFT_DEFAULT_ACTOR_ISOLATION`); mark what runs off the main thread `nonisolated`. All UI and `NSTextStorage` manipulation stays on the main thread.
- The editor uses **TextKit 2** (`textLayoutManager`). Never touch `NSTextView.layoutManager`: it switches the view to TextKit 1 for good.
- Comments that explain *why* often record a workaround for a TextKit, SwiftUI or Xcode 26 bug: keep them, and the code they explain.
- When touching the SwiftUI ↔ AppKit bridge, respect the `makeNSView` / `updateNSView` / `Coordinator` lifecycle: `updateNSView` is called often; do not recreate state or reset the selection there.
- Style: idiomatic Swift, prefer `let` over `var`, descriptive names, no force unwraps unless failure is clearly impossible.
- Keep changes minimal and focused: do not reformat or reorganize files unrelated to the task.

### Things that break easily

- **Menus.** `AppCommands()` must be on both `WindowGroup`s in `SilicaApp.swift`: without it on the second, Save, Save As and Close Tab disappear. A `CommandMenu`, though, appears once per scene it is added to, so `EditorCommands()` goes on the first only.
- **Find bar highlighting (⌘F).** Matches are highlighted as the user types because `EditorTextView.scrollRangeToVisible` lays out the viewport again while the find bar has the focus. If highlighting stops working, look there first.

## Localization (English + Spanish)

Translations live in `.lproj` folders (`en.lproj`, `es.lproj`), each containing:
- `Localizable.strings` — app UI strings.
- `ServicesMenu.strings` — strings for the Services menu entries.

Rules:
- Every user-facing string must be localized; **never** leave hard-coded literals in the UI.
- `Text("…")` and `Button("…")` look a literal up by themselves, but a `String` is shown as it is: use `String(localized:)` for text that passes through a `String` (computed titles, alerts, AppKit, undo names).
- Every new key must be added to **both** `en.lproj` and `es.lproj`, in the matching file, with the same key.
- Keep the `"key" = "value";` format valid (escaped quotes, trailing semicolon); a single syntax error breaks the whole file at runtime. Check with `plutil -lint`.
- Spanish: Spain Spanish, neutral and concise, consistent with existing translations. It runs longer than English: check that it fits in segmented controls and narrow sidebars.

## Distribution: signed and notarized DMG

- `Scripts/release.sh` → builds Release, signs with *Developer ID*, creates the DMG in `Distribute/` and notarizes it (`xcrun notarytool` + `xcrun stapler`).
- `Scripts/publish.sh` → creates the GitHub release (tag `v<version>`), uploads the DMG, signs it for Sparkle, and commits and pushes `appcast.xml` to `main`. Pass the changes in `RELEASE_NOTES`, one per line, in English.
- To release: raise **both** `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (Sparkle compares the build number), merge into `main`, then run `release.sh` and `publish.sh`.
- Do not edit the version in `appcast.xml` by hand: it would offer a DMG that doesn't exist yet.
- The DMG is built with **`appdmg`** (default, `DMG_TOOL=appdmg`) or **`create-dmg` from npm (sindresorhus)** (`DMG_TOOL=node`); no other DMG tools.
- **Credentials**: never write passwords, private Team IDs, API keys or notarization profiles into the repo. Use a keychain profile (`notarytool --keychain-profile`) or environment variables.
- Scripts are **zsh** (`#!/bin/zsh`, they re-exec under zsh if started with bash/sh) and run with `set -euo pipefail`.
- DMG window design: no background picture, so it follows Light/Dark mode; `Scripts/dmg-arrow.swift` draws the arrow as a transparent PNG at build time.
- Do not run `publish.sh` or create releases/tags without the user's explicit confirmation.

## Git

- Do not commit or push unless asked. If on `main`, create a branch first.
- Clear, imperative commit messages in English.
- Do not commit build artifacts: `build/`, `DerivedData/`, `*.dmg`, `Distribute/*`, `xcuserdata/`, `.DS_Store`.

## Checklist before finishing

1. The project builds without new warnings (or you state why it could not be built).
2. New strings exist in both `en.lproj` and `es.lproj`.
3. Nothing requires macOS/Xcode 27 without `#available`.
4. No credentials or binaries were added to the repo.
5. The final summary explains what changed and what is still pending.

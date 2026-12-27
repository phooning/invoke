# Invoke

Invoke is a high-performance, native macOS application launcher and keyboard-driven file browser. It's the most lightweight alternative for Spotlight, favoring speed, memory optimizations, and native libraries.

Exact application matches come first in ordinary search. Typing `finder` selects the system's Finder.app ahead of headers, folders, and indexed documents. Applications also answer to the other names they declare, so `settings` and `system preferences` both select System Settings.

<img width="1239" height="502" alt="Screenshot 2026-12-21 at 07 49 34" src="https://github.com/user-attachments/assets/6eaf82a8-a6e6-4737-87fb-6bfae63b4481" />

## Build and run

Open `invoke.xcodeproj` with Xcode 27.3, select the `invoke` scheme and My Mac, then Run. The project currently targets macOS 27.2.1. For an optimized local build:

```sh
Scripts/build.sh Release
open .build/xcode/Build/Products/Release/invoke.app
```

Invoke appears in the menu bar with a Command icon. Press **Control–Shift–Space** to show or dismiss the launcher. If registration fails, the menu bar icon becomes a warning sign and its menu says why. Choose **Settings** to record a different combination. To use Command–Space, first release that shortcut in System Settings → Keyboard → Keyboard Shortcuts → Spotlight, then record it in Invoke. **Launch at Login** is an explicit menu action.

Xcode and the build script use the project's Apple Development signing configuration. The signing identity must be available to the build session. To build on a Mac without those credentials, use `Scripts/build.sh Release --adhoc`. This produces a separate build under `.build/adhoc` with the production bundle identifier and a revision-specific designated requirement.

The script verifies signing and hardened runtime. To install, quit the build copy and move the built app to Applications in Finder. Open that copy before enabling Launch at Login. Opening a second copy with the production identifier quits the one that was already running. macOS may prompt again when first replacing an ad-hoc build with a development-signed build. Leave the installed path stable for login and permission checks.

## Search

| Input | Behavior |
| --- | --- |
| `finder`, `xco`, `settings` | Application names, prefixes, acronyms, and fuzzy matches, plus indexed filenames |
| `~/Projects/`, `/Volumes/` | Direct directory listing |
| `~/Projects/lex` | Complete names starting with `lex` in that directory |
| `f recording`, `f *.swift` | Recursive literal or glob filename search in configured roots |
| `f! *.swift` | Include hidden and ignored entries |
| `rg CaptureEngine`, `rg/ Capture.*` | Literal or regex content search with path, line number, and preview |
| `du ~/Downloads` | Show largest entries with dust. Press Return to start the scan |
| `https://github.com` | Open the URL on Return |
| `128 * 256`, `= (128 - 1) / 2` | Evaluate arithmetic. Press Return to copy |

A dot-prefixed name such as `~/project/.g` includes hidden entries in direct completion. `./` and `../` are relative to the home directory. Enter a directory in the query with a trailing slash, or press Right Arrow with that result focused. Return opens it through macOS.

`fd`, `rg`, and `dust` are optional. Invoke looks in Homebrew, MacPorts, user-local, and inherited absolute PATH locations. Settings accepts explicit executable paths. The native filename fallback supports literals, globs, hidden entries, and configured exclusions. Git and tool-specific ignore files are handled by the external tools. Set search roots in Settings to keep recursive operations focused. Up to 60 results are displayed per query.

## Keys

| Key | While typing | With result focus |
| --- | --- | --- |
| Up / Down, Page Up / Page Down | Select a result | Same |
| Home / End | Standard text editing | First / last result |
| Return | Open the selection | Same |
| Command–Return | Reveal in Finder | Same |
| Tab | Show actions for the selection | Same |
| F6 | Move to the results | Move to the query |
| Space | Type a space | Quick Look. Arrows keep moving through results |
| Right / Left | Move the caret | Enter the folder / go to its parent |
| Command–C | Copy the selected text | Copy a file reference |
| Command–Delete | Delete to the start of the line | Confirm moving the item to Trash |
| Command–Shift–C | Copy the absolute path | Same |
| Command–T | Open the folder in the terminal app | Same |
| Command–R / Command–M | Rename / move the item | Same |
| Escape | Dismiss Invoke | Close the preview, or dismiss Invoke |
| Any letter | Type | Return to the query and type |

Cut, paste, undo, and the other macOS editing keys work in the query. Return pressed while the search is pending can open the selected result within 150 ms of the press, provided the selection is ready and the query, focus, and launcher session still match. Navigation cancels the queued press. Dimmed rows belong to the previous query and cannot be opened.

Invoke uses your account's filesystem permissions. macOS may prompt when a selected root is protected. A same-volume move or rename fails on a destination collision. Cross-volume moves are unsupported. Choose **Open in Editor** for content matches. Invoke can pass a line number to the VS Code CLI when available, and otherwise opens the file with its configured or default editor.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design, [QUALIFICATION.md](QUALIFICATION.md) for test commands and the desktop checklist, and [CAMPAIGN-I.md](CAMPAIGN-I.md) for current results.

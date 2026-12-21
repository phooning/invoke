# Phase II

This is the original Phase II record. See [PHASE-II.1.md](PHASE-II.1.md) for current signing and verification.

## Why the launcher blinked

Every keystroke made the search controller publish an empty result list before any provider had run. The launcher treated that as a real answer. It emptied the table and shrank the panel to 90 points, then grew it back when application results arrived about 3 ms later.

`Tests/Presentation.swift` uses only the public surface, so the same file ran against both versions. It typed 48 keystrokes:

| | Phase I | Phase II |
| --- | ---: | ---: |
| Panel resizes | 68 | 0 |
| Collapses | 34 | 0 |
| Collapses observed in the window server | 31 | 0 |
| Result table emptied | 34 | 0 |
| Search field editor replaced, caret moved, focus lost | 0 | 0 |

The last row rules out focus changes, field reconstruction, and repeated window ordering as causes.

The fix separates "no answer yet" from "no results". Old rows stay until the new query has an answer and cannot be opened meanwhile. Rows are rewritten in place, and the panel keeps its height while a query is edited.

## Other defects found and fixed

| Defect in Phase I | Now |
| --- | --- |
| Return pressed right after typing was lost | Added deferred Return. Phase II.1 tightened the deadline and selection rules. |
| Invoke became the active application each time it opened | The previous application stays active and gets the keyboard back |
| Cut, copy, paste, undo, and select all had no menu to act through | They work in the query |
| Command–Delete while typing started a Trash operation | It deletes text. Trash needs result focus |
| Entering a folder moved focus back to the query | Focus stays, and going up selects the folder you left |
| A failed file operation was silent if the launcher had closed | The launcher reopens with the reason |
| "Renamed" and similar messages were overwritten at once | They stay until the next edit or selection |
| Recording the current shortcut in Settings opened the launcher | The shortcut pauses while recording |
| Two running copies both answered the shortcut | The newest copy replaces the older one |
| `~/Library` could not be completed | Flag-hidden items appear once part of the name is typed |

## File operations

Rename and move work inside opened folders, check the identity of both the item and its folder, and cannot overwrite an existing destination. A swap inside the remaining window between check and rename is detected afterward and undone. If undoing is impossible, Invoke says where the item is. This is detection and recovery, not a race-free operation. Tests replace the source, substitute a symlink, create the destination, replace the parent folder, remove permissions, and delete the source inside that window.

Moves to another volume are refused.

## Status

| Capability | Status |
| --- | --- |
| Blink fix, stable rows, caret, selection | Implemented and verified by window state, not pixels |
| Shortcut, dismissal, focus return, rapid presses, full screen, two displays, duplicate copies | Implemented and verified on the Release app |
| Quick Look and rename confirmation | Implemented and verified in the test process |
| Shortcut during Quick Look and confirmation | Implemented and verified in the test process |
| File operations | Implemented and verified on fixtures. Move and Trash dialogs not exercised |
| Spotlight search and degraded mode | Search verified. Degraded mode implemented but not verified here, because the index is available |
| Input methods | Partially verified with simulated marked text |
| Sleep and wake, display reconfiguration while open | Implemented but not verified |
| Editor and terminal handoff, removable volumes, protected folders | Implemented but not verified in the desktop app |
| Launch at login | Unchanged and not verified, to leave your setting alone |
| Pixel-level timing and flicker measurement | Blocked. The session has no Screen Recording permission |
| 30-minute desktop soak | Deferred. It would take over the keyboard of a Mac in use |
| Usage-based ranking, cross-volume moves | Deferred |

## Signing

Phase II signed ad hoc. The designated requirement was tied to that build's hash. Folder permissions and login item approval could be requested again after rebuilding. Phase II.1 configures Apple Development signing and keeps ad-hoc signing available as an explicit build option.

## Remaining risks

- Memory settles at 35 to 38 MiB after heavy use. Most of it is ordinary heap: application metadata the system keeps after reading each app's name, and AppKit caches. Reading names directly saved memory but changed 3 of 311 application names, so it was not kept.
- The native filename fallback, used without fd, stops after 8 seconds or 150,000 items.
- A folder listing shows the first 60 items and says so.

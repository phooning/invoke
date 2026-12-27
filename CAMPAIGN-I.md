# Campaign I: search correctness

`safari` now selects Safari, and `settings`, `system settings`, and `system preferences` select System Settings, from the first result shown. `SettingsPlaceholder.app` no longer appears as an application. All 18 expected queries lead with the right application, up from 12. Typing `safari` or `settings` and pressing Return in the running app opens the right one.

Baseline is `b657b99`. Measured on 2026-12-26, with the panel and desktop suites on 2026-12-27, on an Apple M5 Mac with 16 GB (Mac17,2), macOS 27.3.1 (26C91), Xcode 27.3 (27C47), Swift 6.4.4, optimized arm64 builds. The Mac was on battery, except on mains power for the first panel and desktop runs.

## Causes

| Report | Cause | Kind |
| --- | --- | --- |
| `safari` never shows Safari | macOS keeps Safari on a separate system volume and leaves a link in `/Applications` that carries the `hidden` flag. Discovery skipped hidden entries, so Safari was lost at the first stage. Its metadata, executable, and Launch Services entry are all normal. | Missing |
| `settings` shows `SettingsPlaceholder.app` first | Discovery scanned all of `/System/Library/CoreServices`. The placeholder is a different application (`com.apple.Settings`), and its name starts with the query. | Wrong candidate |
| `settings` shows folders before System Settings | System Settings matched only in the middle of its name. Any folder named exactly `Settings` ranks above that. It came 12th. | Badly ranked |
| `displays`, `privacy` | Nothing in Invoke knows about settings panes. | Campaign II |

Two more defects surfaced along the way:

- **A folder could be opened before the catalog had loaded.** In a fresh process, `safari` offered a `pnpm` cache folder 96 ms after typing and the catalog arrived at 144 ms. Return would have opened the folder. The baseline load test also failed once this way, with something other than Finder first for `finder`.
- **The catalog might never load.** Each folder change cancelled the running discovery. Under constant changes, as during a large install, the old logic produced no catalog at all in a test.

## What changed

**Discovery.** A hidden link counts only when it leads to an application of macOS, as Safari's does. Everything else that is hidden is skipped. In CoreServices, only Apple's own `Applications` folder is scanned, plus Finder. Spotlight's internal-file marker supports that line exactly: it is set on all 132 other bundles there and on none of the 12 in `Applications` or on Finder.

**Classification.** A bundle is left out if its metadata is unreadable, the executable it names is missing, or it declares `LSBackgroundOnly` without `LSUIElement`. OneDrive declares both and is a normal menu bar app, so `LSBackgroundOnly` alone would be the wrong rule. On this Mac the rules remove one item from the application folders, a URL handler with no interface.

**Names.** System Settings declares `Settings`, `Preferences`, and `System Preferences` in `CFBundleAlternateNames`. Invoke now reads that key, so there is no alias table to maintain. Thirteen other system apps on this Mac use it too, which is why `system profiler` now finds System Information.

**Ranking.** The existing tiers are unchanged, with two adjustments:

- A bundle identifier no longer counts as a name prefix. Before, `dev` selected Zed (`dev.zed.Zed`) above a folder named `dev`, and `us` selected Zoom.
- One swapped pair of letters, such as `safrai`, finds an application below every filename match, in a new last tier. Other spelling mistakes are not handled.

**Publication.** An ordinary query has no answer until applications are known. A catalog refresh ranks the same query again without a new generation, so a queued Return survives. The 150 ms deadline is unchanged. If applications have not loaded after three seconds, the panel says so instead of searching forever.

**Metadata.** Foundation's `Bundle` keeps the first metadata it reads until the process exits. An app updated in place kept its old name, and one seen halfway through an install would have stayed excluded. Metadata is now read fresh each time.

**Trash confirmation.** On macOS 27.3, AppKit no longer made Cancel the default button, so Return did nothing. Cancel is the default again. This is unrelated to search, but the interface suite failed on it at baseline.

**Reopening after a dialog.** A panel closed and reopened at once after a confirmation dialog no longer closes itself. This is an older focus defect that the interface suite exposed. See Tests.

## Before and after

Position of the expected application on this Mac. All other expected queries were first both before and after.

| Query | Before | After |
| --- | --- | --- |
| `safari`, `saf` | absent, folders first | 1 |
| `settings` | 12 | 1 |
| `system preferences` | no results | 1 |
| `system profiler` | no results | 1 |
| `displays`, `privacy` | files and folders | unchanged, Campaign II |

The full record is in [before](Qualification/campaign-i-before.jsonl) and [after](Qualification/campaign-i-after.jsonl). Files and third-party applications are not named.

**Discovery and ranking are measured separately.** All 33 independently listed macOS applications are discovered. Of the 178 `.app` entries in a plain listing of the application folders, none is overlooked and one is excluded with a reason. The older check, which takes its names from the catalog, still passes at 187 of 187 (304 of 304 before, when internal bundles were included).

## Tests

| Suite | Baseline | Now |
| --- | --- | --- |
| Core | 75 passed | 106 passed |
| Load | passed once, failed once | passed every time |
| Spotlight index | passed | passed |
| Live panel | 6 failures | 20 passed on the final code, in both runs |
| Release and Debug builds | not built | succeed |
| Desktop | not run | 11 passed in 4 of 5 runs of the final code, 10 in the other |
| Desktop soak, 60 s | not run | completed on the final code, 123 sessions and 1,177 edits |

No assertion that existed before this campaign was changed. Putting five of the original defects back one at a time made the new tests fail each time.

The live panel suite needs the keyboard focus, so using the Mac during a run makes it fail in varying places. Of five earlier runs after the Trash fix, one passed completely, and four failed while the Mac was in use. One of those crashed because a test helper asked an empty table for a row. The same crash was reproduced in isolation, and the helper was fixed. The next run, with the fixed helper and the Mac left alone, passed completely.

**After the closure review, two checks failed every time:** 3,000 rapid edits, and icon loading. The panel had closed itself, so both saw no rows. The cause was in how the panel hands focus back, not in search, and is now fixed:

- A confirmation dialog brings Invoke to the front. Closing the panel afterwards returns the front to the previous application. If the panel opens again before that arrives, it loses the keyboard and closes.
- Closing and reopening at once after a dialog did this in 8 of 8 tries after the closure review and 8 of 8 with `b657b99`, with Finder in front. With 100 ms between them it never happened. Without a dialog, 1,000 toggles never did it.
- The code from before the closure review fails the same way under the same conditions, three runs of three. Why the earlier run passed was not established.
- The focus change arrives 20 to 30 ms after Invoke asks for it. If the panel has been open for less than half a second and loses the keyboard to the very application Invoke was returning to, it now takes the keyboard back. Any other loss closes it as before.
- A new test reopens the panel after 0, 5, 20, and 50 ms, checks that typing works, and checks that a real focus loss still closes it. It fails on the old panel code. The suite passed with Finder in front and with a window application in front.

**One desktop failure is unexplained.** In the first run after this fix, one shortcut press did not show the panel within a second. Eight further runs, four with the fix and four without, all passed. In the failed run Finder came to the front in the middle of the timing check, which did not happen in the three passing runs that were compared. The fix acts only after Invoke itself has been in front, and the system log shows that it had not been.

## Closure review

Each point was tested against the code as it stood after the desktop runs. The new tests failed on that code first, except the last, which covers new behavior.

| Point | Finding | Kind |
| --- | --- | --- |
| Swapped letters ranked above weak filename matches | Both were in tier 6, and the swap cost less. Swaps now have tier 7. An application whose letters also fit in order keeps its better match. In the running app the ordinary file providers only return names that contain the query or start with it, so this could not yet be seen on screen. | Defect in `Ranking` |
| An old catalog could answer after a new one | The last answer was always the newest, but not every answer before it. If the main thread was busy, a ranking of the replaced catalog arrived after the new one was installed and was marked complete, so a queued Return could open "Safari Notes" when Safari was already known. | Defect, needs a refresh within milliseconds of Return |
| Files completing during a re-ranking | The same effect, when the Spotlight answer arrived between the new catalog and its ranking. | Defect, same window |
| Hidden links | Any hidden `.app` link was let through, including one that a person hid. | Policy narrowed |
| Blocked first discovery | See below. | Defensive improvement |

**Refresh order.** Query generations could not close the gap, because a refresh keeps the generation on purpose. Each catalog now has a revision, and a ranking of an older one is dropped. Removing either half of the fix makes its own test fail. The tests hold the main thread so that the messages arrive in the wrong order every time.

**Hidden links.** The rule looks at where the link leads, not at the protected flag that macOS sets on Safari's link. If another Mac lacked that flag, a rule based on it would lose Safari again. The cost is small: a person's hidden link to a macOS application that is already listed changes nothing, and its name is not searchable. The tests cover links to macOS applications, a person's links to their own application by three routes, dotted names, missing targets, a loop, a folder, and a plain file. One expectation written earlier in this campaign, that any hidden link counts, was replaced by this rule.

**Blocked first discovery.** Discovery waits on the file system, which cannot be interrupted, so a second attempt would block too. Offering files, or only the folders read so far, could put a folder or a lesser application where the right one belongs. Neither was done. After three seconds, one timer shows "Applications are still loading. Use f to search files." It offers no rows, so Return does nothing. Path, `f`, and `rg` searches work, and ordinary queries recover when discovery finishes. This was tested with a controlled provider, not with a real unresponsive server.

**Left alone.** CoreServices is still not scanned beyond Apple's `Applications` folder and Finder. Screen Saver, VoiceOver, Screen Time, and Software Update belong to the typed destinations of Campaign II. No memory work was done on the strength of one 38.9 MiB reading. Later soaks settled at 38.1 and 38.5 MiB.

**Cost.** Four alternating runs of the catalog and two of the load suite showed no slowdown against the code before the review: refresh p50 20.9 to 22.1 ms against 21.5 to 23.1 ms, and ranking p50 0.54 ms for both.

The live panel and desktop suites were run after these changes. The results are under Tests.

## Performance

Baseline and candidate ran alternately on the same Mac.

| Metric | Target | Baseline | Now | Samples |
| --- | ---: | ---: | ---: | --- |
| Query to application results, p50 | | 3.01 ms | 1.41 to 1.62 ms | 120 per run |
| Query to application results, p95 | 5 ms | 3.43 ms | 3.37 to 3.43 ms | 120 per run |
| Query to application results, p99 | | 3.51 ms | 3.48 to 3.92 ms | 120 per run |
| Ranking the installed apps, p50 / p95 | | 2.02 / 2.10 ms | 0.53 / 0.58 ms | 2,000 per run |
| First result for the expected queries, median | | 2.1 ms | 0.62 ms | 12 and 18 |
| First catalog load in a process, median (range) | | 94 ms (92 to 106) | 74 ms (73 to 79) | 8 |
| Catalog refresh, p50 | | 15.8 ms | 20.3 ms | 60 per run |
| Spotlight files, complete, p50 / p95 | | 368 / 525 ms | 376 / 535 ms | 84 |
| Memory after 600 queries, headless | | 10.5 MiB | 9.2 MiB | 1 |
| CPU during those queries, headless | | 10% | 5% | 3 cycles |
| CPU while idle, headless | | 0.0028% | 0.0027% | 48 s |
| Full app, idle CPU | 0.1% | 0.020% | 0.017% | 210 s, both at once |
| Full app, idle memory | 30 MiB | 21.1 MiB | 19.7 MiB | 210 s, both at once |
| Shortcut to panel on screen, p50 / p95 | 30 ms at p95 | not measured | 17.7 / 22.4 ms | 100 |
| Full app, memory after heavy use | 40 MiB | not measured | 38.1 to 38.9 MiB | three 60 s soaks |
| Full app, CPU during heavy use | | not measured | 27% to 29% | three 60 s soaks |
| Full app, CPU after heavy use | 0.1% | not measured | 0.014% to 0.018% | 16 s each |

- **The refresh is slower on purpose.** Fresh metadata costs about 14 ms. It runs in the background, and only after an application folder changes.
- **Idle CPU is higher than the 0.0011% recorded in Phase II for both builds.** Almost all of it came from one 30-second window that cost both the same. A separate 330-second run of the new build measured 0.030% and 19.8 MiB.
- **Refreshing the catalog does not grow memory.** It stayed level over 1,800 refreshes.
- The 95th percentile for query to results is limited by the test's 2 ms polling interval.
- The first baseline catalog load after a pause took up to 317 ms. System file caches were not controlled.
- **The desktop figures have no paired baseline.** The baseline build was not run through the desktop suite. For comparison, Phase II recorded a shortcut p95 of 28.1 ms and 35 to 38 MiB after heavy use.
- **Memory after heavy use is just above the Phase II range** and close to its limit, in all three runs. It was read about 16 seconds after the soak ended, so later settling was not observed.

## What has been verified

| Item | Status |
| --- | --- |
| Discovery, classification, names, ranking | Qualified on this Mac |
| Load order, refresh, queued Return | Tested with controlled providers. Safari and System Settings also checked with the real catalog and index |
| Safari's path and icon | Path matches Launch Services. The icon has no alias badge |
| Opening an application through a hidden link | Verified with a small test application |
| Opening System Settings from Invoke | Verified from closed: `settings`, then Return at once |
| Opening Safari from Invoke | Verified both ways, in separate runs. With Safari running, Invoke brought it to the front. With Safari closed by the operator, Invoke started it, and the system log shows the new process |
| Explicit path, filename, and content search | Tested. `SettingsPlaceholder.app` is still reachable by path |
| Development signing, login item, permissions | Not touched |

The installed copy in Applications was built on 2026-12-20, before this work. Every build carries version 1.0 (1), so its exact source revision cannot be told from the bundle. It was not running and was not changed.

To repeat the panel and desktop checks, leave the Mac alone for about three minutes and run these. They take the keyboard, use a separate copy of Invoke, and open Safari and System Settings, quitting them afterward if they were not already running.

```sh
Scripts/qualify.sh --interface
Scripts/qualify.sh --desktop
Scripts/qualify.sh --desktop --soak 60
```

## Known limits

- **Some CoreServices items can no longer be launched by name**, until Campaign II. They include Screen Saver, VoiceOver, Screen Time, Installer, Certificate Assistant, and Software Update. They remain reachable by path. An alias in `~/Applications` brings one back.
- While the catalog loads, ordinary queries show no files either. Path, `f`, and `rg` searches are unaffected. If an application folder, or a server that a link in one points to, stops responding before the first catalog has loaded, ordinary queries return nothing until it answers or Invoke restarts without it. The panel says so after three seconds. If it happens later, the last catalog stays in use and new applications are not noticed.
- A visible weak match can be opened by Return before Spotlight has finished, as before. Only a Return pressed before any rows appear waits for the providers.
- An app that changes its *localized* name in an update keeps the old one until Invoke restarts.

## Campaign II: settings destinations

System Settings can be opened at a pane with `x-apple.systempreferences:` followed by the pane's identifier. macOS 27.3.1 has 53 panes, stored as extensions in `/System/Library/ExtensionKit/Extensions`. Each has an identifier and a localized name, and 29 name a file of search terms. Displays is `com.apple.Displays-Settings.extension`, and Privacy & Security is `com.apple.settings.PrivacySecurity.extension`. No pane was opened during this work.

**Risks.** Apple documents neither the identifiers nor the metadata, and they have changed between releases. A pane can declare whether it accepts these links (`allowsXAppleSystemPreferencesURLScheme`). An unknown identifier is likely to open System Settings without the right pane, with no error to detect. Read the panes from the running system, never from a fixed list, and check that a pane exists before offering it.

**Smallest change that fits:**

| Part | Change |
| --- | --- |
| `SearchIntent` | None. Destinations belong to ordinary queries |
| `ResultKind` | Add `.setting`. A generic URL result would let any scheme through |
| `SearchResult` | Use the pane identifier as `identifier`, and build the link only when opening. `id` needs a case for it, so a pane is not confused with a file |
| Ranking | Exact pane names above exact filenames and below exact application names. Search terms no higher than a weak match |
| `SearchController` | Load panes with the application catalog and rank them in the same lane, so no provider arrives late |
| Early activation | Extend `precedesIndexedFiles` only for exact and prefix pane names |
| `Interaction` | None |
| `Palette` | Offer Open and Copy only. Use the System Settings icon |

Campaign I needed no preparation for this beyond `identifier` on a result.

## Next

1. Watch for the unexplained desktop failure described under Tests.
2. Campaign II, including Screen Saver, VoiceOver, Screen Time, and Software Update as typed destinations.

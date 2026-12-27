# Invoke qualification

The tables below are the original Phase II results from a normal desktop session. See [CAMPAIGN-I.md](CAMPAIGN-I.md) for qualification of the current revision and its open items, and [PHASE-II.1.md](PHASE-II.1.md) for signing.

Measured on 2026-12-19 on an Apple M5 Mac with 16 GB (Mac17,2), macOS 27.2.1 (26B131), Xcode 27.3, Swift 6.4.4, optimized arm64 builds, and two displays. Phase I was rebuilt and measured again on the same day, because its original figures came from a restricted session.

## Performance

| Metric | Target | Phase I, remeasured | Phase II | Samples |
| --- | ---: | ---: | ---: | --- |
| Query to application results, p95 | 5 ms | 3.510 ms | 3.228 ms (p50 2.887, p99 3.250) | 120 |
| Folder of 1,000 items, first rows, p95 | 20 ms | 0.196 ms | 0.509 ms | 90 |
| Folder of 1,000 items, final rows, p95 | none | 6.906 ms | 0.509 ms | 90 |
| Spotlight file search, repeated name, p95 | 100 ms | not measured | 74.7 ms (p50 63.8, max 419) | 65 |
| Spotlight file search, first use of a name | 100 ms | not measured | **p50 112 ms, max 458 ms** | 13 |
| Shortcut to panel on screen, p95 | 30 ms | 21.0 ms (p50 17.9) | 28.1 ms (p50 20.0, p99 29.1) | 100 |
| Full app idle CPU | 0.1% | not measured | 0.0011% | 330 s |
| Full app idle footprint, before use | 30 MiB | 20.9 MiB | 21.2 MiB | |
| Full app footprint, settled after heavy use | 40 MiB provisional in Phase II.1 | 57.7 MiB | 35 to 38 MiB | 25 to 40 s soaks |
| Exact application names ranked first | 100% | 294/294 | 294/294 | |
| Stale actionable results | 0 | 0 | 0 of 4,000 updates | |
| Unreaped search processes | 0 | 0 | 0 of 100 cancellations, 0 children after soak | |
| Panel collapses in 48 keystrokes | 0 | 34 | 0 | |
| Release bundle | none | 708 KiB | 936 KiB | |

How to read these:

- **Shortcut to panel** runs from posting the key event to the window server listing the panel as on screen. It does not prove that pixels reached the display. Phase II is about 2 ms slower at the median and 4 to 7 ms at p95 across three runs. The cause was not isolated.
- **Spotlight search** includes a 40 ms typing pause and a separate 120 ms gap between prefix and substring queries. The first observed lookup for each term was slower than its repeats. The test did not control Spotlight's cache state. Median full completion was about 355 ms.
- **Footprint** is physical footprint. Resident memory, which includes shared system pages, is about 76 MiB before use and 105 MiB after the soak.
- **Idle polling:** Invoke has no periodic timer. The remaining wakeups come from AppKit and the system.
- fd over 100,000 files took 64.3 ms at p95 (8 runs) and 70.3 ms for Phase I. Cancelling and reaping a subprocess took 25.6 ms at p95 in the final run and 22.2 ms for Phase I, with unchanged code. The median varied from 1 to 25 ms between runs.
- The headless soak averaged 4.98% CPU while active and 0.0005% idle, at 10.1 MiB.
- WindowServer cost was not measured separately.

## Test layers

| Layer | Command | Final result |
| --- | --- | --- |
| A and B: logic, providers, file operations | `Scripts/qualify.sh` | 69 passed |
| B: load | `Scripts/qualify.sh --stress` | 4 passed |
| B: real Spotlight index | `Scripts/qualify.sh --indexed` | 1 passed |
| B: catalog time and memory, one process per run | `Scripts/qualify.sh --catalog` | see [CAMPAIGN-I.md](CAMPAIGN-I.md) |
| C: live panel inside a test process | `Scripts/qualify.sh --interface` | 16 passed |
| D: Release app driven from outside | `Scripts/qualify.sh --desktop` | 10 passed |
| E: desktop soak | `Scripts/qualify.sh --desktop --soak 60` | 121 sessions, 1,150 edits |
| E: idle | `Scripts/qualify.sh --desktop --idle 310` | see above |
| E: headless soak | `Scripts/qualify.sh --soak` | completed |

The desktop commands build the app with the identifier `com.asynthetic.invoke.qualification` and Control–Shift–Space, so an installed copy and its settings are not used. They need an existing Accessibility grant for the terminal and stop without one. They take the keyboard, so leave the Mac alone while they run.

The file operation suite mounts a small temporary disk image and puts one uniquely named fixture in the Trash, which it then removes.

## Explaining a search result

```sh
Scripts/qualify.sh --explain settings
Scripts/qualify.sh --explain --application com.apple.Safari
Scripts/qualify.sh --explain --corpus
```

The first form shows every publication for a query, before and after the catalog loads, with what Return would open, provider counts, and the match, tier, cost, and location of each leading row. The second shows whether Launch Services knows an application, how it is classified, and what discovery did with it. The third prints one JSON object per expected query and names neither files nor third-party applications. All three run the production catalog, ranking, and controller. They print to the terminal only, and the first two include local paths. Quote a query that contains spaces.

`Tests/Corpus.swift` lists the expected applications and queries. Write new entries from what a person expects, not from what the catalog returns.

## Phase II.1 desktop checklist

Start with the separate qualification build from `Scripts/build.sh Release --qualification` and use **Control–Shift–Space**. For steps that require stable signing or login registration, build a development-signed qualification copy with the same project settings and an explicit qualification identifier:

```sh
xcodebuild -project invoke.xcodeproj -scheme invoke -destination 'platform=macOS' \
  -configuration Release -derivedDataPath "$PWD/.build/desktop-signed" \
  PRODUCT_BUNDLE_IDENTIFIER=com.asynthetic.invoke.qualification build
```

Run the checklist in a spare desktop session. Use an expendable same-volume fixture with a text file containing a unique word on line 3, a source folder, and a separate destination folder. Record the build number, identifier, app path, macOS version, and the observed outcome for each row.

| Check | Procedure and expected result |
| --- | --- |
| Sleep and wake | Run twice, once with Invoke hidden and once with results visible. Sleep via the Apple menu, wake and unlock, then press the shortcut twice. There should be one toggle per press. Reopen, type, and confirm Escape gives the keyboard back to the frontmost app. |
| Launch at Login | Quit other qualification copies. Open the signed qualification copy at a stable path, record the menu state, and enable the login item if needed. Check Login Items in System Settings and record any approval. Log out and back in. Confirm the same bundle path is running once, the shortcut works, and the menu state agrees with System Settings. Restore the original qualification login item state. |
| Real input method | Switch to Japanese Romaji or Pinyin and compose a word in Invoke. Use Space and arrows to move through candidates. The first Return must commit the composition without opening a result. After commit, check that Return and Escape operate at their normal interaction levels. Repeat with Escape during composition and restore the previous input source. |
| Editor and terminal | Find the fixture word with `rg` and invoke **Open in Editor**. Verify the actual file opens and the cursor lands on line 3 when Invoke hands off to the VS Code CLI. Test the configured/default editor path separately. Focus the fixture folder and use Command–T, then run `pwd` in the new tab or window and compare it with the fixture path. |
| Move | Select the fixture file and use Command–M. Confirm the shortcut leaves one chooser open. Cancel and verify both directories are unchanged. Repeat, pick the destination, and verify the source is gone, the destination bytes match, and subsequent focus and selection work. |
| Trash | Select a disposable file, switch to results focus with F6, and press Command–Delete. Confirm the file name and path, then press Return on the default Cancel action and verify the original remains. Repeat and explicitly choose **Move to Trash**. Verify Finder shows the item and Put Back restores it. |
| Display reconfiguration | With the palette open on the external display, disconnect it. The panel should remain fully visible on the remaining screen with the same query and usable keyboard focus. Reconnect and invoke on each display. Repeat after changing the display arrangement in System Settings. |
| Identity and permissions | Run `Scripts/qualify.sh --signing` and require both cross-checks to succeed. For the live replacement test, use two development-signed qualification builds at one fixed install path. Open revision 1 and explicitly try the same protected folder on both revisions. Record prompts and login state before and after replacing while quit. Treat any first prompt after switching from ad-hoc signing as a separate observation. |

The scripted AppKit checks also cover Move and Trash cancellation. Use `Scripts/qualify.sh --interface --compile-only` and `Scripts/qualify.sh --desktop --compile-only` to verify the drivers compile without opening windows. The full interface suite touches the clipboard and presents sheets. The full desktop suite posts a global shortcut and takes the keyboard.

## Resource sampling during ordinary use

```sh
Scripts/sample-resources.swift --app /Applications/invoke.app --interval 10 > .build/invoke-resources.csv
```

Set `--app` to the exact path of the running copy or omit it when only one production copy is running. Stop with Control–C or use `--samples` for a finite capture. The sampler uses Launch Services and reads process counters. It does not activate the app, install anything, or request debugger access. Its CSV contains UTC timestamps, production bundle identifier, PID, launch identity in Mach ticks, physical footprint and resident memory in bytes, CPU as a percentage of one core, and thread count. CPU is blank for the first sample of each process. Unavailable counters and periods with no unique match are explicit. No query, path, or input-event data is written.

Use the process identity to compare samples from the same launch. Compare an initial idle window with several settled periods after normal use. Targets are 30 MiB initially and a provisional 40 MiB after heavy use. The settling trend across repeated periods takes precedence over small differences in one measurement. Keep any stack or heap capture separate from passive sampling.

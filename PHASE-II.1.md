# Invoke Phase II.1

Deferred Return is qualified at the logic level. Stable Apple Development identity and live desktop behavior remain open. The current revision builds and verifies ad hoc. The original Phase II desktop measurements are in [QUALIFICATION.md](QUALIFICATION.md).

## Signing

Xcode and `Scripts/build.sh` use Apple Development signing for the team identified by the local provisioning profiles. The production identifier is `com.asynthetic.invoke`. Qualification builds use `com.asynthetic.invoke.qualification`. App Sandbox remains disabled and hardened runtime remains enabled. No installed app, preference, shortcut, login item, or TCC state was changed.

Xcode could read the team configuration but reported that it could not find a matching certificate with a private key. The keychain identity query returned zero usable identities, and a direct signing probe on a temporary copy found no Apple Development identity. The public certificate in the local profiles has a January 2027 expiration. That does not establish private-key access in this session. No Apple Development Release pair could be produced here.

`Scripts/qualify.sh --signing` builds two Release revisions, verifies that their hashes differ, checks signatures and entitlements, and evaluates each revision against both designated requirements. Both ad-hoc control revisions verified with hardened runtime and empty Release entitlements. Each rejected the other's hash-based requirement. The separate qualification Release verified under its own identifier. The ad-hoc Debug build matched the previous Debug signature behavior, with `get-task-allow` and no runtime flag on the executable. No app permission prompt was observed. A first protected-resource prompt after switching from ad-hoc signing remains possible. Live prompt retention and login behavior require verification in the signed copy. [Apple's code signing requirements technote](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)

## Interaction and review

A queued Return now has a monotonic deadline from the keypress and belongs to one query generation, launcher session, focus, and selection intent. A new interaction, selection attempt, or loss of keyboard focus invalidates it. An early provider batch can satisfy it only when its leading app result outranks every indexed file. The request can be consumed once, and repeated key events cannot extend its deadline. Double-click opens the clicked current row. File confirmation preparation also checks that its query and presentation are still current.

The repository has no commits or Phase I source ref. The release review covered the complete Phase II working tree against the staged Xcode template and compared runtime behavior with the recorded Phase II evidence. The desktop driver scopes fixture roots to its launched process. The AppKit suite distinguishes the simulated marked-text test from a real input method and adds cancellation checks for Move and Trash. The proposed first commit omits Xcode user data and generated build output.

## Memory

The initial idle target remains **30 MiB physical footprint**. The provisional settled target is **40 MiB**, with repeated settled measurements taking precedence over a single reading.

| Evidence | Observed physical footprint |
| --- | ---: |
| Original full Release app, before use | 21.2 MiB |
| Original full Release app, short soak | 48.3 MiB during activity, 37.7 MiB after settling in one run |
| Current headless catalog startup | 2.27 → 12.67 MiB |
| Current headless 600-query run, three settled measurements | 13.00 → 13.00 → 12.88 MiB |
| End of 48 seconds headless idle | 12.81 MiB |

- **Application-owned storage** includes the catalog, current result batches, and a thumbnail cache with a 160-entry budget. Provider lanes each hold one running and one replaceable pending job. The panel, field editor, and reusable cells remain reachable while the app is running.
- **System and allocator retention** is consistent with the startup catalog cost and the previous AppKit soak. Bundle localization and workspace artwork are framework-managed. The current run did not attribute bytes to individual framework caches. Localized name lookup remains in place. Phase II found that bypassing it changed 3 of 311 names.
- **Transient allocations** include ranking snapshots, provider batches, decoded records and icons. The earlier full-app sample fell from 48.3 to 37.7 MiB after activity settled. The current headless run delivered 549 batches with results and showed no sustained growth over the three cycles.
- **Leaks** were not measured conclusively. Even a disposable child-process probe could not obtain a task port for `leaks` in the managed session. The full app's working-set trend during ordinary use is still open. The sampler's no-app output and counter collection on a self-process probe were tested. An installed Invoke process was unavailable to sample.

## Performance investigation

| Area | Finding |
| --- | --- |
| Hotkey presentation | Phase II increased key-post-to-WindowServer visibility from 21.0 to 28.1 ms at p95, and from 17.9 to 20.0 ms at the median. That test includes event delivery, panel preparation, AppKit ordering and keyboard transfer, WindowServer visibility, and observer overhead. The current revision adds timed spans for preparation, ordering and focus. An instrumented desktop comparison is still needed to locate the regression. |
| Spotlight typing pause | **40 ms** is Invoke's debounce before queuing the metadata lane. The app lane doesn't wait for it. The substring query has a separate **120 ms** pause after the prefix query. Main-actor scheduling and an occupied metadata lane can add further delay. The signposts mark the debounce, queue, prefix batch and both query phases without logging search terms. |
| Cold metadata search | Historical first-observed lookup was 112.2 ms median over 13 hits, and repeated lookup was 63.8 ms median over 65. The historical max was 458 ms. The nominal pause is the same in both groups. The benchmark did not control Spotlight caches, and the current session returned no indexed files. Spotlight gathering and scheduling are external. Invoke controls the wait before dispatch, prefix-first query order, result caps, local ranking and its 400 ms post-execute gather budget. The cause of the first-use tail remains open. |
| Subprocess cancellation | In 100 streaming cancellations, spawn-to-request was 0.84 ms median and 1.23 ms p95. Request-to-reap was 0.11 ms median and 20.21 ms p95. The application uses a 20 ms pipe poll and a 120 ms TERM grace limit before KILL. Scheduling and when the child closes its pipes determine whether the worker waits another poll. All 100 leaders were reaped and the descriptor count was unchanged. |

No latency tuning was applied. To compare the hotkey path, run the desktop visibility benchmark with the same displays, power state and frontmost app for both revisions and capture the `Interaction` signposts in Instruments. To compare metadata, use the `Search` signposts and record first-observed and repeat lookups separately. Compare the application stages before attributing differences to the OS.

## Qualification outcome

| Suite | Result in this session |
| --- | --- |
| Core and regression | 72 passed. Native Trash was denied by macOS. Spotlight provider and cross-volume fixture were skipped because the index and disk image mount were unavailable. |
| Load and cancellation | 4 passed. App delivery p95 was 3.01 ms across 120 queries. |
| Real Spotlight index | No files returned in this managed session. Cold timing remains unverified for Phase II.1. |
| Headless soak | 600 queries completed with a level settled footprint. |
| AppKit interface and external desktop | Drivers compiled. Desktop preflight found no available main display and no Accessibility grant. No live UI tests or desktop soak ran. |
| Sleep/wake, Login Items, real IME, editor and terminal, Move and Trash sheets, display changes, live rebuild identity | Reproducible checklist in [QUALIFICATION.md](QUALIFICATION.md#phase-ii1-desktop-checklist). These scenarios were not executed in this session. |

The commit candidate and message were prepared locally. Committing and pushing remain subject to explicit authorization.

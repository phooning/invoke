# Invoke architecture

## Interaction and presentation

`Interaction` is a value type that owns the launcher's phase (hidden, browsing, actions, previewing, confirming), the keyboard focus, and whether Settings is open. Events go in and effects come out. `Palette` carries out the effects and makes no transition of its own. Each presentation has a session number, so late work from an earlier one is ignored.

One nonactivating panel lives as long as the process. It takes the keyboard while the previous application stays active, so ordinary use requests no activation and has none to undo. Invoke activates itself only for Quick Look, file dialogs, and Settings. Handing the front back afterwards takes a moment. A panel reopened in that time takes the keyboard back from the application Invoke was returning to, and closes on any other loss.

`ResultList` owns the rows, the selection, and whether the rows answer the current query. A new query keeps the old rows on screen but makes them unusable until its first answer. Rows are then rewritten in place. The table is never reloaded. A deliberate selection follows the item's identity. If that item leaves the results, nothing is selected, so Return cannot act on a substitute.

A deferred Return binds the search generation, presentation session, focus, and selection intent to a 150 ms monotonic deadline. The panel must still have the keyboard and the field must be outside input method composition. A provider publication can fulfill the request once. Exact and prefix app matches can lead while the index is still pending because they outrank every indexed filename. Other results must wait for the relevant providers to finish. The UI's dimming timer has no role in the deadline.

`PanelLayout` owns geometry. The top edge and width are fixed for a presentation. Height grows to at most eight rows, does not shrink while a query is edited, and returns to the search field alone when the query is empty.

`KeyCommand` maps a key, its modifiers, and the focus to a command. Anything it does not claim goes to the text editor. It claims nothing while an input method is composing.

## Search

The main-actor search controller owns query routing, provider status, and the current search generation. Each input change or dismissal advances the generation. A `Publication` carries `nil` results until its generation has an answer, which is distinct from an empty answer. Each worker owns one running job and one replaceable pending job. Workers check cancellation during enumeration, subprocess reads, and result publication.

Applications always answer first. Until the first catalog has loaded, an ordinary query has no answer, so a folder cannot be opened in place of an application that is not known yet. A later catalog refresh ranks the same query again within its generation, which keeps a queued Return and a deliberate selection valid. Each ranking names the catalog it used and is dropped if a newer one has been installed since. Until the new ranking arrives, the rows on screen stay but do not settle a queued Return. Changes that arrive while discovery runs cause one more run after it and never cancel it. If the first discovery has not finished after three seconds, a single timer replaces the endless wait with a notice that offers no rows.

Indexed files found for the previous query are kept if their names still contain the new one. The index lane waits 40 ms after typing, then asks Spotlight for name prefixes. A separate 120 ms pause follows the prefix query before the broader substring scan. Provider failures are typed as `ProviderIssue` and shown next to any results that did arrive.

App discovery reads bundle metadata under `/System/Applications`, `/System/Library/CoreServices/Applications`, `/Applications`, and `~/Applications`, resolves aliases, and deduplicates by bundle identifier. Finder's canonical location receives highest location priority. The rest of CoreServices holds agents and placeholders and is not scanned. Hidden items are skipped, except links that lead to an application under `/System`, not counting the data volume mounted there: macOS keeps Safari on a separate system volume and leaves a hidden link in `/Applications`. Such an application keeps the path of its link, and the name of a hidden link is not searchable.

A bundle is left out when it has no readable metadata, when the executable it names is missing, or when it declares `LSBackgroundOnly` without `LSUIElement`. Menu bar utilities stay. This affects only application results. Path, filename, and content searches still show every bundle. Metadata is read without `Bundle`, which caches the first answer for the life of the process and would hide an update or a finished install. Localized names still come from `Bundle`. FSEvents invalidates the catalog. If FSEvents cannot start, native vnode events cover direct changes to the application roots. The fallback does not observe all changes deep within an existing app folder.

Ranking uses ordered tiers for exact app names, app prefixes, exact filenames, strong fuzzy app matches, and weaker file matches. Exact display names outrank alternate names in the same tier. Alternate names are the ones a bundle declares in `CFBundleAlternateNames`, so System Settings answers to `settings` and `system preferences` without a table in Invoke. A bundle identifier matches in full or by a contiguous part and never counts as a name prefix. One swapped pair of neighbouring letters matches an application in a last tier of its own, below every filename match. Position, contiguity, token or CamelCase boundaries, and stable name and path tie-breakers determine order within a tier. Explicit file and content routes omit the app provider. When the Spotlight index yields no matches, an ordinary query falls back to a bounded, nonrecursive lookup.

## Files and processes

Native directory navigation reads names first and inspects only the rows it will show, so a folder is published once. It keeps the user's path for result actions. Recursive native filename search is bounded by an entry limit, elapsed time, and a fixed-size shortlist. Optional utilities use explicit argument arrays and a private process group. Both pipes are drained together, stdout records and stderr are bounded, and the process leader is reaped before the worker is released. A cancelled group receives TERM with a bounded grace period before KILL. Ripgrep uses JSON records and fd uses NUL-delimited output.

File changes run on a separate serial queue. Invoke records the identity of the item and its folder before asking for confirmation. It then opens the folder, checks both identities, and uses Darwin's exclusive rename relative to the open folder, so an existing destination is never overwritten and a replaced folder path cannot redirect the change. Darwin has no rename conditioned on the source's identity, so another process can still swap the item between the check and the rename. Invoke checks the moved item afterward and puts a wrong one back. Trash uses the path-based system API with the same check afterward. App Sandbox is disabled for selected filesystem roots, optional utilities, and file actions. System permissions and TCC still apply.

Signposts in the `Interaction` and `Search` categories mark the pipeline from shortcut to action. They carry no query text or paths. Diagnostics in the menu bar shows fixed-size in-memory counters.

Search retains one application catalog and the latest rows for each active provider. Each lane has one running job and one replaceable pending job. The palette retains one panel, reusable cells, and a thumbnail cache that prunes back to current rows when it reaches its 160-entry budget. The system frameworks can retain additional bundle localization, artwork, view, and allocator state.

Preferences use UserDefaults. There is no Invoke-owned index, runtime package dependency, telemetry, or periodic idle polling. HTTP and HTTPS results are handed to the browser only when opened. Shell execution, custom aliases, and usage-based ranking are deferred.

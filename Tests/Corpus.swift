import Foundation

// What a Mac user expects, written down before looking at the catalog. A catalog
// that misses an application cannot hide it from these lists.
enum HostCorpus {
    // The application that must lead ordinary results for a query.
    static let queries: [(query: String, identifier: String)] = [
        ("safari", "com.apple.Safari"), ("saf", "com.apple.Safari"), ("Safari", "com.apple.Safari"),
        ("settings", "com.apple.systempreferences"), ("system settings", "com.apple.systempreferences"),
        ("system preferences", "com.apple.systempreferences"),
        ("finder", "com.apple.finder"), ("terminal", "com.apple.Terminal"),
        ("activity monitor", "com.apple.ActivityMonitor"),
        ("calculator", "com.apple.calculator"), ("disk utility", "com.apple.DiskUtility"),
        ("textedit", "com.apple.TextEdit"), ("app store", "com.apple.AppStore"),
        ("keychain access", "com.apple.keychainaccess"), ("archive utility", "com.apple.archiveutility"),
        ("mission control", "com.apple.exposelauncher"), ("ical", "com.apple.iCal"),
        ("system profiler", "com.apple.SystemProfiler"),
    ]

    // Campaign II. Reported by the diagnostic tool and never counted as passing.
    static let deferred = ["displays", "privacy"]

    // Applications every supported macOS installation offers.
    static let applications = [
        "com.apple.Safari", "com.apple.systempreferences", "com.apple.finder", "com.apple.Terminal",
        "com.apple.ActivityMonitor", "com.apple.AppStore", "com.apple.calculator", "com.apple.iCal",
        "com.apple.AddressBook", "com.apple.mail", "com.apple.Maps", "com.apple.MobileSMS", "com.apple.Music",
        "com.apple.Notes", "com.apple.Photos", "com.apple.Preview", "com.apple.reminders", "com.apple.TextEdit",
        "com.apple.QuickTimePlayerX", "com.apple.FaceTime", "com.apple.DiskUtility", "com.apple.Console",
        "com.apple.SystemProfiler", "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.FontBook",
        "com.apple.Dictionary", "com.apple.exposelauncher", "com.apple.backup.launcher",
        "com.apple.keychainaccess", "com.apple.archiveutility", "com.apple.shortcuts", "com.apple.Passwords",
    ]

    // Present on disk as `.app` bundles, never something a person means to open.
    static let internals = ["com.apple.Settings", "com.apple.loginwindow", "com.apple.coreservices.uiagent", "com.apple.tips"]
}

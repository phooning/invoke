import Foundation
import Darwin

enum FileSearch {
    static let visitLimit = 150_000
    static let resultsLimit = 60

    static func expand(_ input: String, home: String = NSHomeDirectory()) -> String {
        if input == "~" { return home }
        if input.hasPrefix("~/") { return home + String(input.dropFirst()) }
        if input.hasPrefix("/") { return input }
        return home + "/" + input
    }

    struct Navigation {
        let directory: String
        let prefix: String
        let displayPrefix: String
    }

    static func navigation(_ input: String, home: String = NSHomeDirectory()) -> Navigation? {
        let path = expand(input, home: home)
        if input == "~" || input == "." || input == ".." || path.hasSuffix("/") || path.hasSuffix("/.") || path.hasSuffix("/..") {
            return Navigation(directory: path, prefix: "", displayPrefix: input.hasSuffix("/") ? input : input + "/")
        }
        guard let slash = path.lastIndex(of: "/") else { return nil }
        let directory = String(path[...slash])
        let prefix = String(path[path.index(after: slash)...])
        return Navigation(directory: directory, prefix: prefix, displayPrefix: String(input.dropLast(prefix.count)))
    }

    // The folder above a browsed path, in the form the user typed it, and the
    // name to select there. Symlinks and `..` follow the filesystem's answer.
    static func parent(of input: String, home: String = NSHomeDirectory()) -> (path: String, child: String)? {
        guard let location = navigation(input, home: home) else { return nil }
        var folder = location.directory
        if folder.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) {
            guard let resolved = realpath(folder, nil) else { return nil }
            defer { free(resolved) }
            folder = String(cString: resolved)
        }
        while folder.count > 1 && folder.hasSuffix("/") { folder.removeLast() }
        guard folder != "/", let slash = folder.lastIndex(of: "/") else { return nil }
        let child = String(folder[folder.index(after: slash)...])
        let above = String(folder[...slash])
        let abbreviated = input.hasPrefix("~") && above.hasPrefix(home + "/") ? "~" + above.dropFirst(home.count) : above
        return (abbreviated, child)
    }

    // One coherent listing. Names are read first and only the rows that will be
    // shown are inspected, so a large folder costs little more than a small one.
    static func direct(_ input: String, token: Cancellation, home: String = NSHomeDirectory()) -> ProviderOutput {
        guard let path = navigation(input, home: home) else { return ProviderOutput(issue: .notFound("Invalid path.")) }
        guard let stream = opendir(path.directory) else { return ProviderOutput(issue: issue(errno, path.displayPrefix)) }
        defer { closedir(stream) }
        let needle = Ranking.fold(path.prefix)
        let dots = path.prefix.hasPrefix(".")
        var names: [(folded: String, name: String)] = []
        var limited = false
        while let entry = readdir(stream) {
            if token.isCancelled { return ProviderOutput() }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(validating: $0.prefix(length), as: UTF8.self) }
            guard let name, name != ".", name != "..", dots || !name.hasPrefix(".") else { continue }
            let folded = Ranking.fold(name)
            guard needle.isEmpty || dots && needle == "." || folded.hasPrefix(needle) else { continue }
            names.append((folded, name))
            if names.count >= visitLimit { limited = true; break }
        }
        names.sort { ($0.folded, $0.name) < ($1.folded, $1.name) }
        let root = URL(fileURLWithPath: path.directory, isDirectory: true)
        var results: [SearchResult] = []
        for (_, name) in names {
            if token.isCancelled { return ProviderOutput() }
            if results.count == resultsLimit { limited = true; break }
            let url = root.appendingPathComponent(name, isDirectory: false)
            var information = stat()
            // An entry can disappear between the listing and this check.
            guard lstat(url.path, &information) == 0 else { continue }
            // Items hidden by a flag, such as ~/Library, appear once part of the name is typed.
            if path.prefix.isEmpty && information.st_flags & UInt32(UF_HIDDEN) != 0 { continue }
            var target = information
            if information.st_mode & S_IFMT == S_IFLNK, stat(url.path, &target) != 0 { target = information }
            results.append(.item(url, directory: target.st_mode & S_IFMT == S_IFDIR, displayPath: path.displayPrefix + name))
        }
        return ProviderOutput(results: results, issue: limited ? .bounded("Showing the first \(results.count) items. Type more of the name to narrow.") : nil)
    }

    static func issue(_ code: Int32, _ path: String) -> ProviderIssue {
        switch code {
        case EACCES, EPERM: .permission("No permission to read \(path)")
        case ENOENT: .notFound("\(path) does not exist.")
        case ENOTDIR: .notFound("\(path) is not a folder.")
        default: .failed("Cannot read \(path): \(String(cString: strerror(code)))")
        }
    }

    static func recursive(_ pattern: String, roots: [URL], all: Bool, excludes: [String] = [], token: Cancellation,
                          first: ([SearchResult]) -> Void = { _ in }) -> ProviderOutput {
        enumerate(roots: roots, term: pattern, all: all, excludes: excludes, token: token, first: first)
    }

    static func isGlob(_ text: String) -> Bool {
        text.contains { "*?[".contains($0) }
    }

    private static func enumerate(roots: [URL], term: String, all: Bool, excludes: [String],
                                  token: Cancellation, first: ([SearchResult]) -> Void) -> ProviderOutput {
        let manager = FileManager.default
        let glob = isGlob(term)
        let needle = Ranking.fold(term)
        var options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !all { options.insert(.skipsHiddenFiles) }
        var trouble: ProviderIssue?
        var results: [SearchResult] = []
        var visited = 0
        var emitted = false
        let deadline = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]

        func trim(_ items: [SearchResult]) -> [SearchResult] {
            glob ? Ranking.ordered(items, limit: resultsLimit) : Ranking.ranked(items, for: term, limit: resultsLimit)
        }

        search: for root in roots {
            let target = root.resolvingSymlinksInPath()
            guard let entries = manager.enumerator(at: target, includingPropertiesForKeys: Array(keys), options: options,
                                                   errorHandler: { url, error in
                                                       // Entries below the root may vanish during a scan.
                                                       let missing = (error as? CocoaError)?.code == .fileReadNoSuchFile
                                                       if missing && url.path != target.path { return true }
                                                       if trouble == nil {
                                                           trouble = (error as? CocoaError)?.code == .fileReadNoPermission
                                                               ? .permission("Some folders could not be read.")
                                                               : .failed(error.localizedDescription)
                                                       }
                                                       return true
                                                   }) else {
                trouble = .failed("Cannot read \(root.path).")
                continue
            }
            for case let entry as URL in entries {
                if token.isCancelled { return ProviderOutput() }
                if visited >= visitLimit || DispatchTime.now().uptimeNanoseconds >= deadline {
                    trouble = .bounded("Search stopped at its scan limit. Narrow the search path.")
                    break search
                }
                visited += 1
                let name = entry.lastPathComponent
                if !all && excludes.contains(where: { fnmatch($0, name, 0) == 0 }) {
                    if entry.hasDirectoryPath { entries.skipDescendants() }
                    continue
                }
                let foldedName = Ranking.fold(name)
                guard term.isEmpty || (glob ? fnmatch(needle, foldedName, 0) == 0 : foldedName.contains(needle)) else { continue }
                let values = try? entry.resourceValues(forKeys: keys)
                var directory = values?.isDirectory == true
                if values?.isSymbolicLink == true {
                    var targetIsDirectory = ObjCBool(false)
                    directory = manager.fileExists(atPath: entry.path, isDirectory: &targetIsDirectory) && targetIsDirectory.boolValue
                }
                results.append(.item(entry, directory: directory))
                if !emitted && results.count >= 12 {
                    emitted = true
                    first(trim(results))
                }
                if results.count >= 256 { results = trim(results) }
            }
        }
        return ProviderOutput(results: trim(results), issue: trouble)
    }
}

enum FileActions {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t

        fileprivate init(_ information: stat) {
            device = information.st_dev
            inode = information.st_ino
            type = information.st_mode & S_IFMT
        }
    }

    // The entry the user confirmed and the folder that held it at that moment.
    struct Target: Equatable, Sendable {
        let url: URL
        let item: Identity
        let folder: Identity
    }

    enum Problem: LocalizedError, Equatable {
        case changed, invalidName, exists(String), crossVolume, unsupported, misplaced(String), system(Int32)

        var errorDescription: String? {
            switch self {
            case .changed: "The selected item changed. Nothing was modified. Search again."
            case .invalidName: "That name is not valid."
            case .exists(let name): "\(name) already exists there. Nothing was modified."
            case .crossVolume: "The destination is on another volume. Use Finder to copy it. Nothing was modified."
            case .unsupported: "This volume cannot guarantee that existing files are kept. Use Finder. Nothing was modified."
            case .misplaced(let path): "Another process replaced the item during the operation. The replacement is now at \(path)."
            case .system(let code): "\(String(cString: strerror(code))). Nothing was modified."
            }
        }
    }

    // An open folder. Names are resolved inside it even if its path is replaced.
    private final class Folder {
        let descriptor: Int32
        let path: String

        init(_ path: String) throws {
            self.path = path
            descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if descriptor < 0 { throw Problem.system(errno) }
        }
        deinit { if descriptor >= 0 { close(descriptor) } }

        func identity() throws -> Identity {
            var information = stat()
            guard fstat(descriptor, &information) == 0 else { throw Problem.system(errno) }
            return Identity(information)
        }

        // Describes the entry itself. A symlink is never followed.
        func identity(of name: String) throws -> Identity {
            var information = stat()
            guard fstatat(descriptor, name, &information, AT_SYMLINK_NOFOLLOW) == 0 else { throw Problem.system(errno) }
            return Identity(information)
        }

        // RENAME_EXCL makes the kernel refuse an existing destination atomically.
        func rename(_ name: String, to destination: Folder, _ newName: String) -> Int32 {
            renameatx_np(descriptor, name, destination.descriptor, newName, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }
    }

    static func target(_ url: URL) throws -> Target {
        let folder = try Folder(url.deletingLastPathComponent().path)
        return Target(url: url, item: try folder.identity(of: url.lastPathComponent), folder: try folder.identity())
    }

    static func rename(_ target: Target, to name: String, interleave: () throws -> Void = {}) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else { throw Problem.invalidName }
        let folder = try confirmed(target)
        try relocate(target, from: folder, to: folder, name: name, interleave: interleave)
    }

    static func move(_ target: Target, into folder: URL, interleave: () throws -> Void = {}) throws {
        let source = try confirmed(target)
        try relocate(target, from: source, to: Folder(folder.path), name: target.url.lastPathComponent, interleave: interleave)
    }

    private static func confirmed(_ target: Target) throws -> Folder {
        let folder = try Folder(target.url.deletingLastPathComponent().path)
        guard try folder.identity() == target.folder, (try? folder.identity(of: target.url.lastPathComponent)) == target.item else {
            throw Problem.changed
        }
        return folder
    }

    // Darwin has no rename conditioned on the source inode, so another process can
    // still swap the entry after the check. The moved entry is therefore verified,
    // and a wrong one is put back. `interleave` lets tests act inside that window.
    private static func relocate(_ target: Target, from source: Folder, to destination: Folder, name: String,
                                 interleave: () throws -> Void) throws {
        let original = target.url.lastPathComponent
        if try source.identity() == destination.identity(), original.utf8.elementsEqual(name.utf8) { return }
        try interleave()
        switch source.rename(original, to: destination, name) {
        case 0: break
        case EEXIST: throw Problem.exists(name)
        case EXDEV: throw Problem.crossVolume
        case ENOTSUP: throw Problem.unsupported
        case ENOENT: throw Problem.changed
        case let code: throw Problem.system(code)
        }
        guard let moved = try? destination.identity(of: name), moved != target.item else { return }
        if destination.rename(name, to: source, original) == 0 { throw Problem.changed }
        throw Problem.misplaced(destination.path + "/" + name)
    }

    static func trash(_ target: Target, interleave: () throws -> Void = {}) throws {
        let folder = try confirmed(target)
        try interleave()
        var location: NSURL?
        // The system API is path based. It fails, rather than deleting, where no Trash exists.
        try FileManager.default.trashItem(at: target.url, resultingItemURL: &location)
        // macOS lets an app address its own trashed item but not open the Trash folder.
        var moved = stat()
        guard let placed = location as URL?, lstat(placed.path, &moved) == 0,
              moved.st_dev == target.item.device, Identity(moved) != target.item else { return }
        if renameatx_np(AT_FDCWD, placed.path, folder.descriptor, target.url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 {
            throw Problem.changed
        }
        throw Problem.misplaced(placed.path)
    }
}

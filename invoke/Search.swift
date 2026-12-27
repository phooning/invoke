import Foundation
import Darwin

enum SearchIntent: Equatable, Sendable {
    case empty, invalid(String)
    case launcher(String), path(String)
    case filenames(String, all: Bool), contents(String, regex: Bool)
    case usage(String), url(URL), arithmetic(String)

    static func parse(_ input: String) -> Self {
        guard input.utf8.count <= 4_096, !input.contains("\0") else {
            return .invalid("Query exceeds 4,096 bytes or contains a NUL character.")
        }
        let leading = String(input.drop(while: { $0.isWhitespace }))
        // Trailing spaces can be part of a filesystem name.
        if leading.hasPrefix("/") || leading == "~" || leading.hasPrefix("~/")
            || leading == "." || leading == ".." || leading.hasPrefix("./") || leading.hasPrefix("../") {
            return .path(leading)
        }
        let text = leading.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        for (prefix, mode) in [
            ("f! ", 0), ("f ", 1), ("rg/ ", 2), ("rg ", 3), ("du ", 4), ("= ", 5)
        ] where leading.hasPrefix(prefix) {
            let argument = String(leading.dropFirst(prefix.count))
            guard !argument.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalid("Enter a search term or path.")
            }
            switch mode {
            case 0: return .filenames(argument, all: true)
            case 1: return .filenames(argument, all: false)
            case 2: return .contents(argument, regex: true)
            case 3: return .contents(argument, regex: false)
            case 4: return .usage(argument)
            default: return .arithmetic(argument)
            }
        }
        if let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           let host = url.host, !host.isEmpty, !text.contains(where: \.isWhitespace) {
            return .url(url)
        }
        if text.contains(where: { "+-*/".contains($0) }),
           text.utf8.allSatisfy({ (48...57).contains($0) || " +-*/().\t".utf8.contains($0) }) {
            return .arithmetic(text)
        }
        return .launcher(text)
    }
}

enum ResultKind: Sendable {
    case application, directory, file, match, storage, url, calculation
}

struct SearchResult: Sendable, Equatable {
    let name: String
    let detail: String
    let kind: ResultKind
    let url: URL?
    var preview: String? = nil // Matched text, shown instead of the path.
    var badge: String? = nil   // Short trailing value such as a size or folder.
    var line: Int? = nil
    var names: [String] = []
    var identifier: String? = nil // Bundle identifier. Findable, but not a name.
    var locationPriority = 0

    var id: String {
        guard let url else { return "value:\(detail)" }
        // String equality folds canonical Unicode equivalents. A filesystem
        // can contain both spellings, so use the actual UTF-8 path as identity.
        let location = url.isFileURL ? Data(url.path.utf8).base64EncodedString() : url.absoluteString
        return "\(location)#\(line ?? 0)"
    }

    static func item(_ url: URL, directory: Bool, displayPath: String? = nil) -> Self {
        Self(name: url.lastPathComponent, detail: displayPath ?? url.path,
             kind: directory ? .directory : .file, url: url)
    }
}

enum Ranking {
    private static let searchLocale = Locale(identifier: "en_US_POSIX")

    static func fold(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 128 }) { return text.lowercased() }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: searchLocale).precomposedStringWithCanonicalMapping
    }

    // Exact and prefix app names outrank every possible indexed filename.
    static func precedesIndexedFiles(_ result: SearchResult, for text: String) -> Bool {
        guard result.kind == .application else { return false }
        let needle = fold(text)
        return ([result.name] + result.names).contains { fold($0).hasPrefix(needle) }
    }

    static func ranked(_ results: [SearchResult], for text: String, limit: Int = 60) -> [SearchResult] {
        let needle = fold(text)
        guard !needle.isEmpty else { return [] }
        let ranked = results.compactMap { result -> (SearchResult, Rank)? in
            guard let best = match(result, needle: needle) else { return nil }
            return (result, Rank(tier: best.tier, cost: best.cost,
                                 location: result.locationPriority, name: fold(result.name), id: result.id))
        }.sorted { $0.1 < $1.1 }
        return unique(ranked.map(\.0), limit: limit)
    }

    // The match that places a result, for the diagnostic tool. `ranked` uses the same one.
    static func explain(_ result: SearchResult, for text: String) -> (name: String, tier: Int, cost: Int)? {
        match(result, needle: fold(text)).map { (names(result)[$0.field], $0.tier, $0.cost) }
    }

    private static func names(_ result: SearchResult) -> [String] {
        [result.name] + result.names.filter { $0 != result.name } + (result.identifier.map { [$0] } ?? [])
    }

    private static func match(_ result: SearchResult, needle: String) -> Match? {
        let names = names(result)
        return names.enumerated().compactMap { index, name in
            let technical = result.identifier != nil && index == names.count - 1
            return (technical ? score(identifier: name, needle: needle) : score(name, needle: needle, kind: result.kind)).map {
                Match(tier: $0.tier, cost: $0.cost + (index == 0 ? 0 : 1), field: index)
            }
        }.min()
    }

    // A person can type an identifier or part of one. Its beginning is not the beginning of a
    // name ("dev" for dev.zed.Zed), and letters scattered through it mean nothing.
    private static func score(identifier: String, needle: String) -> Match? {
        let identifier = fold(identifier)
        if identifier == needle { return Match(tier: 0, cost: 0) }
        return position(of: needle, in: identifier).map { Match(tier: 3, cost: $0) }
    }

    private static func position(of needle: String, in name: String) -> Int? {
        guard let range = name.range(of: needle) else { return nil }
        let boundary = range.lowerBound == name.startIndex || !name[name.index(before: range.lowerBound)].isLetter
        return (boundary ? 0 : 20) + name.distance(from: name.startIndex, to: range.lowerBound)
    }

    private struct Rank: Comparable {
        let tier: Int
        let cost: Int
        let location: Int
        let name: String
        let id: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.tier, lhs.cost, lhs.location, lhs.name, lhs.id) < (rhs.tier, rhs.cost, rhs.location, rhs.name, rhs.id)
        }
    }

    private struct Match: Comparable {
        let tier: Int
        let cost: Int
        var field = 0 // Position in `names`.

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.tier, lhs.cost, lhs.field) < (rhs.tier, rhs.cost, rhs.field)
        }
    }

    private static func score(_ original: String, needle: String, kind: ResultKind) -> Match? {
        let name = fold(original)
        let app = kind == .application
        if name == needle { return Match(tier: app ? 0 : 2, cost: 0) }
        if name.hasPrefix(needle) {
            return Match(tier: app ? 1 : 4, cost: name.utf8.count - needle.utf8.count)
        }
        if let cost = position(of: needle, in: name) { return Match(tier: app ? 3 : 5, cost: cost) }
        guard needle.count <= 32, name.utf8.count <= 512 else { return nil }
        var initials = ""
        var last: Character?
        for character in original {
            if character.isLetter || character.isNumber {
                if last == nil || last?.isLetter == false || (last?.isLowercase == true && character.isUppercase) {
                    initials.append(character)
                }
            }
            last = character
        }
        if initials.count > 1, fold(initials).hasPrefix(needle) {
            return Match(tier: app ? 3 : 5, cost: 30)
        }
        if let match = scattered(name, needle: needle, app: app) { return match }
        // A tier of its own, below every filename match, so a typo only decides when nothing fits as typed.
        return app && transposed(name, needle) ? Match(tier: 7, cost: 0) : nil
    }

    // Every letter in order, with gaps.
    private static func scattered(_ name: String, needle: String, app: Bool) -> Match? {
        var pending = needle[...]
        var position = 0
        var start: Int?
        for character in name {
            if pending.first == character {
                if start == nil { start = position }
                pending.removeFirst()
                if pending.isEmpty, let start {
                    let gaps = position - start + 1 - needle.count
                    guard gaps <= max(4, needle.count * 2) else { return nil }
                    return Match(tier: app && gaps <= 3 ? 3 : 6, cost: 50 + start * 2 + gaps * 4)
                }
            }
            position += 1
        }
        return nil
    }

    // One pair of neighbouring letters typed in the wrong order, as in "safrai".
    private static func transposed(_ name: String, _ needle: String) -> Bool {
        guard needle.utf8.count >= 4 else { return false }
        var typed = needle.utf8.makeIterator(), actual = name.utf8.makeIterator()
        var swapped = false
        while let letter = typed.next() {
            guard let expected = actual.next() else { return false }
            if letter == expected { continue }
            guard !swapped, typed.next() == expected, actual.next() == letter else { return false }
            swapped = true
        }
        return swapped
    }

    static func ordered(_ results: [SearchResult], limit: Int = 60) -> [SearchResult] {
        let ordered = results.map { ($0, fold($0.name), $0.id) }.sorted {
            ($0.1, $0.0.detail, $0.0.line ?? 0, $0.2) < ($1.1, $1.0.detail, $1.0.line ?? 0, $1.2)
        }
        return unique(ordered.map(\.0), limit: limit)
    }

    private static func unique(_ results: [SearchResult], limit: Int) -> [SearchResult] {
        guard limit > 0 else { return [] }
        var output: [SearchResult] = []
        var seen = Set<String>()
        for result in results where seen.insert(result.id).inserted {
            output.append(result)
            if output.count == limit { break }
        }
        return output
    }
}

final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

// One running operation and one replaceable pending operation per lane.
final class LatestWork: @unchecked Sendable {
    typealias Job = @Sendable (Cancellation) -> Void
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending: Job?
    private var current: Cancellation?
    private var draining = false

    init(_ label: String) {
        queue = DispatchQueue(label: "com.asynthetic.invoke.\(label)", qos: .userInitiated)
    }

    func submit(_ operation: @escaping Job) {
        let start = lock.withLock {
            current?.cancel()
            pending = operation
            if draining { return false }
            draining = true
            return true
        }
        if start { queue.async { self.drain() } }
    }

    func cancel() {
        lock.withLock {
            pending = nil
            current?.cancel()
        }
    }

    private func drain() {
        while true {
            let next: (Job, Cancellation)? = lock.withLock {
                guard let work = pending else {
                    current = nil
                    draining = false
                    return nil
                }
                let token = Cancellation()
                current = token
                pending = nil
                return (work, token)
            }
            guard let (work, token) = next else { return }
            autoreleasepool { work(token) }
        }
    }
}

// Only the owner of the presentation state can advance or accept a generation.
struct SearchGeneration {
    private(set) var value: UInt64 = 0
    mutating func advance() -> UInt64 {
        value &+= 1
        return value
    }
    func accepts(_ candidate: UInt64) -> Bool { value == candidate }
}

// Why a provider could not give a complete answer. Results that did arrive are
// still shown next to the issue.
enum ProviderIssue: Equatable, Sendable {
    case unavailable(String), missingTool(String), permission(String), notFound(String)
    case invalidPattern(String), bounded(String), timeout, failed(String)

    var message: String {
        switch self {
        case .unavailable(let text), .permission(let text), .notFound(let text), .bounded(let text), .failed(let text): text
        case .missingTool(let name): "\(name) is not installed. Install it or set its path in Settings."
        case .invalidPattern(let text): "Invalid pattern: \(text)"
        case .timeout: "Search timed out. Narrow the search path."
        }
    }
}

struct ProviderOutput: Sendable {
    var results: [SearchResult] = []
    var issue: ProviderIssue? = nil
    var message: String? { issue?.message }
}

enum SearchState: Equatable, Sendable {
    case idle               // No query.
    case hint(String)       // The query needs more input or a key press.
    case searching          // Nothing to show yet and a provider is still running.
    case matches
    case noMatches
    case issue(ProviderIssue)
}

struct Publication: Equatable, Sendable {
    enum Activation: Equatable, Sendable { case pending, firstResult, complete }

    let generation: UInt64
    // Nil until this generation has an answer. An empty array is an answer.
    let results: [SearchResult]?
    let state: SearchState
    // A queued Return can use these rows without depending on provider order.
    let activation: Activation
}

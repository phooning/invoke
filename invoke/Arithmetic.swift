import Foundation

struct Arithmetic {
    private let input: [UInt8]
    private var cursor = 0
    private let limit = 32

    static func evaluate(_ expression: String) -> Double? {
        guard expression.utf8.count <= 512 else { return nil }
        var parser = Self(input: Array(expression.utf8))
        guard let result = parser.expression(depth: 0), parser.nextToken() == nil, result.isFinite else { return nil }
        return result
    }

    private mutating func expression(depth: Int) -> Double? {
        guard var total = product(depth: depth) else { return nil }
        while let operation = nextToken(), operation == 43 || operation == 45 {
            cursor += 1
            guard let number = product(depth: depth) else { return nil }
            total = operation == 43 ? total + number : total - number
        }
        return total
    }

    private mutating func product(depth: Int) -> Double? {
        guard var total = value(depth: depth) else { return nil }
        while let operation = nextToken(), operation == 42 || operation == 47 {
            cursor += 1
            guard let number = value(depth: depth), operation != 47 || number != 0 else { return nil }
            total = operation == 42 ? total * number : total / number
        }
        return total
    }

    private mutating func value(depth: Int) -> Double? {
        guard depth < limit else { return nil }
        if consume(45) { return value(depth: depth + 1).map { -$0 } }
        if consume(43) { return value(depth: depth + 1) }
        if consume(40) {
            guard let enclosed = expression(depth: depth + 1), consume(41) else { return nil }
            return enclosed
        }
        _ = nextToken()
        let start = cursor
        while let character = peek, (48...57).contains(character) || character == 46 { cursor += 1 }
        guard cursor > start else { return nil }
        return Double(String(decoding: input[start..<cursor], as: UTF8.self))
    }

    private var peek: UInt8? { cursor < input.count ? input[cursor] : nil }
    private mutating func nextToken() -> UInt8? {
        while peek == 32 || peek == 9 { cursor += 1 }
        return peek
    }

    private mutating func consume(_ token: UInt8) -> Bool {
        guard nextToken() == token else { return false }
        cursor += 1
        return true
    }
}

import Foundation
import os

struct CalculatorEvaluation {
    let expression: String
    let result: String
    let copyValue: String
    var note: String? = nil

    var subtitle: String { [expression, note].compactMap { $0 }.joined(separator: " · ") }
}

struct CurrencyRequest {
    let amount: Double
    let base: String
    let quote: String?
}

struct FrankfurterRate: Decodable {
    let quote: String
    let rate: Double
    let date: String?
}

final class CalculatorHistoryStore: Sendable {
    static let shared = CalculatorHistoryStore()

    struct Entry: Equatable {
        let expression: String
        let result: String
    }

    private let localState: LocalStateStore
    private let limit = 10

    init(localState: LocalStateStore = .shared) { self.localState = localState }

    var entries: [Entry] {
        localState.get(\.calculatorHistory).compactMap { pair in
            guard pair.count == 2 else { return nil }
            return Entry(expression: pair[0], result: pair[1])
        }
    }

    func record(expression: String, result: String) {
        guard result.isEmpty == false else { return }
        localState.update { state in
            let entry = [expression, result]
            var raw = state.calculatorHistory.filter { $0 != entry }
            raw.insert(entry, at: 0)
            state.calculatorHistory = Array(raw.prefix(limit))
        }
    }
}

final class CurrencyRateCache: Sendable {
    static let shared = CurrencyRateCache()

    private struct Entry {
        let createdAt: Date
        let rates: [FrankfurterRate]
    }

    private let entries = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])
    private let lifetime: TimeInterval = 5 * 60

    func value(for key: String) -> [FrankfurterRate]? {
        entries.withLock { entries in
            guard let entry = entries[key] else { return nil }
            guard Date().timeIntervalSince(entry.createdAt) < lifetime else {
                entries[key] = nil
                return nil
            }
            return entry.rates
        }
    }

    func store(_ rates: [FrankfurterRate], for key: String) {
        entries.withLock { $0[key] = Entry(createdAt: Date(), rates: rates) }
    }
}

struct CalculatorParser {
    enum ParseError: Error {
        case expectedNumber
        case expectedClosingParenthesis
        case expectedFunctionArguments
        case unknownIdentifier(String)
        case wrongArgumentCount(String)
        case trailingInput
        case divisionByZero
        case invalidFactorial
        case expressionTooDeep
    }

    private static let maxDepth = 128
    private static let powersOfTen: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15
    ]

    private let bytes: [UInt8]
    private let variables: [String: Double]
    private var index = 0
    private var depth = 0
    private var lastWasPercent = false
    private var termIsPercent = false

    init(expression: String, variables: [String: Double] = [:]) {
        self.bytes = Array(expression.utf8)
        self.variables = variables
    }

    static func isKnownIdentifier(_ identifier: String) -> Bool {
        knownConstants.contains(identifier) || knownFunctions.contains(identifier)
    }

    mutating func parse() throws -> Double {
        let value = try parseExpression()
        skipSpaces()
        guard isAtEnd else { throw ParseError.trailingInput }
        return value
    }

    private mutating func parseExpression() throws -> Double {
        depth += 1
        defer { depth -= 1 }
        guard depth <= Self.maxDepth else { throw ParseError.expressionTooDeep }

        var value = try parseTerm()
        while true {
            skipSpaces()
            if consumeByte(0x2B) { // '+'
                let term = try parseTerm()
                value += termIsPercent ? value * term : term
            } else if consumeByte(0x2D) { // '-'
                let term = try parseTerm()
                value -= termIsPercent ? value * term : term
            } else {
                return value
            }
        }
    }

    private mutating func parseTerm() throws -> Double {
        var value = try parseUnary()
        var isPercent = lastWasPercent
        while true {
            skipSpaces()
            if consumeByte(0x2A) { // '*'
                value *= try parseUnary()
            } else if consumeByte(0x2F) { // '/'
                let divisor = try parseUnary()
                guard divisor != 0 else { throw ParseError.divisionByZero }
                value /= divisor
            } else if consumeByte(0x25) { // '%'
                let divisor = try parseUnary()
                guard divisor != 0 else { throw ParseError.divisionByZero }
                value = value.truncatingRemainder(dividingBy: divisor)
            } else if canStartImplicitFactor {
                value *= try parseUnary()
            } else {
                termIsPercent = isPercent
                return value
            }
            isPercent = false
        }
    }

    private mutating func parseUnary() throws -> Double {
        skipSpaces()
        if consumeByte(0x2B) { // '+'
            depth += 1
            defer { depth -= 1 }
            guard depth <= Self.maxDepth else { throw ParseError.expressionTooDeep }
            return try parseUnary()
        }
        if consumeByte(0x2D) { // '-'
            depth += 1
            defer { depth -= 1 }
            guard depth <= Self.maxDepth else { throw ParseError.expressionTooDeep }
            return -(try parseUnary())
        }
        return try parsePower()
    }

    private mutating func parsePower() throws -> Double {
        var value = try parseRadical()
        skipSpaces()
        if consumeByte(0x5E) { // '^'
            value = pow(value, try parseUnary())
            lastWasPercent = false
        }
        return value
    }

    private mutating func parseRadical() throws -> Double {
        skipSpaces()
        if consumeRadical() {
            depth += 1
            defer { depth -= 1 }
            guard depth <= Self.maxDepth else { throw ParseError.expressionTooDeep }
            let value = sqrt(try parseRadical())
            lastWasPercent = false
            return value
        }
        return try parsePostfix()
    }

    private mutating func parsePostfix() throws -> Double {
        var value = try parsePrimary()
        lastWasPercent = false
        while true {
            skipSpaces()
            if consumeByte(0x21) { // '!'
                value = try factorial(value)
                lastWasPercent = false
            } else if consumePostfixPercent() {
                value /= 100
                lastWasPercent = true
            } else {
                return value
            }
        }
    }

    private mutating func parsePrimary() throws -> Double {
        skipSpaces()

        if consumeByte(0x28) { // '('
            let value = try parseExpression()
            skipSpaces()
            guard consumeByte(0x29) else { throw ParseError.expectedClosingParenthesis }
            return value
        }

        if currentIsLetter {
            let identifier = parseIdentifierLowercased()
            skipSpaces()
            if consumeByte(0x28) { // '('
                let arguments = try parseArguments()
                return try evaluateFunction(identifier, arguments)
            }
            return try constant(identifier)
        }

        return try parseNumber()
    }

    private mutating func parseArguments() throws -> [Double] {
        skipSpaces()
        if consumeByte(0x29) { return [] } // ')'

        var arguments: [Double] = []
        while true {
            arguments.append(try parseExpression())
            skipSpaces()
            if consumeByte(0x29) { return arguments } // ')'
            guard consumeByte(0x2C) else { throw ParseError.expectedClosingParenthesis } // ','
        }
    }

    private mutating func parseNumber() throws -> Double {
        skipSpaces()
        let start = index
        var hasDecimalPoint = false
        var hasDigit = false
        var hasUnderscore = false
        var hasExponent = false
        var significand: UInt64 = 0
        var totalDigits = 0
        var fracDigits = 0
        var nonZeroSeen = false

        while index < bytes.count {
            let b = bytes[index]
            if b >= 0x30 && b <= 0x39 {
                hasDigit = true
                let digit = UInt64(b - 0x30)
                if digit != 0 || nonZeroSeen {
                    nonZeroSeen = true
                    totalDigits += 1
                    if totalDigits <= 15 {
                        significand = significand &* 10 &+ digit
                    }
                }
                if hasDecimalPoint { fracDigits += 1 }
                index += 1
            } else if b == 0x2E && hasDecimalPoint == false { // '.'
                hasDecimalPoint = true
                index += 1
            } else if b == 0x5F { // '_'
                hasUnderscore = true
                index += 1
            } else {
                break
            }
        }

        if index < bytes.count, (bytes[index] | 0x20) == 0x65, index > start { // 'e'/'E'
            let exponentStart = index
            index += 1
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D {
                index += 1
            }
            let digitsStart = index
            while index < bytes.count, bytes[index] >= 0x30 && bytes[index] <= 0x39 {
                index += 1
            }
            if digitsStart == index {
                index = exponentStart
            } else {
                hasExponent = true
            }
        }

        guard index > start, hasDigit, index == bytes.count || bytes[index] != 0x2E else { throw ParseError.expectedNumber }

        if hasExponent == false && totalDigits <= 15 && fracDigits <= 15 {
            if fracDigits == 0 {
                return Double(significand)
            }
            return Double(significand) / Self.powersOfTen[fracDigits]
        }

        let numberString: String
        if hasUnderscore {
            var filtered: [UInt8] = []
            filtered.reserveCapacity(index - start)
            for i in start..<index where bytes[i] != 0x5F {
                filtered.append(bytes[i])
            }
            numberString = String(decoding: filtered, as: UTF8.self)
        } else {
            numberString = String(decoding: bytes[start..<index], as: UTF8.self)
        }
        guard let value = Double(numberString) else { throw ParseError.expectedNumber }
        return value
    }

    private mutating func parseIdentifierLowercased() -> String {
        let start = index
        var hasUpper = false
        var hasNonASCII = false
        while index < bytes.count {
            let b = bytes[index]
            if b < 0x80 {
                if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x5F {
                    index += 1
                } else if b >= 0x41 && b <= 0x5A {
                    hasUpper = true
                    index += 1
                } else {
                    break
                }
            } else {
                guard let (scalar, len) = decodeScalar(at: index),
                      scalar.properties.isAlphabetic || scalar.properties.numericType != nil else {
                    break
                }
                hasNonASCII = true
                index += len
            }
        }
        if hasNonASCII {
            return String(decoding: bytes[start..<index], as: UTF8.self).lowercased()
        }
        if hasUpper == false {
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
        var lower: [UInt8] = []
        lower.reserveCapacity(index - start)
        for i in start..<index {
            let b = bytes[i]
            lower.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
        }
        return String(decoding: lower, as: UTF8.self)
    }

    private func constant(_ identifier: String) throws -> Double {
        if let value = variables[identifier] {
            return value
        }

        switch identifier {
        case "pi": return Double.pi
        case "tau": return 2 * Double.pi
        case "e": return M_E
        case "phi", "golden", "goldenratio": return 1.6180339887498948
        default: throw ParseError.unknownIdentifier(identifier)
        }
    }

    private func evaluateFunction(_ name: String, _ arguments: [Double]) throws -> Double {
        switch name {
        case "sin": return try unary(name, arguments, sin)
        case "cos": return try unary(name, arguments, cos)
        case "tan": return try unary(name, arguments, tan)
        case "sec": return try unary(name, arguments) { 1 / cos($0) }
        case "csc": return try unary(name, arguments) { 1 / sin($0) }
        case "cot": return try unary(name, arguments) { 1 / tan($0) }
        case "asin", "arcsin": return try unary(name, arguments, asin)
        case "acos", "arccos": return try unary(name, arguments, acos)
        case "atan", "arctan": return try unary(name, arguments, atan)
        case "asec", "arcsec": return try unary(name, arguments) { acos(1 / $0) }
        case "acsc", "arccsc": return try unary(name, arguments) { asin(1 / $0) }
        case "acot", "arccot": return try unary(name, arguments) { atan(1 / $0) }
        case "sinh": return try unary(name, arguments, sinh)
        case "cosh": return try unary(name, arguments, cosh)
        case "tanh": return try unary(name, arguments, tanh)
        case "asinh", "arcsinh": return try unary(name, arguments, asinh)
        case "acosh", "arccosh": return try unary(name, arguments, acosh)
        case "atanh", "arctanh": return try unary(name, arguments, atanh)
        case "sqrt": return try unary(name, arguments, sqrt)
        case "cbrt": return try unary(name, arguments, cbrt)
        case "abs": return try unary(name, arguments, abs)
        case "sign", "signum": return try unary(name, arguments) { $0.sign == .minus ? -1 : ($0 == 0 ? 0 : 1) }
        case "ln": return try unary(name, arguments, log)
        case "log": return try arguments.count == 1 ? log10(arguments[0]) : binary(name, arguments) { log($0) / log($1) }
        case "log2": return try unary(name, arguments, log2)
        case "log10": return try unary(name, arguments, log10)
        case "exp": return try unary(name, arguments, exp)
        case "floor": return try unary(name, arguments, floor)
        case "ceil", "ceiling": return try unary(name, arguments, ceil)
        case "round": return try unary(name, arguments) { $0.rounded() }
        case "trunc": return try unary(name, arguments) { $0.rounded(.towardZero) }
        case "deg": return try unary(name, arguments) { $0 * 180 / Double.pi }
        case "rad": return try unary(name, arguments) { $0 * Double.pi / 180 }
        case "pow": return try binary(name, arguments, pow)
        case "root": return try binary(name, arguments) { pow($0, 1 / $1) }
        case "hypot": return try binary(name, arguments, hypot)
        case "mod": return try binary(name, arguments) { $0.truncatingRemainder(dividingBy: $1) }
        case "clamp": return try ternary(name, arguments) { min(max($0, $1), $2) }
        case "atan2": return try binary(name, arguments, atan2)
        case "min": return try many(arguments, min)
        case "max": return try many(arguments, max)
        case "sum": return arguments.reduce(0, +)
        case "avg", "mean": return try average(arguments)
        default: throw ParseError.unknownIdentifier(name)
        }
    }

    private func unary(_ name: String, _ arguments: [Double], _ function: (Double) -> Double) throws -> Double {
        guard arguments.count == 1 else { throw ParseError.wrongArgumentCount(name) }
        return function(arguments[0])
    }

    private func binary(_ name: String, _ arguments: [Double], _ function: (Double, Double) -> Double) throws -> Double {
        guard arguments.count == 2 else { throw ParseError.wrongArgumentCount(name) }
        return function(arguments[0], arguments[1])
    }

    private func ternary(_ name: String, _ arguments: [Double], _ function: (Double, Double, Double) -> Double) throws -> Double {
        guard arguments.count == 3 else { throw ParseError.wrongArgumentCount(name) }
        return function(arguments[0], arguments[1], arguments[2])
    }

    private func many(_ arguments: [Double], _ function: (Double, Double) -> Double) throws -> Double {
        guard let first = arguments.first else { throw ParseError.expectedFunctionArguments }
        return arguments.dropFirst().reduce(first, function)
    }

    private func average(_ arguments: [Double]) throws -> Double {
        guard arguments.isEmpty == false else { throw ParseError.expectedFunctionArguments }
        return arguments.reduce(0, +) / Double(arguments.count)
    }

    private func factorial(_ value: Double) throws -> Double {
        guard value >= 0, value <= 170, value.rounded() == value else { throw ParseError.invalidFactorial }
        let n = Int(value)
        if n <= 1 { return 1 }
        var result = 1.0
        for i in 2...n {
            result *= Double(i)
        }
        return result
    }

    private mutating func consumeByte(_ byte: UInt8) -> Bool {
        guard index < bytes.count, bytes[index] == byte else { return false }
        index += 1
        return true
    }

    private mutating func consumeRadical() -> Bool {
        guard index + 2 < bytes.count,
              bytes[index] == 0xE2, bytes[index + 1] == 0x88, bytes[index + 2] == 0x9A else { return false }
        index += 3
        return true
    }

    private mutating func consumePostfixPercent() -> Bool {
        guard index < bytes.count, bytes[index] == 0x25 else { return false }
        let nextIndex = nextNonSpaceIndex(after: index)
        guard canStartFactor(at: nextIndex) == false else { return false }
        index += 1
        return true
    }

    private mutating func skipSpaces() {
        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                index += 1
            } else if b >= 0x80, let (scalar, len) = decodeScalar(at: index), scalar.properties.isWhitespace {
                index += len
            } else {
                break
            }
        }
    }

    private func nextNonSpaceIndex(after position: Int) -> Int {
        var nextIndex = position + 1
        while nextIndex < bytes.count {
            let b = bytes[nextIndex]
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) {
                nextIndex += 1
            } else if b >= 0x80, let (scalar, len) = decodeScalar(at: nextIndex), scalar.properties.isWhitespace {
                nextIndex += len
            } else {
                break
            }
        }
        return nextIndex
    }

    private func canStartFactor(at position: Int) -> Bool {
        guard position < bytes.count else { return false }
        let b = bytes[position]
        if b < 0x80 {
            return b == 0x28 || b == 0x2E || (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        if position + 2 < bytes.count && b == 0xE2 && bytes[position + 1] == 0x88 && bytes[position + 2] == 0x9A {
            return true
        }
        if let (scalar, _) = decodeScalar(at: position) {
            return scalar.properties.isAlphabetic || scalar.properties.numericType != nil
        }
        return false
    }

    private var canStartImplicitFactor: Bool {
        canStartFactor(at: index)
    }

    private var currentIsLetter: Bool {
        guard index < bytes.count else { return false }
        let b = bytes[index]
        if b < 0x80 {
            return (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }
        if let (scalar, _) = decodeScalar(at: index) {
            return scalar.properties.isAlphabetic
        }
        return false
    }

    private var isAtEnd: Bool {
        index >= bytes.count
    }

    private func decodeScalar(at pos: Int) -> (Unicode.Scalar, Int)? {
        guard pos < bytes.count else { return nil }
        let b0 = bytes[pos]
        if b0 < 0x80 { return (Unicode.Scalar(b0), 1) }
        var decoder = UTF8()
        var i = pos
        struct SliceIter: IteratorProtocol {
            let bytes: [UInt8]
            var idx: Int
            mutating func next() -> UInt8? {
                guard idx < bytes.count else { return nil }
                defer { idx += 1 }
                return bytes[idx]
            }
        }
        var iter = SliceIter(bytes: bytes, idx: i)
        if case let .scalarValue(scalar) = decoder.decode(&iter) {
            i = iter.idx
            return (scalar, i - pos)
        }
        return nil
    }
}

private let knownConstants: Set<String> = [
    "pi", "tau", "e", "phi", "golden", "goldenratio"
]

private let knownFunctions: Set<String> = [
    "sin", "cos", "tan", "sec", "csc", "cot",
    "asin", "arcsin", "acos", "arccos", "atan", "arctan", "atan2",
    "asec", "arcsec", "acsc", "arccsc", "acot", "arccot",
    "sinh", "cosh", "tanh", "asinh", "arcsinh", "acosh", "arccosh", "atanh", "arctanh",
    "sqrt", "cbrt", "root", "abs", "sign", "signum",
    "ln", "log", "log2", "log10", "exp",
    "floor", "ceil", "ceiling", "round", "trunc", "deg", "rad",
    "pow", "hypot", "mod", "clamp", "min", "max", "sum", "avg", "mean"
]

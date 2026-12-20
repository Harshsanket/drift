// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

// MARK: - Bencode

/// Minimal bencode value tree, enough to parse .torrent metadata.
enum Bencode: Equatable, Sendable {
    case int(Int64)
    case string(Data)
    case list([Bencode])
    case dict([String: Bencode])

    var stringData: Data? {
        if case .string(let data) = self { return data }
        return nil
    }

    var stringValue: String? {
        stringData.flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }
    }

    var intValue: Int64? {
        if case .int(let value) = self { return value }
        return nil
    }

    var listValue: [Bencode]? {
        if case .list(let list) = self { return list }
        return nil
    }

    var dictValue: [String: Bencode]? {
        if case .dict(let dict) = self { return dict }
        return nil
    }

    static func infoHash(_ data: Data) throws -> String? {
        guard data.first == 100 else { return nil }
        var cursor = 1
        while cursor < data.count, data[data.startIndex + cursor] != 101 {
            let key = try parseString(data, &cursor)
            let start = cursor
            _ = try parse(data, &cursor, depth: 1)
            if key == Data("info".utf8) {
                let info = data[(data.startIndex + start)..<(data.startIndex + cursor)]
                return Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
            }
        }
        return nil
    }

    static func decode(_ data: Data) throws -> Bencode {
        var cursor = 0
        let value = try parse(data, &cursor, depth: 0)
        guard cursor == data.count else { throw BoostError.metaBad("trailing data") }
        return value
    }

    private static func parse(_ data: Data, _ cursor: inout Int, depth: Int) throws -> Bencode {
        guard depth <= 64 else { throw BoostError.metaBad("nesting limit exceeded") }
        guard cursor < data.count else { throw BoostError.metaBad("truncated") }
        let byte = data[data.startIndex + cursor]
        switch byte {
        case UInt8(ascii: "d"):
            cursor += 1
            var dict: [String: Bencode] = [:]
            while cursor < data.count, data[data.startIndex + cursor] != UInt8(ascii: "e") {
                let key = try parseString(data, &cursor)
                let value = try parse(data, &cursor, depth: depth + 1)
                let keyText = String(data: key, encoding: .isoLatin1) ?? ""
                dict[keyText] = value
            }
            guard cursor < data.count else { throw BoostError.metaBad("truncated dict") }
            cursor += 1
            return .dict(dict)
        case UInt8(ascii: "l"):
            cursor += 1
            var list: [Bencode] = []
            while cursor < data.count, data[data.startIndex + cursor] != UInt8(ascii: "e") {
                list.append(try parse(data, &cursor, depth: depth + 1))
            }
            guard cursor < data.count else { throw BoostError.metaBad("truncated list") }
            cursor += 1
            return .list(list)
        case UInt8(ascii: "i"):
            cursor += 1
            guard let end = BencodeUt.findByte(UInt8(ascii: "e"), from: cursor, in: data) else {
                throw BoostError.metaBad("unterminated int")
            }
            let text = String(decoding: data[(data.startIndex + cursor)..<(data.startIndex + end)], as: UTF8.self)
            guard BencodeUt.isInteger(text), let value = Int64(text) else {
                throw BoostError.metaBad("bad int \(text)")
            }
            cursor = end + 1
            return .int(value)
        default:
            return .string(try parseString(data, &cursor))
        }
    }

    private static func parseString(_ data: Data, _ cursor: inout Int) throws -> Data {
        guard let colon = BencodeUt.findByte(UInt8(ascii: ":"), from: cursor, in: data) else {
            throw BoostError.metaBad("unterminated string length")
        }
        let lengthText = String(decoding: data[(data.startIndex + cursor)..<(data.startIndex + colon)], as: UTF8.self)
        guard let length = Int(lengthText), length >= 0, String(length) == lengthText else {
            throw BoostError.metaBad("bad string length \(lengthText)")
        }
        let start = colon + 1
        guard data.count - start >= length else {
            throw BoostError.metaBad("string exceeds input")
        }
        cursor = start + length
        return Data(data[(data.startIndex + start)..<(data.startIndex + cursor)])
    }
}

private enum BencodeUt {
    static func isInteger(_ text: String) -> Bool {
        let digits = text.hasPrefix("-") ? text.dropFirst() : text[...]
        return !digits.isEmpty && digits.allSatisfy { $0.isNumber }
    }

    static func findByte(_ byte: UInt8, from start: Int, in data: Data) -> Int? {
        let position = data.startIndex + start
        guard position < data.endIndex else { return nil }
        var index = position
        while index < data.endIndex {
            if data[index] == byte { return start + (index - position) }
            index = data.index(after: index)
        }
        return nil
    }
}

// MARK: - Errors

enum BoostError: LocalizedError {
    case metaBad(String)
    case noSources
    case torrentState(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .metaBad(let why): "Torrent metadata unreadable (\(why))"
        case .noSources: "No boost sources: this torrent has no HTTP web seeds (try a mirror URL)"
        case .torrentState(let why): why
        case .unsupported(let why): why
        }
    }
}

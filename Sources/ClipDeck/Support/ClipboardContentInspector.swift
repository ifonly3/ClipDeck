import AppKit
import Foundation
import SwiftUI

enum ClipboardCategoryFilter: String, CaseIterable, Identifiable {
    case all
    case pinned
    case text
    case images
    case files
    case links

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .all:
            return L10n.string("全部")
        case .pinned:
            return L10n.string("已置顶")
        case .text:
            return L10n.string("文字")
        case .images:
            return L10n.string("图片")
        case .files:
            return L10n.string("文件")
        case .links:
            return L10n.string("链接")
        }
    }

    var systemImage: String {
        switch self {
        case .all:
            return "square.grid.2x2"
        case .pinned:
            return "pin.fill"
        case .text:
            return "doc.text"
        case .images:
            return "photo"
        case .files:
            return "folder"
        case .links:
            return "link"
        }
    }

    func matches(_ item: ClipboardItem) -> Bool {
        switch self {
        case .all:
            return true
        case .pinned:
            return item.isPinned
        case .text:
            return item.parts.contains {
                if case .text = $0 { return true }
                return false
            }
        case .images:
            return item.parts.contains {
                if case .image = $0 { return true }
                return false
            }
        case .files:
            return item.parts.contains {
                if case .files = $0 { return true }
                return false
            }
        case .links:
            return item.webURL != nil
        }
    }
}

struct DetectedClipboardColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var swiftUIColor: Color {
        Color(nsColor: nsColor)
    }

    var hasTransparency: Bool {
        alpha < 0.999
    }

    var hexString: String {
        let r = Self.clampedByte(red)
        let g = Self.clampedByte(green)
        let b = Self.clampedByte(blue)
        if hasTransparency {
            let a = Self.clampedByte(alpha)
            return String(format: "#%02X%02X%02X%02X", r, g, b, a)
        }
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    var rgbString: String {
        let r = Self.clampedByte(red)
        let g = Self.clampedByte(green)
        let b = Self.clampedByte(blue)
        if hasTransparency {
            return String(format: "rgba(%d, %d, %d, %.2f)", r, g, b, min(max(alpha, 0), 1))
        }
        return "rgb(\(r), \(g), \(b))"
    }

    static func detect(in rawText: String) -> DetectedClipboardColor? {
        guard rawText.utf8.count <= 96 else {
            return nil
        }
        var trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix(";") {
            trimmed.removeLast()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard (4...48).contains(trimmed.count),
              !trimmed.contains(where: \.isNewline) else {
            return nil
        }

        if trimmed.hasPrefix("#") {
            return parseHex(Substring(trimmed.dropFirst()))
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("rgb(") || lower.hasPrefix("rgba(") {
            return parseRGBFunction(lower)
        }
        return nil
    }

    private static func parseHex(_ hex: Substring) -> DetectedClipboardColor? {
        guard hex.allSatisfy(\.isHexDigit) else {
            return nil
        }
        let chars = Array(hex)
        switch chars.count {
        case 3, 4:
            guard let r = UInt8(String([chars[0], chars[0]]), radix: 16),
                  let g = UInt8(String([chars[1], chars[1]]), radix: 16),
                  let b = UInt8(String([chars[2], chars[2]]), radix: 16) else {
                return nil
            }
            let a: UInt8
            if chars.count == 4 {
                guard let parsedAlpha = UInt8(String([chars[3], chars[3]]), radix: 16) else {
                    return nil
                }
                a = parsedAlpha
            } else {
                a = 255
            }
            return DetectedClipboardColor(
                red: Double(r) / 255.0,
                green: Double(g) / 255.0,
                blue: Double(b) / 255.0,
                alpha: Double(a) / 255.0
            )

        case 6, 8:
            guard let r = UInt8(String(chars[0...1]), radix: 16),
                  let g = UInt8(String(chars[2...3]), radix: 16),
                  let b = UInt8(String(chars[4...5]), radix: 16) else {
                return nil
            }
            let a: UInt8
            if chars.count == 8 {
                guard let parsedAlpha = UInt8(String(chars[6...7]), radix: 16) else {
                    return nil
                }
                a = parsedAlpha
            } else {
                a = 255
            }
            return DetectedClipboardColor(
                red: Double(r) / 255.0,
                green: Double(g) / 255.0,
                blue: Double(b) / 255.0,
                alpha: Double(a) / 255.0
            )

        default:
            return nil
        }
    }

    private static func parseRGBFunction(_ lowercased: String) -> DetectedClipboardColor? {
        guard let openParen = lowercased.firstIndex(of: "("),
              lowercased.hasSuffix(")") else {
            return nil
        }
        let innerStart = lowercased.index(after: openParen)
        let innerEnd = lowercased.index(before: lowercased.endIndex)
        guard innerStart < innerEnd else {
            return nil
        }
        let normalizedSeparators = lowercased[innerStart..<innerEnd]
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ",", with: " ")
        let tokens = normalizedSeparators
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard tokens.count == 3 || tokens.count == 4,
              let r = parseChannel(tokens[0]),
              let g = parseChannel(tokens[1]),
              let b = parseChannel(tokens[2]) else {
            return nil
        }
        let a: Double
        if tokens.count == 4 {
            guard let parsedAlpha = parseAlpha(tokens[3]) else {
                return nil
            }
            a = parsedAlpha
        } else {
            a = 1.0
        }
        return DetectedClipboardColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func parseChannel(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            guard let percent = Double(token.dropLast()),
                  (0.0...100.0).contains(percent) else {
                return nil
            }
            return percent / 100.0
        }
        guard let value = Double(token),
              (0.0...255.0).contains(value) else {
            return nil
        }
        return value / 255.0
    }

    private static func parseAlpha(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            guard let percent = Double(token.dropLast()),
                  (0.0...100.0).contains(percent) else {
                return nil
            }
            return percent / 100.0
        }
        guard let value = Double(token),
              (0.0...1.0).contains(value) else {
            return nil
        }
        return value
    }

    private static func clampedByte(_ component: Double) -> Int {
        Int((min(max(component, 0), 1) * 255.0).rounded())
    }
}

struct ClipboardTextStats: Sendable {
    let characterCount: Int
    let lineCount: Int
    let utf8ByteCount: Int
    let looksLikeCode: Bool

    init(text: String) {
        self.characterCount = text.count
        self.utf8ByteCount = text.utf8.count
        if text.isEmpty {
            self.lineCount = 0
        } else {
            var lines = 1
            for character in text where character.isNewline {
                lines += 1
            }
            self.lineCount = lines
        }
        self.looksLikeCode = Self.detectCodeAppearance(in: text)
    }

    var formattedByteSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(utf8ByteCount), countStyle: .file)
    }

    private static func detectCodeAppearance(in text: String) -> Bool {
        let sampleLimit = text.index(text.startIndex, offsetBy: 2_000, limitedBy: text.endIndex) ?? text.endIndex
        let sample = text[..<sampleLimit].trimmingCharacters(in: .whitespacesAndNewlines)
        guard sample.count >= 8 else {
            return false
        }
        if (sample.hasPrefix("{") && sample.hasSuffix("}"))
            || (sample.hasPrefix("[") && sample.hasSuffix("]"))
            || sample.hasPrefix("#!/")
            || sample.hasPrefix("<?xml")
            || sample.hasPrefix("<!DOCTYPE") {
            return true
        }
        let codeSignals = [
            "func ", "struct ", "class ", "import ", "const ", "let ",
            "function ", "return ", "export ", "SELECT ", "FROM ",
            " -> ", " => ", "\n    ", "\n\t", "</"
        ]
        var hits = 0
        for signal in codeSignals where sample.contains(signal) {
            hits += 1
            if hits >= 2 {
                return true
            }
        }
        return false
    }
}

enum ClipboardSearchHighlighter {
    private static let maximumHighlightUTF16Length = 4_000

    static func highlighted(
        _ text: String,
        query: ClipboardSearchQuery,
        isSelected: Bool = false
    ) -> AttributedString {
        guard !query.isEmpty, !text.isEmpty else {
            return AttributedString(text)
        }

        var attributed = AttributedString(text)
        let nsText = text as NSString
        let scanLength = min(nsText.length, maximumHighlightUTF16Length)
        guard scanLength > 0 else {
            return attributed
        }

        var matchedRanges: [NSRange] = []
        let compareOptions: NSString.CompareOptions = [
            .caseInsensitive,
            .diacriticInsensitive,
            .widthInsensitive
        ]

        for term in query.terms where !term.isEmpty {
            var searchRange = NSRange(location: 0, length: scanLength)
            while searchRange.length > 0 {
                let found = nsText.range(of: term, options: compareOptions, range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else {
                    break
                }
                matchedRanges.append(found)
                let nextLocation = found.location + found.length
                guard nextLocation < scanLength else {
                    break
                }
                searchRange = NSRange(location: nextLocation, length: scanLength - nextLocation)
            }
        }

        guard !matchedRanges.isEmpty else {
            return attributed
        }

        let merged = mergeOverlappingRanges(matchedRanges)
        let highlightBackground = isSelected
            ? Color.white.opacity(0.28)
            : Color.yellow.opacity(0.35)

        for nsRange in merged {
            guard let stringRange = Range(nsRange, in: text),
                  let lower = AttributedString.Index(stringRange.lowerBound, within: attributed),
                  let upper = AttributedString.Index(stringRange.upperBound, within: attributed) else {
                continue
            }
            attributed[lower..<upper].backgroundColor = highlightBackground
            attributed[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        }

        return attributed
    }

    private static func mergeOverlappingRanges(_ ranges: [NSRange]) -> [NSRange] {
        let sorted = ranges.sorted {
            $0.location == $1.location ? $0.length < $1.length : $0.location < $1.location
        }
        var merged: [NSRange] = []
        for range in sorted {
            if let last = merged.last,
               range.location <= last.location + last.length {
                let end = max(last.location + last.length, range.location + range.length)
                merged[merged.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}

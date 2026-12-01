import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PasteboardItemSnapshot: Sendable {
    let index: Int
    let types: [String]
    let representations: [String: Data]
    let unreadableTypes: [String]
    let oversizedTypes: [String]
    let imageSignature: Data
    let textRepresentation: String?
    let hasFiles: Bool

    init(
        index: Int,
        types: [String],
        representations: [String: Data],
        unreadableTypes: [String],
        oversizedTypes: [String],
        imageSignature: Data,
        textRepresentation: String?,
        hasFiles: Bool? = nil
    ) {
        self.index = index
        self.types = types
        self.representations = representations
        self.unreadableTypes = unreadableTypes
        self.oversizedTypes = oversizedTypes
        self.imageSignature = imageSignature
        self.textRepresentation = textRepresentation
        self.hasFiles = hasFiles ?? types.contains(where: PasteboardSnapshotReader.isFileType)
    }

    var byteCount: Int { representations.values.reduce(0) { $0 + $1.count } }
}

struct PasteboardSnapshot: Sendable {
    let changeCount: Int
    let items: [PasteboardItemSnapshot]
    let byteLimit: Int
    let imageByteLimit: Int
    let tooManyItems: Bool
    var declaredSourceBundleIdentifier: String? = nil
    var byteCount: Int { items.reduce(0) { $0 + $1.byteCount } }
}

enum PasteboardSnapshotOutcome: Sendable {
    case success(PasteboardSnapshot)
    case changed
    case unavailable
    /// The privacy policy matched before any clipboard data was read.
    case skipped(CaptureSkipReason)
}

/// NSPasteboard caches and native text controls share AppKit state. Keep every
/// AppKit access on MainActor; only immutable snapshots reach ImageProcessor.
/// A slow source application's lazy provider can still delay this boundary.
final class PasteboardSnapshotReader: Sendable {
    struct Limits: Sendable {
        let maximumBytes: Int
        let maximumItems: Int
        let maximumImageCandidates: Int
        var maximumImageBytes: Int? = nil
        var maximumRichRepresentationBytes = 8 * 1024 * 1024
        /// Text longer than this is rejected anyway; derive at most one byte more.
        var maximumTextBytes: Int? = nil
        var privacy = CapturePrivacyRules.disabled
        var access = PasteboardAccess.allowed
    }

    static let legacyFiles = "NSFilenamesPboardType"
    static let plainText = NSPasteboard.PasteboardType.string.rawValue
    static let urlType = NSPasteboard.PasteboardType.URL.rawValue
    static let richTypes = [
        NSPasteboard.PasteboardType.rtf.rawValue,
        NSPasteboard.PasteboardType.rtfd.rawValue,
        NSPasteboard.PasteboardType.html.rawValue
    ]
    private static let standaloneRasterImageTypes: Set<String> = [
        UTType.png.identifier,
        UTType.tiff.identifier,
        UTType.jpeg.identifier
    ]
    private static let maximumSourceIdentifierBytes = 1_024
    private static let maximumTemporaryFileInspectionBytes = 64 * 1024

    func read(name: String, changeCount: Int, limits: Limits) async -> PasteboardSnapshotOutcome {
        await MainActor.run {
            guard !Task.isCancelled else { return .changed }
            return autoreleasepool {
                Self.readSynchronously(
                    pasteboard: NSPasteboard(name: .init(name)),
                    changeCount: changeCount,
                    limits: limits
                )
            }
        }
    }

    @MainActor
    static func readSynchronously(
        pasteboard: NSPasteboard,
        changeCount: Int,
        limits: Limits
    ) -> PasteboardSnapshotOutcome {
        guard pasteboard.changeCount == changeCount else { return .changed }
        // macOS would refuse the reads anyway; don't touch the data.
        if limits.access == .denied {
            return .unavailable
        }
        guard let globalTypes = pasteboard.types else { return .unavailable }
        // Check concealed/transient markers before reading any pasteboard data,
        // including org.nspasteboard.source.
        let typeNames = globalTypes.map(\.rawValue)
        if let marker = limits.privacy.matchedMarker(in: typeNames) {
            return .skipped(.markedContent(marker))
        }
        let declaredSource = readBoundedSourceIdentifier(
            from: nil,
            pasteboard: pasteboard,
            typeNames: typeNames
        )
        if let reason = limits.privacy.skipReason(types: typeNames, declaredSource: declaredSource) {
            return .skipped(reason)
        }
        let sourceItems = pasteboard.pasteboardItems ?? []
        guard sourceItems.count <= limits.maximumItems else {
            return .success(.init(changeCount: changeCount, items: [], byteLimit: limits.maximumBytes,
                imageByteLimit: limits.maximumImageBytes ?? limits.maximumBytes, tooManyItems: true,
                declaredSourceBundleIdentifier: declaredSource))
        }
        let sources: [NSPasteboardItem?] = sourceItems.isEmpty
            ? (globalTypes.isEmpty ? [] : [nil]) : sourceItems.map(Optional.some)
        var snapshots: [PasteboardItemSnapshot] = []
        var remainingBytes = limits.maximumBytes
        var remainingImageBytes = limits.maximumImageBytes ?? limits.maximumBytes
        var skippedItemReason: CaptureSkipReason?

        for (index, source) in sources.enumerated() {
            guard pasteboard.changeCount == changeCount else { return .changed }
            let rawTypes = (source?.types ?? globalTypes).map(\.rawValue)
            if let source,
               let reason = itemSkipReason(
                   for: source,
                   types: rawTypes,
                   fallbackDeclaredSource: declaredSource,
                   privacy: limits.privacy
               ) {
                if sources.count == 1 {
                    return .skipped(reason)
                }
                skippedItemReason = reason
                continue
            }
            let rawHasFiles = rawTypes.contains(where: isFileType)
            let prefersImage = rawHasFiles && shouldPreferImageOverTemporaryFiles(
                source: source,
                pasteboard: pasteboard,
                types: rawTypes,
                maximumBytes: remainingBytes
            )
            let hasFiles = rawHasFiles && !prefersImage
            let types = prefersImage ? rawTypes.filter { !isFileType($0) } : rawTypes
            var selectedTypes: [String]
            if hasFiles {
                selectedTypes = types.filter(isFileType)
            } else {
                selectedTypes = imageTypes(types, maximumCandidates: limits.maximumImageCandidates)
                selectedTypes += ([plainText, urlType] + richTypes)
                    .filter { types.contains($0) }
            }
            var representations: [String: Data] = [:]
            var unreadable: [String] = []
            var oversized: [String] = []
            var hasUsablePrimaryImage = false

            for type in selectedTypes {
                guard pasteboard.changeCount == changeCount else { return .changed }
                if hasUsablePrimaryImage && isImageType(type) { continue }
                if isImageType(type) && remainingImageBytes == 0 {
                    oversized.append(type)
                    continue
                }
                let readOutcome: (stored: Data?, isUnreadable: Bool, isOversized: Bool) = autoreleasepool {
                    let pasteboardType = NSPasteboard.PasteboardType(type)
                    let rawData = source?.data(forType: pasteboardType)
                        ?? (source == nil ? pasteboard.data(forType: pasteboardType) : nil)
                    guard let rawData else {
                        return (nil, true, false)
                    }
                    if (type == plainText || type == urlType),
                       let maximumTextBytes = limits.maximumTextBytes,
                       rawData.count > min(remainingBytes, maximumTextBytes) {
                        if type == plainText {
                            let sentinelLength = min(rawData.count, min(maximumTextBytes + 4, remainingBytes))
                            if sentinelLength > maximumTextBytes {
                                return (copiedPrefix(of: rawData, maxCount: sentinelLength), false, false)
                            }
                        }
                        return (nil, false, true)
                    }
                    let typeLimit: Int
                    if isImageType(type) {
                        typeLimit = min(remainingBytes, remainingImageBytes)
                    } else if richTypes.contains(type) {
                        typeLimit = min(remainingBytes, limits.maximumRichRepresentationBytes)
                    } else {
                        typeLimit = remainingBytes
                    }
                    guard rawData.count <= typeLimit else {
                        return (nil, false, true)
                    }
                    return (rawData, false, false)
                }
                if readOutcome.isUnreadable {
                    unreadable.append(type)
                    continue
                }
                if readOutcome.isOversized {
                    oversized.append(type)
                    continue
                }
                guard let data = readOutcome.stored else { continue }
                representations[type] = data
                remainingBytes -= data.count
                if isImageType(type) { remainingImageBytes -= data.count }
                if isImageType(type), imageCanStandAlone(data) {
                    hasUsablePrimaryImage = true
                }
            }
            var imageHasher = SHA256()
            for type in selectedTypes where isImageType(type) {
                guard let data = representations[type] else { continue }
                imageHasher.update(data: Data(type.utf8))
                imageHasher.update(data: data)
            }
            snapshots.append(.init(
                index: index,
                types: types,
                representations: representations,
                unreadableTypes: unreadable,
                oversizedTypes: oversized,
                imageSignature: Data(imageHasher.finalize()),
                textRepresentation: text(from: representations, maximumBytes: limits.maximumTextBytes),
                hasFiles: hasFiles
            ))
        }
        guard pasteboard.changeCount == changeCount else { return .changed }
        if snapshots.isEmpty, let skippedItemReason {
            return .skipped(skippedItemReason)
        }
        return .success(.init(
            changeCount: changeCount, items: snapshots,
            byteLimit: limits.maximumBytes,
            imageByteLimit: limits.maximumImageBytes ?? limits.maximumBytes, tooManyItems: false,
            declaredSourceBundleIdentifier: declaredSource
        ))
    }

    @MainActor
    static func readBoundedSourceIdentifier(
        from item: NSPasteboardItem?,
        pasteboard: NSPasteboard?,
        typeNames: [String],
        privacy: CapturePrivacyRules? = nil
    ) -> String? {
        if let privacy, privacy.ignoredBundleIdentifiers.isEmpty {
            return nil
        }
        guard let matchedType = typeNames.first(where: {
                  $0.caseInsensitiveCompare(CapturePrivacyRules.sourceType) == .orderedSame
              }) else {
            return nil
        }
        let pasteboardType = NSPasteboard.PasteboardType(matchedType)
        return autoreleasepool {
            let data = item?.data(forType: pasteboardType)
                ?? (item == nil ? pasteboard?.data(forType: pasteboardType) : nil)
            guard let data, data.count <= maximumSourceIdentifierBytes else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
    }

    @MainActor
    private static func itemSkipReason(
        for item: NSPasteboardItem,
        types: [String],
        fallbackDeclaredSource: String?,
        privacy: CapturePrivacyRules
    ) -> CaptureSkipReason? {
        if let marker = privacy.matchedMarker(in: types) {
            return .markedContent(marker)
        }
        let itemSource: String?
        if privacy.ignoredBundleIdentifiers.isEmpty {
            itemSource = fallbackDeclaredSource
        } else {
            itemSource = readBoundedSourceIdentifier(
                from: item,
                pasteboard: nil,
                typeNames: types
            ) ?? fallbackDeclaredSource
        }
        return privacy.skipReason(types: types, declaredSource: itemSource)
    }

    @MainActor
    private static func shouldPreferImageOverTemporaryFiles(
        source: NSPasteboardItem?,
        pasteboard: NSPasteboard,
        types: [String],
        maximumBytes: Int
    ) -> Bool {
        guard types.contains(where: { standaloneRasterImageTypes.contains($0) }) else {
            return false
        }
        let inspectionBudget = min(max(0, maximumBytes), maximumTemporaryFileInspectionBytes)
        guard inspectionBudget > 0 else { return false }
        let urls = autoreleasepool {
            inspectFileURLs(
                source: source,
                pasteboard: pasteboard,
                types: types,
                maximumBytes: inspectionBudget
            )
        }
        guard !urls.isEmpty else { return false }
        return urls.allSatisfy(isTemporaryImageFileURL)
    }

    @MainActor
    private static func inspectFileURLs(
        source: NSPasteboardItem?,
        pasteboard: NSPasteboard,
        types: [String],
        maximumBytes: Int
    ) -> [URL] {
        for type in types where type != legacyFiles && isFileType(type) {
            let pasteboardType = NSPasteboard.PasteboardType(type)
            let data = source?.data(forType: pasteboardType)
                ?? (source == nil ? pasteboard.data(forType: pasteboardType) : nil)
            guard let data, data.count <= maximumBytes,
                  let value = String(data: data, encoding: .utf8) else {
                return []
            }
            if let url = URL(string: value), url.isFileURL {
                return [url]
            }
            if value.hasPrefix("/") {
                return [URL(fileURLWithPath: value)]
            }
        }
        if types.contains(legacyFiles) {
            let pasteboardType = NSPasteboard.PasteboardType(legacyFiles)
            let data = source?.data(forType: pasteboardType)
                ?? (source == nil ? pasteboard.data(forType: pasteboardType) : nil)
            guard let data, data.count <= maximumBytes,
                  let paths = try? PropertyListSerialization.propertyList(
                      from: data,
                      format: nil
                  ) as? [String] else {
                return []
            }
            return paths.map { URL(fileURLWithPath: $0) }
        }
        return []
    }

    private static func isTemporaryImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL, !url.hasDirectoryPath else { return false }
        let path = url.standardizedFileURL.path
        guard isTemporaryOrCachePath(path) else { return false }
        let pathExtension = url.pathExtension
        if pathExtension.isEmpty || pathExtension.caseInsensitiveCompare("tmp") == .orderedSame {
            return true
        }
        guard let fileType = UTType(filenameExtension: pathExtension) else {
            return false
        }
        return fileType.conforms(to: .image) && fileType != .icns
    }

    private static func isTemporaryOrCachePath(_ path: String) -> Bool {
        let rawTempDir = NSTemporaryDirectory()
        let tempPrefix = rawTempDir.hasSuffix("/") ? rawTempDir : rawTempDir + "/"
        if path.hasPrefix(tempPrefix) {
            return true
        }
        if tempPrefix.hasPrefix("/var/"), path.hasPrefix("/private" + tempPrefix) {
            return true
        }
        if path.hasPrefix("/var/folders/")
            || path.hasPrefix("/private/var/folders/")
            || path.hasPrefix("/tmp/")
            || path.hasPrefix("/private/tmp/") {
            return true
        }
        return path.contains("/Library/Caches/") || path.contains("/Data/tmp/")
    }

    private static func copiedPrefix(of data: Data, maxCount: Int) -> Data {
        let count = min(data.count, max(0, maxCount))
        guard count > 0 else { return Data() }
        return data.prefix(count).withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return Data() }
            return Data(bytes: baseAddress, count: buffer.count)
        }
    }

    static func isFileType(_ type: String) -> Bool {
        type == NSPasteboard.PasteboardType.fileURL.rawValue || type == legacyFiles
            || UTType(type)?.conforms(to: .fileURL) == true
    }

    static func isImageType(_ type: String) -> Bool {
        type == UTType.pdf.identifier || UTType(type)?.conforms(to: .image) == true
    }

    static func imageTypes(_ types: [String], maximumCandidates: Int) -> [String] {
        let preferred = types.enumerated().filter { isImageType($0.element) }.sorted {
            let left = imagePriority($0.element), right = imagePriority($1.element)
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
        var selected = Array(preferred.filter { !isTIFF($0) }.prefix(maximumCandidates))
        if let tiff = preferred.first(where: isTIFF) { selected.append(tiff) }
        return selected
    }

    private static func isTIFF(_ type: String) -> Bool {
        UTType(type)?.conforms(to: .tiff) == true
    }

    private static func imagePriority(_ type: String) -> Int {
        if type == UTType.pdf.identifier { return 0 }
        if type == UTType.png.identifier { return 1 }
        if isTIFF(type) { return 4 }
        guard let value = UTType(type) else { return 3 }
        return value.conforms(to: .jpeg) || value.conforms(to: .heic) || value.conforms(to: .gif) ? 2 : 3
    }

    private static func imageCanStandAlone(_ data: Data) -> Bool {
        guard data.count <= ClipboardImageSafetyLimits.maximumFinalBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .png) || type.conforms(to: .tiff),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0,
              width <= ClipboardImageSafetyLimits.maximumDimension,
              height <= ClipboardImageSafetyLimits.maximumDimension,
              Int64(width) * Int64(height) <= ClipboardImageSafetyLimits.maximumPixelCount else { return false }
        return true
    }

    /// - Parameter maximumBytes: Text beyond this size is rejected by the store.
    ///   Oversized sources return a string just over the limit, so callers can
    ///   report the size without decoding or deriving megabytes of text.
    static func text(from representations: [String: Data], maximumBytes: Int? = nil) -> String? {
        if let data = representations[plainText] {
            if let maximumBytes, data.count > maximumBytes {
                return String(decoding: data.prefix(maximumBytes + 1), as: UTF8.self)
            }
            if let text = String(data: data, encoding: .utf8) { return text }
        }
        if let data = representations[NSPasteboard.PasteboardType.URL.rawValue],
           let url = String(data: data, encoding: .utf8) { return url }
        for (type, documentType) in [
            (NSPasteboard.PasteboardType.rtf.rawValue, NSAttributedString.DocumentType.rtf),
            (NSPasteboard.PasteboardType.rtfd.rawValue, NSAttributedString.DocumentType.rtfd)
        ] {
            if let data = representations[type],
               let attributed = try? NSAttributedString(data: data, options: [.documentType: documentType], documentAttributes: nil) {
                return attributed.string
            }
        }
        if let data = representations[NSPasteboard.PasteboardType.html.rawValue],
           let html = String(data: data, encoding: .utf8) {
            return HTMLTextExtractor.plainText(fromHTML: html, maximumOutputBytes: maximumBytes)
        }
        return nil
    }
}

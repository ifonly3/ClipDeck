import AppKit
import Foundation

struct SourceAppInfo {
    let bundleIdentifier: String
    let name: String
    let icon: NSImage
}

/// Caches application display names and icons resolved from bundle identifiers
/// so SwiftUI list rows and detail headers never repeat LaunchServices queries.
@MainActor
final class SourceAppMetadataCache {
    static let shared = SourceAppMetadataCache()

    private static let maximumCachedEntries = 128
    private var cache: [String: SourceAppInfo?] = [:]

    func info(for rawBundleIdentifier: String?) -> SourceAppInfo? {
        guard let rawBundleIdentifier else {
            return nil
        }
        let identifier = rawBundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty else {
            return nil
        }

        if let cached = cache[identifier] {
            return cached
        }

        if cache.count >= Self.maximumCachedEntries {
            cache.removeAll(keepingCapacity: true)
        }

        let resolved = Self.resolve(bundleIdentifier: identifier)
        cache[identifier] = resolved
        return resolved
    }

    private static func resolve(bundleIdentifier: String) -> SourceAppInfo? {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return nil
        }
        let rawDisplayName = FileManager.default.displayName(atPath: appURL.path)
        let cleanName = rawDisplayName.hasSuffix(".app")
            ? String(rawDisplayName.dropLast(4))
            : rawDisplayName
        let name = cleanName.isEmpty ? bundleIdentifier : cleanName
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        return SourceAppInfo(
            bundleIdentifier: bundleIdentifier,
            name: name,
            icon: icon
        )
    }
}

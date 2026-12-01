import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ClipDeck

@Test
func previewCollapsesWhitespaceAndKeepsTextReadable() {
    let item = ClipboardItem(text: "  First line\n\nSecond line  ")

    #expect(item.preview == "First line Second line")
}

@Test
func menuTitleNeverExceedsThirtyCharacters() {
    let item = ClipboardItem(text: String(repeating: "a", count: 80))

    #expect(item.menuTitle.count == 30)
    #expect(item.menuTitle.hasSuffix("…"))
}

@Test
func truncationKeepsTheRequestedLimit() {
    #expect("abcdef".truncated(to: 4) == "abc…")
    #expect("abcdef".truncated(to: 0).isEmpty)
}

@Test @MainActor
func imageClipboardContentCanBeCapturedSearchedAndCopiedBack() async throws {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 96,
        pixelsHigh: 54,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 96 * 4,
        bitsPerPixel: 32
    ))
    let tiffData = try #require(bitmap.representation(using: .tiff, properties: [:]))
    let pasteboard = NSPasteboard(
        name: NSPasteboard.Name("ClipDeckTests.\(UUID().uuidString)")
    )
    defer { pasteboard.releaseGlobally() }
    let defaultsSuite = "ClipDeckTests.image.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
    defaults.set(true, forKey: "monitoring")
    defer { defaults.removePersistentDomain(forName: defaultsSuite) }
    pasteboard.clearContents()

    let store = ClipboardStore(
        pasteboard: pasteboard,
        startsMonitoring: false,
        performsLegacyCleanup: false,
        userDefaults: defaults,
        monitoringDefaultsKey: "monitoring",
        frontmostApplicationIdentifier: { nil }
    )
    pasteboard.clearContents()
    #expect(pasteboard.setString("同一次复制附带的文字", forType: .string))
    #expect(pasteboard.setData(tiffData, forType: .tiff))
    store.pollPasteboard()
    await store.waitForPendingImageCapture()

    let item = try #require(store.items.first)
    let image = try #require(item.image)
    #expect(image.pixelWidth == 96)
    #expect(image.pixelHeight == 54)
    #expect(image.pasteboardType == .tiff)
    #expect(item.preview == L10n.string("图片 · %@", "96×54"))
    #expect(store.filteredItems(matching: "图片").count == 1)

    store.copy(item)

    #expect(pasteboard.data(forType: image.pasteboardType) == image.data)
    #expect(pasteboard.string(forType: .string) == "同一次复制附带的文字")
    let copiedImage = try #require(NSImage(pasteboard: pasteboard))
    #expect(Int(copiedImage.size.width.rounded()) == 96)
    #expect(Int(copiedImage.size.height.rounded()) == 54)
    #expect(store.items.count == 1)
    #expect(store.items.first?.id == item.id)
}

@Test @MainActor
func jpegClipboardContentIsRecognizedAsAnImage() async throws {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 24,
        pixelsHigh: 16,
        bitsPerSample: 8,
        samplesPerPixel: 3,
        hasAlpha: false,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 24 * 3,
        bitsPerPixel: 24
    ))
    let jpegData = try #require(bitmap.representation(
        using: .jpeg,
        properties: [.compressionFactor: 0.8]
    ))
    let jpegType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
    let pasteboard = NSPasteboard(
        name: NSPasteboard.Name("ClipDeckTests.\(UUID().uuidString)")
    )
    defer { pasteboard.releaseGlobally() }
    let defaultsSuite = "ClipDeckTests.jpeg.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
    defaults.set(true, forKey: "monitoring")
    defer { defaults.removePersistentDomain(forName: defaultsSuite) }
    pasteboard.clearContents()
    let store = ClipboardStore(
        pasteboard: pasteboard,
        startsMonitoring: false,
        performsLegacyCleanup: false,
        userDefaults: defaults,
        monitoringDefaultsKey: "monitoring",
        frontmostApplicationIdentifier: { nil }
    )

    pasteboard.clearContents()
    #expect(pasteboard.setData(jpegData, forType: jpegType))
    store.pollPasteboard()
    await store.waitForPendingImageCapture()

    let item = try #require(store.items.first)
    let image = try #require(item.image)
    #expect(image.pixelWidth == 24)
    #expect(image.pixelHeight == 16)
    #expect(image.pasteboardType == jpegType)

    store.copy(item)

    #expect(pasteboard.data(forType: jpegType) == jpegData)
    let copiedImage = try #require(NSImage(pasteboard: pasteboard))
    #expect(Int(copiedImage.size.width.rounded()) == 24)
    #expect(Int(copiedImage.size.height.rounded()) == 16)
}

@Test
func detectsWebURLsColorsTextStatsAndSearchHighlights() {
    let urlItem = ClipboardItem(text: "  https://developer.apple.com/documentation  ")
    #expect(urlItem.webURL?.host == "developer.apple.com")
    #expect(urlItem.detectedColor == nil)
    #expect(ClipboardCategoryFilter.links.matches(urlItem))
    #expect(ClipboardCategoryFilter.text.matches(urlItem))

    let nonURLItem = ClipboardItem(text: "https://example.com with extra words")
    #expect(nonURLItem.webURL == nil)

    let hexColorItem = ClipboardItem(text: "#3b82f6")
    #expect(hexColorItem.detectedColor?.hexString == "#3B82F6")
    #expect(hexColorItem.detectedColor?.rgbString == "rgb(59, 130, 246)")

    let shortHex = ClipboardItem(text: "#f0a;")
    #expect(shortHex.detectedColor?.hexString == "#FF00AA")

    let rgbaItem = ClipboardItem(text: "rgba(59, 130, 246, 0.5)")
    #expect(rgbaItem.detectedColor?.hasTransparency == true)
    #expect(rgbaItem.detectedColor?.rgbString == "rgba(59, 130, 246, 0.50)")

    let codeSample = """
    func greet(name: String) -> String {
        return "Hello, \\(name)"
    }
    """
    let stats = ClipboardTextStats(text: codeSample)
    #expect(stats.lineCount == 3)
    #expect(stats.characterCount == codeSample.count)
    #expect(stats.looksLikeCode)

    let highlighted = ClipboardSearchHighlighter.highlighted(
        "Deploy Café to Staging",
        query: ClipboardSearchQuery("cafe staging")
    )
    #expect(String(highlighted.characters) == "Deploy Café to Staging")
    let emphasizedRuns = highlighted.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
    #expect(emphasizedRuns.count == 2)
}

@Test @MainActor
func pinnedItemsStayAtTopSurviveCountEvictionAndKeepPinOnRecopy() throws {
    let pasteboard = NSPasteboard(
        name: NSPasteboard.Name("ClipDeckTests.pin.\(UUID().uuidString)")
    )
    defer { pasteboard.releaseGlobally() }
    let suite = "ClipDeckTests.pin.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.set(true, forKey: "monitoring")
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = ClipboardStore(
        pasteboard: pasteboard,
        startsMonitoring: false,
        performsLegacyCleanup: false,
        userDefaults: defaults,
        monitoringDefaultsKey: "monitoring",
        configuration: .init(maximumItemCount: 3),
        frontmostApplicationIdentifier: { "com.apple.Safari" }
    )

    func copyString(_ value: String, declaredSource: String? = nil) {
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        if let declaredSource {
            item.setString(declaredSource, forType: .init(CapturePrivacyRules.sourceType))
        }
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([item]))
        store.pollPasteboard()
    }

    copyString("pinned-anchor")
    let anchor = try #require(store.items.first)
    #expect(anchor.sourceAppBundleIdentifier == "com.apple.Safari")
    #expect(store.togglePin(anchor))
    #expect(store.items.first?.isPinned == true)

    copyString("one", declaredSource: "com.apple.Notes")
    copyString("two")
    copyString("three")
    copyString("four")

    // Pinned item remains at index 0 and is exempt from the 3-item unpinned cap.
    #expect(store.items.map(\.text) == ["pinned-anchor", "four", "three", "two"])
    #expect(store.filteredItems(matching: "", category: .pinned).map(\.text) == ["pinned-anchor"])

    // Re-copying an already-pinned item preserves its pinned state and updates source app.
    copyString("pinned-anchor", declaredSource: "com.apple.dt.Xcode")
    #expect(store.items.first?.text == "pinned-anchor")
    #expect(store.items.first?.isPinned == true)
    #expect(store.items.first?.sourceAppBundleIdentifier == "com.apple.dt.Xcode")
}

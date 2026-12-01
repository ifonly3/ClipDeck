import AppKit
import Testing
@testable import ClipDeck

@Test
func pasteAccessBehaviorMapsToWhatClipDeckDoes() {
    guard #available(macOS 15.4, *) else {
        return
    }
    // `.default` means macOS has never shown ClipDeck the alert; keep reading
    // so the first alert can list ClipDeck in System Settings.
    #expect(PasteboardAccess(NSPasteboard.AccessBehavior.default) == .allowed)
    #expect(PasteboardAccess(.alwaysAllow) == .allowed)
    #expect(PasteboardAccess(.ask) == .asksEachTime)
    #expect(PasteboardAccess(.alwaysDeny) == .denied)
}

@Test
func pasteAccessNoticesNameTheSettingsPaneMacOSShows() {
    #expect(PasteboardAccess.allowed.notice == nil)
    #expect(PasteboardAccess.asksEachTime.notice != nil)
    #expect(PasteboardAccess.denied.notice != nil)
    #expect(PasteboardAccess.asksEachTime.notice != PasteboardAccess.denied.notice)

    // The pane's names as System Settings itself shows them.
    let keys = [
        "macOS 会在每次记录前询问是否允许。要自动记录，请在“系统设置 > 隐私与安全性 > 从其他App粘贴”中允许 ClipDeck。",
        "系统已禁止 ClipDeck 读取其他 App 复制的内容。请在“系统设置 > 隐私与安全性 > 从其他App粘贴”中允许 ClipDeck。",
    ]
    for key in keys {
        #expect(L10n.string(key, localeIdentifier: "en").contains("Privacy & Security > Paste from Other Apps"))
        #expect(L10n.string(key, localeIdentifier: "zh-Hans").contains("隐私与安全性 > 从其他App粘贴"))
    }

    #expect(PasteboardAccess.settingsURL.scheme == "x-apple.systempreferences")
    #expect(PasteboardAccess.settingsURL.absoluteString.hasSuffix("?Privacy_Pasteboard"))
}

@Test @MainActor
func askModeExplainsTheSettingAndNeverRetriesADeclinedRead() throws {
    let fixture = try AccessFixture(access: .asksEachTime)
    defer { fixture.close() }
    #expect(fixture.store.accessStatus == PasteboardAccess.asksEachTime.notice)

    // A provider that supplies nothing stands in for a declined alert.
    let refusing = CountingProvider(value: nil)
    fixture.write(refusing)
    fixture.store.pollPasteboard()
    let declined = L10n.string("未能读取这次复制的内容，可能是 macOS 询问时没有允许，本次未记录。")
    #expect(fixture.store.captureWarning == declined)
    let readsAfterFirstPoll = refusing.readCount
    #expect(readsAfterFirstPoll > 0)

    // No retry: another poll must not read, and so must not ask, again.
    fixture.store.pollPasteboard()
    #expect(refusing.readCount == readsAfterFirstPoll)
    #expect(fixture.store.items.isEmpty)
    #expect(fixture.store.captureWarning == declined)

    // A copy the user allows is still recorded.
    fixture.pasteboard.clearContents()
    #expect(fixture.pasteboard.setString("允许后记录", forType: .string))
    fixture.store.pollPasteboard()
    #expect(fixture.store.items.first?.text == "允许后记录")
    #expect(fixture.store.captureWarning == nil)
}

@Test @MainActor
func deniedModeReadsNothingAndLeavesTheExplanationToTheNotice() throws {
    let fixture = try AccessFixture(access: .denied)
    defer { fixture.close() }
    #expect(fixture.store.accessStatus == PasteboardAccess.denied.notice)

    let provider = CountingProvider(value: "不应读取")
    fixture.write(provider)
    fixture.store.pollPasteboard()
    fixture.store.pollPasteboard()

    #expect(provider.readCount == 0)
    #expect(fixture.store.items.isEmpty)
    #expect(fixture.store.captureWarning == nil)
}

@Test(arguments: zip(
    [PasteboardAccess.allowed, .asksEachTime, .denied],
    [true, false, false]
))
@MainActor
func restoringReadsTheCurrentClipboardBackupOnlyWhenReadsAreAllowed(
    access: PasteboardAccess,
    readsBackup: Bool
) throws {
    let fixture = try AccessFixture(access: access)
    defer { fixture.close() }
    #expect(fixture.store.restore(ClipboardItem(text: "历史条目")))
    let historyItem = try #require(fixture.store.items.first)

    let otherAppsCopy = CountingProvider(value: "其他 App 复制的内容")
    fixture.write(otherAppsCopy)

    #expect(fixture.store.copy(historyItem))
    #expect((otherAppsCopy.readCount > 0) == readsBackup)
    #expect(fixture.pasteboard.string(forType: .string) == "历史条目")
}

@MainActor
private struct AccessFixture {
    let suite: String
    let defaults: UserDefaults
    let pasteboard: NSPasteboard
    let store: ClipboardStore

    init(access: PasteboardAccess) throws {
        suite = "ClipDeckAccessTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "monitoring")
        pasteboard = NSPasteboard(name: .init(suite))
        pasteboard.clearContents()
        store = ClipboardStore(
            pasteboard: pasteboard,
            startsMonitoring: false,
            performsLegacyCleanup: false,
            userDefaults: defaults,
            monitoringDefaultsKey: "monitoring",
            configuration: .init(maximumReadRetryAttempts: 3),
            pasteboardAccess: { _ in access },
            frontmostApplicationIdentifier: { nil }
        )
    }

    /// Puts text on the pasteboard that is only produced when someone reads it.
    func write(_ provider: CountingProvider) {
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.string])
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([item]))
    }

    func close() {
        pasteboard.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
    }
}

/// Counts reads; a nil value never provides data, like a refused read.
private final class CountingProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let value: String?

    init(value: String?) {
        self.value = value
    }

    var readCount: Int { lock.withLock { reads } }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        lock.withLock { reads += 1 }
        if let value {
            item.setString(value, forType: type)
        }
    }
}

import Combine
import Foundation
#if !APP_STORE
import Security
#endif
import ServiceManagement

/// Manages the native main-app login item and safely retires ClipDeck's old LaunchAgent.
@MainActor
final class LoginItemManager: ObservableObject {
    #if !APP_STORE
    static let legacyLabel = "com.qiaoni.clipdeck.login"
    #endif

    private enum ErrorOrigin {
        case native
        case legacy
    }

    @Published private(set) var status: SMAppService.Status
    @Published private(set) var errorMessage: String?
    @Published private(set) var migrationMessage: String?

    var isEnabled: Bool {
        status == .enabled
    }

    var isRegistered: Bool {
        status == .enabled || status == .requiresApproval
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    var canManageLoginItem: Bool {
        Self.isRunningInstalledApplication || isRegistered
    }

    private static let desiredEnabledKey =
        "com.qiaoni.ClipDeck.desiredLoginItemEnabled"
    private static let installedApplicationPath = "/Applications/ClipDeck.app"

    #if !APP_STORE
    private static let legacyConfiguredKey =
        "com.qiaoni.ClipDeck.nativeLoginItemConfigured"
    private static let registeredVersionKey =
        "com.qiaoni.ClipDeck.registeredLoginItemVersion"
    private static let currentCodeSigningCDHash: String? = {
        var currentCode: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &currentCode) == errSecSuccess,
              let currentCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(currentCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }
        var rawSigningInfo: CFDictionary?
        guard SecCodeCopySigningInformation(
                  staticCode,
                  SecCSFlags(rawValue: kSecCSSigningInformation),
                  &rawSigningInfo
              ) == errSecSuccess,
              let signingInfo = rawSigningInfo as? [CFString: Any],
              let cdHash = signingInfo[kSecCodeInfoUnique] as? Data,
              !cdHash.isEmpty else {
            return nil
        }
        return cdHash.map { String(format: "%02x", $0) }.joined()
    }()
    #endif

    private let service: SMAppService
    #if !APP_STORE
    private let fileManager: FileManager
    private var errorOrigin: ErrorOrigin?
    #endif
    private let defaults: UserDefaults

    init(
        service: SMAppService = .mainApp,
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) {
        self.service = service
        #if !APP_STORE
        self.fileManager = fileManager
        #else
        _ = fileManager
        #endif
        self.defaults = defaults
        self.status = service.status

        guard Self.isRunningInstalledApplication else {
            if isRegistered,
               defaults.object(forKey: Self.desiredEnabledKey) != nil,
               !desiredEnabled {
                unregisterNativeService()
            }
            return
        }

        initializeDesiredPreferenceIfNeeded()
        resumeMigrationOrReconcile()
    }

    /// Refreshes both native status and any interrupted legacy migration.
    func refresh() {
        refreshStatus()
        guard Self.isRunningInstalledApplication else {
            if isRegistered,
               defaults.object(forKey: Self.desiredEnabledKey) != nil,
               !desiredEnabled {
                unregisterNativeService()
            }
            return
        }
        resumeMigrationOrReconcile()
    }

    func setEnabled(_ enabled: Bool) {
        refreshStatus()
        if enabled {
            guard Self.isRunningInstalledApplication else {
                setError(
                    L10n.string(
                        "请先把 ClipDeck 安装到“应用程序”文件夹，再设置登录时启动。"
                    ),
                    origin: .native
                )
                return
            }
        } else {
            guard Self.isRunningInstalledApplication || isRegistered else {
                setError(
                    L10n.string(
                        "请先把 ClipDeck 安装到“应用程序”文件夹，再设置登录时启动。"
                    ),
                    origin: .native
                )
                return
            }
        }

        defaults.set(enabled, forKey: Self.desiredEnabledKey)
        #if !APP_STORE
        defaults.set(true, forKey: Self.legacyConfiguredKey)
        #endif
        migrationMessage = nil

        if enabled {
            resumeMigrationOrReconcile()
        } else {
            #if APP_STORE
            unregisterNativeService()
            #else
            let didDisableLegacy = disableValidatedLegacyLaunchAgentIfPresent()
            let legacyError = errorMessage
            unregisterNativeService()
            if !didDisableLegacy, errorMessage == nil {
                setError(
                    legacyError ?? L10n.string(
                        "无法关闭旧版启动项，请在系统设置的登录项中检查 ClipDeck。"
                    ),
                    origin: .legacy
                )
            }
            #endif
        }
    }

    func retry() {
        refreshStatus()
        if requiresApproval {
            openSystemSettings()
            return
        }
        if !Self.isRunningInstalledApplication {
            if isRegistered, !desiredEnabled {
                setEnabled(false)
            }
            return
        }
        resumeMigrationOrReconcile()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private var desiredEnabled: Bool {
        defaults.bool(forKey: Self.desiredEnabledKey)
    }

    private func initializeDesiredPreferenceIfNeeded() {
        guard defaults.object(forKey: Self.desiredEnabledKey) == nil else {
            return
        }

        // Launch at login is opt-in. Keep whatever is already in place: an
        // existing native registration, or a validated legacy LaunchAgent that
        // will be migrated. A fresh install starts with it off.
        #if APP_STORE
        defaults.set(isRegistered, forKey: Self.desiredEnabledKey)
        #else
        var hasLegacyLaunchAgent = false
        if case .valid = validatedLegacyLaunchAgent() {
            hasLegacyLaunchAgent = true
        }
        defaults.set(isRegistered || hasLegacyLaunchAgent, forKey: Self.desiredEnabledKey)
        #endif
    }

    private func resumeMigrationOrReconcile() {
        #if APP_STORE
        reconcileNativeService()
        #else
        switch validatedLegacyLaunchAgent() {
        case .valid(let legacyURL):
            if desiredEnabled {
                migrateLegacyLaunchAgent(at: legacyURL)
            } else {
                let didDisableLegacy = disableValidatedLegacyLaunchAgent(at: legacyURL)
                let legacyError = errorMessage
                unregisterNativeService()
                if !didDisableLegacy, errorMessage == nil {
                    setError(legacyError, origin: .legacy)
                }
            }
        case .invalid:
            let legacyWarning = L10n.string(
                "发现同名旧启动项，但内容不符合 ClipDeck 的安全迁移规则；已保留原文件。"
            )
            reconcileNativeService()
            if errorMessage == nil {
                setError(legacyWarning, origin: .legacy)
            }
        case .missing:
            reconcileNativeService()
        }
        #endif
    }

    private func reconcileNativeService() {
        refreshStatus()

        guard desiredEnabled else {
            unregisterNativeService()
            return
        }

        if requiresApproval {
            setError(
                L10n.string("需要在“系统设置 > 通用 > 登录项”中允许 ClipDeck。"),
                origin: .native
            )
            return
        }

        if isEnabled {
            #if !APP_STORE
            if registeredVersion != currentBundleVersion {
                refreshRegistrationForCurrentBuild()
            } else {
                setError(nil, origin: nil)
            }
            #else
            setError(nil, origin: nil)
            #endif
            return
        }

        registerNativeService()
    }

    private func registerNativeService() {
        refreshStatus()
        if isEnabled {
            #if !APP_STORE
            markRegistrationCurrent()
            #endif
            setError(nil, origin: nil)
            return
        }
        if requiresApproval {
            setError(
                L10n.string("需要在“系统设置 > 通用 > 登录项”中允许 ClipDeck。"),
                origin: .native
            )
            return
        }

        do {
            try service.register()
            refreshStatus()
            if isEnabled {
                #if !APP_STORE
                markRegistrationCurrent()
                #endif
                setError(nil, origin: nil)
            } else if requiresApproval {
                setError(
                    L10n.string("需要在“系统设置 > 通用 > 登录项”中允许 ClipDeck。"),
                    origin: .native
                )
            } else {
                setError(
                    L10n.string("系统没有启用 ClipDeck 登录项，请稍后重试。"),
                    origin: .native
                )
            }
        } catch {
            refreshStatus()
            setError(
                L10n.string(
                    "无法启用登录时启动：%@",
                    error.localizedDescription
                ),
                origin: .native
            )
        }
    }

    private func unregisterNativeService() {
        refreshStatus()
        guard isRegistered else {
            #if !APP_STORE
            defaults.removeObject(forKey: Self.registeredVersionKey)
            if !isLegacyItemError(errorMessage) {
                setError(nil, origin: nil)
            }
            #else
            setError(nil, origin: nil)
            #endif
            return
        }

        do {
            try service.unregister()
            refreshStatus()
            #if !APP_STORE
            defaults.removeObject(forKey: Self.registeredVersionKey)
            if !isLegacyItemError(errorMessage) {
                setError(nil, origin: nil)
            }
            #else
            setError(nil, origin: nil)
            #endif
        } catch {
            refreshStatus()
            setError(
                L10n.string(
                    "无法关闭登录时启动：%@",
                    error.localizedDescription
                ),
                origin: .native
            )
        }
    }

    #if !APP_STORE
    /// Ad-hoc signatures have a changing designated requirement after updates.
    /// Re-register once per installed build so ServiceManagement follows the new binary.
    private func refreshRegistrationForCurrentBuild() {
        do {
            try service.unregister()
            refreshStatus()
            try service.register()
            refreshStatus()
            guard isEnabled else {
                if requiresApproval {
                    setError(
                        L10n.string("需要在“系统设置 > 通用 > 登录项”中允许 ClipDeck。"),
                        origin: .native
                    )
                } else {
                    setError(
                        L10n.string("更新登录项后系统未确认启用，请重试。"),
                        origin: .native
                    )
                }
                return
            }
            markRegistrationCurrent()
            setError(nil, origin: nil)
        } catch {
            refreshStatus()
            setError(
                L10n.string("更新登录项失败：%@", error.localizedDescription),
                origin: .native
            )
        }
    }

    private enum LegacyLaunchAgentValidation {
        case missing
        case invalid
        case valid(URL)
    }

    private func validatedLegacyLaunchAgent() -> LegacyLaunchAgentValidation {
        guard let libraryDirectory = fileManager.urls(
            for: .libraryDirectory,
            in: .userDomainMask
        ).first else {
            return .missing
        }

        let legacyURL = libraryDirectory
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(Self.legacyLabel).plist", isDirectory: false)

        guard fileManager.fileExists(atPath: legacyURL.path) else {
            return .missing
        }

        guard let data = try? Data(contentsOf: legacyURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any],
              plist["Label"] as? String == Self.legacyLabel,
              let arguments = plist["ProgramArguments"] as? [String],
              arguments == ["/usr/bin/open", Self.installedApplicationPath] else {
            return .invalid
        }

        return .valid(legacyURL)
    }

    private func migrateLegacyLaunchAgent(at legacyURL: URL) {
        refreshStatus()
        let nativeWasEnabled = isEnabled

        if !nativeWasEnabled {
            registerNativeService()
            guard isEnabled else {
                setError(
                    L10n.string(
                        "旧登录项仍然保留；%@",
                        errorMessage ?? L10n.string("原生登录项尚未启用。")
                    ),
                    origin: .legacy
                )
                return
            }
        } else if registeredVersion != currentBundleVersion {
            refreshRegistrationForCurrentBuild()
            guard isEnabled else {
                setError(
                    L10n.string(
                        "旧登录项仍然保留；%@",
                        errorMessage ?? L10n.string("无法更新原生登录项。")
                    ),
                    origin: .legacy
                )
                return
            }
        }

        let legacyStatus = SMAppService.statusForLegacyPlist(at: legacyURL)
        let bootoutResult = runLaunchctl([
            "bootout",
            "gui/\(getuid())/\(Self.legacyLabel)"
        ])
        let bootoutSucceeded = bootoutResult.status == 0 || legacyStatus != .enabled

        guard bootoutSucceeded else {
            if !nativeWasEnabled {
                try? service.unregister()
                refreshStatus()
            }
            setError(
                L10n.string(
                    "旧登录项仍然保留；无法卸载旧启动任务（错误码 %d）。",
                    bootoutResult.status
                ),
                origin: .legacy
            )
            return
        }

        do {
            try fileManager.removeItem(at: legacyURL)
        } catch {
            let rollback = runLaunchctl([
                "bootstrap",
                "gui/\(getuid())",
                legacyURL.path
            ])
            if !nativeWasEnabled {
                try? service.unregister()
                refreshStatus()
            }
            let rollbackSuffix = rollback.status == 0
                ? ""
                : L10n.string(
                    "，且旧任务恢复失败（错误码 %d）",
                    rollback.status
                )
            setError(
                L10n.string(
                    "旧登录项仍然保留；无法完成安全迁移：%@%@",
                    error.localizedDescription,
                    rollbackSuffix
                ),
                origin: .legacy
            )
            return
        }

        defaults.set(true, forKey: Self.desiredEnabledKey)
        defaults.set(true, forKey: Self.legacyConfiguredKey)
        markRegistrationCurrent()
        refreshStatus()
        migrationMessage = L10n.string(
            "已迁移到 macOS 原生登录项，旧启动代理已卸载。"
        )
        setError(nil, origin: nil)
    }

    @discardableResult
    private func disableValidatedLegacyLaunchAgentIfPresent() -> Bool {
        switch validatedLegacyLaunchAgent() {
        case .missing:
            return true
        case .invalid:
            setError(
                L10n.string(
                    "发现同名旧启动项但无法安全识别，请在系统设置中手动关闭。"
                ),
                origin: .legacy
            )
            return false
        case .valid(let legacyURL):
            return disableValidatedLegacyLaunchAgent(at: legacyURL)
        }
    }

    private func disableValidatedLegacyLaunchAgent(at legacyURL: URL) -> Bool {
        let legacyStatus = SMAppService.statusForLegacyPlist(at: legacyURL)
        let bootoutResult = runLaunchctl([
            "bootout",
            "gui/\(getuid())/\(Self.legacyLabel)"
        ])
        guard bootoutResult.status == 0 || legacyStatus != .enabled else {
            setError(
                L10n.string(
                    "无法卸载旧启动任务（错误码 %d）。",
                    bootoutResult.status
                ),
                origin: .legacy
            )
            return false
        }

        do {
            try fileManager.removeItem(at: legacyURL)
            return true
        } catch {
            setError(
                L10n.string("无法删除旧启动项：%@", error.localizedDescription),
                origin: .legacy
            )
            return false
        }
    }

    #endif

    private func refreshStatus() {
        status = service.status
    }

    private func setError(_ message: String?, origin: ErrorOrigin?) {
        errorMessage = message
        #if !APP_STORE
        errorOrigin = message == nil ? nil : origin
        #else
        _ = origin
        #endif
    }

    #if !APP_STORE
    private func isLegacyItemError(_ message: String?) -> Bool {
        if errorOrigin == .legacy {
            return message != nil
        }
        guard let message else {
            return false
        }
        return message.localizedCaseInsensitiveContains(L10n.string("旧版启动项"))
            || message.localizedCaseInsensitiveContains(L10n.string("旧登录项"))
            || message.localizedCaseInsensitiveContains(L10n.string("旧启动项"))
    }

    private var registeredVersion: String? {
        defaults.string(forKey: Self.registeredVersionKey)
    }

    private var currentBundleVersion: String {
        let shortVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0"
        let buildVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "0"
        if let cdHash = Self.currentCodeSigningCDHash {
            return "\(shortVersion)-\(buildVersion)-\(cdHash)"
        }
        return "\(shortVersion)-\(buildVersion)"
    }

    private func markRegistrationCurrent() {
        defaults.set(currentBundleVersion, forKey: Self.registeredVersionKey)
    }

    private struct LaunchctlResult {
        let status: Int32
    }

    private func runLaunchctl(_ arguments: [String]) -> LaunchctlResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            return LaunchctlResult(status: -1)
        }
        // Unlike waitUntilExit(), a semaphore does not spin the main run loop,
        // so timers and UI events cannot re-enter the migration midway.
        guard finished.wait(timeout: .now() + 10) == .success else {
            process.terminate()
            return LaunchctlResult(status: -1)
        }
        return LaunchctlResult(status: process.terminationStatus)
    }
    #endif

    private static var isRunningInstalledApplication: Bool {
        let currentPath = Bundle.main.bundleURL
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        #if APP_STORE
        return currentPath == installedApplicationPath
        #else
        let userInstalledURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/ClipDeck.app")
        let userInstalledPath = userInstalledURL.standardizedFileURL.path
        let resolvedUserInstalledPath = userInstalledURL
            .resolvingSymlinksInPath()
            .standardizedFileURL.path
        return currentPath == installedApplicationPath
            || currentPath == userInstalledPath
            || currentPath == resolvedUserInstalledPath
        #endif
    }
}

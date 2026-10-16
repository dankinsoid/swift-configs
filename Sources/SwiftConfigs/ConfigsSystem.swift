import Foundation
#if canImport(Security)
    import Security
#endif

/// The `ConfigSystem` is a global facility where the default configs backend implementation (`ConfigStore`) can be
/// configured. `ConfigSystem` is typically set up once, at program start, to select the desired configs backend
/// implementation.
public enum ConfigSystem {

	/// The default configuration stores for each category
	public static let defaultStores: [ConfigCategory: ConfigStore] = [
		.default: .userDefaults,
		.environment: .environment,
		.inMemory: .inMemory,
	]
		.withPlatformSpecific

	/// Mock configuration stores for testing and previews
	public static let mockStores: [ConfigCategory: ConfigStore] = [
		.default: .inMemory(),
		.environment: .inMemory(),
		.inMemory: .inMemory(),
		.secure: .inMemory(),
		.critical: .inMemory(),
		.syncedSecure: .inMemory(),
        .synced: .inMemory(),
		.remote: .inMemory(),
        .manifest: .inMemory()
	]

    static let registry = StoreRegistry(isPreviewOrTests ? mockStores : defaultStores)

    @Locked private static var errorHandler: (ConfigFail) -> Void = defaultErrorHandler
    @Locked private static var isBootstrapped = false

	/// Bootstraps the configuration system with category-specific stores
	///
	/// Call it at program start, before any config is read. Calling it again is safe:
	/// each call replaces the stores and the error handler, so the last call wins.
	/// Reads made before the first call are reported as
	/// `ConfigFail.bootstrapMustBeCalledBeforeUsingConfigs`.
	///
	/// - Parameters:
	///   - stores: A dictionary mapping categories to their stores
	///   - errorHandler: Receives failures of non-throwing config operations
	/// - Warning: Change observers registered before a later call keep observing the stores
	///   they were registered with.
    public static func bootstrap(
        _ stores: [ConfigCategory: ConfigStore],
        errorHandler: @escaping (ConfigFail) -> Void = defaultErrorHandler,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        registry.stores = stores
        self.errorHandler = errorHandler
        let isFirstCall = _isBootstrapped.withWriterLock { isBootstrapped in
            defer { isBootstrapped = true }
            return !isBootstrapped
        }
        // Accesses after an earlier bootstrap hit that call's stores, so only the first call checks.
        if isFirstCall, !registry.didAccessStores.isEmpty, !isRunningTests {
            ConfigSystem.fail(.bootstrapMustBeCalledBeforeUsingConfigs(registry.didAccessStores))
        }
	}

	/// Bootstraps with default stores, overriding with provided stores
	///
	/// This function merges the provided stores with the default ones,
	/// with provided stores taking precedence. Repeated calls behave as in `bootstrap(_:errorHandler:file:line:)`.
	///
	/// - Parameters:
	///   - stores: Custom stores to override defaults
	///   - errorHandler: Receives failures of non-throwing config operations
	public static func defaultBootstrap(
        _ stores: [ConfigCategory: ConfigStore] = [:],
        errorHandler: @escaping (ConfigFail) -> Void = defaultErrorHandler,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        bootstrap(
            stores.merging(isPreviewOrTests ? mockStores : defaultStores) { new, _ in new },
            errorHandler: errorHandler,
            file: file,
            line: line
        )
	}

    @usableFromInline
    static func fail(_ error: ConfigFail) {
        errorHandler(error)
    }

    /// The default error handler which triggers a fatal error in debug builds.
    public static let defaultErrorHandler: (ConfigFail) -> Void = { error in
        #if DEBUG
        fatalError(error.localizedDescription)
        #endif
    }
}

// MARK: - Sendable support helpers

#if compiler(>=5.6)
    extension ConfigSystem: Sendable {}
#endif

private extension [ConfigCategory: ConfigStore] {
    
    var withPlatformSpecific: [ConfigCategory: ConfigStore] {
        var stores = self
#if canImport(Security)
        stores[.secure] = .keychain
        stores[.critical] = .keychain(useSecureEnclave: true, secureEnclaveAccessControl: .userPresence)
        stores[.syncedSecure] = .keychain(iCloudSync: true)
#endif
#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
        stores[.manifest] = .infoPlist
#endif
        return stores
    }
}

#if DEBUG
    let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" || ProcessInfo.processInfo.processName == "XCPreviewAgent"
    let isPreviewOrTests = isPreview || isRunningTests
#else
    let isRunningTests = false
    let isPreview = false
    let isPreviewOrTests = false
#endif

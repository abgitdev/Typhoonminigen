import Foundation

/// Chosen once, before stores or views are constructed. Test mode never falls back to
/// production paths, preferences, credentials, network access or model execution.
enum AppRuntime {
    struct Context: Sendable {
        let root: URL?
        let identifier: String?

        static func resolve(_ environment: [String: String]) throws -> Self {
            let requested = environment["TYPHOON_ISOLATED"] != nil || environment["TYPHOON_TEST_ROOT"] != nil
            guard requested else { return Self(root: nil, identifier: nil) }
            guard environment["TYPHOON_ISOLATED"] == "1",
                  let path = environment["TYPHOON_TEST_ROOT"], path.hasPrefix("/") else {
                throw Failure.invalidContext
            }
            let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard root.path == root.resolvingSymlinksInPath().path,
                  let marker = try? String(contentsOf: root.appendingPathComponent(".isolation-id"), encoding: .utf8),
                  let id = UUID(uuidString: marker.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw Failure.invalidContext
            }
            let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            guard !root.path.hasPrefix(library.path + "/"), root != library else { throw Failure.invalidContext }
            // Reject copied fixtures containing links into the real library or external models.
            if let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
                for case let url as URL in entries {
                    let canonical = url.resolvingSymlinksInPath().path
                    guard canonical.hasPrefix(root.path + "/") else { throw Failure.invalidContext }
                }
            }
            return Self(root: root, identifier: id.uuidString)
        }
    }

    enum Failure: LocalizedError {
        case invalidContext, isolatedCapability
        var errorDescription: String? {
            switch self {
            case .invalidContext: L10n.tr("The isolated launch needs a valid, explicitly prepared test folder.")
            case .isolatedCapability: L10n.tr("Network, model execution and external tools are disabled in this isolated test session.")
            }
        }
    }

    static let context: Context = {
        do { return try Context.resolve(ProcessInfo.processInfo.environment) }
        catch { fatalError("Invalid isolated launch configuration; no application data was opened.") }
    }()
    static var isIsolated: Bool { context.root != nil }
    nonisolated(unsafe) static let defaults: UserDefaults = {
        if let root = context.root { return IsolatedPreferences(url: root.appendingPathComponent("preferences.plist")) }
        return nativeDefaults(for: "com.personal.typhoonminigen.storage3")
    }()
    private static func nativeDefaults(for domain: String) -> UserDefaults {
        // A process whose bundle identifier matches this domain must use standard.
        // Foundation refuses to construct an own-bundle UserDefaults suite.
        if Bundle.main.bundleIdentifier == domain { return .standard }
        guard let store = UserDefaults(suiteName: domain) else {
            fatalError("Could not open application preferences.")
        }
        return store
    }
    /// The legacy domain is the application's own bundle domain. Use standard:
    /// UserDefaults(suiteName:) returns nil for a process's own bundle identifier.
    /// Test mode keeps it in a file without accessing an actual preferences domain.
    nonisolated(unsafe) static let legacyDefaults: UserDefaults = {
        if let root = context.root { return IsolatedPreferences(url: root.appendingPathComponent("legacy-preferences.plist")) }
        return nativeDefaults(for: "com.personal.typhoonminigen")
    }()
    static var library: URL {
        context.root?.appendingPathComponent("Library", isDirectory: true)
            ?? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    }
    static var temporaryDirectory: URL {
        context.root?.appendingPathComponent("Temporary", isDirectory: true) ?? FileManager.default.temporaryDirectory
    }
    static func requireExternalExecution() throws {
        if isIsolated { throw Failure.isolatedCapability }
    }

    /// Outside the removable data tree: Remove all data must not unlink a live lock inode.
    static var ownershipURL: URL {
        library.appendingPathComponent("Application Support/.Typhoonminigen.writer.lock")
    }
    private static let ownership = Ownership()
    private final class Ownership: @unchecked Sendable {
        let mutex = NSLock()
        var lease: StorageFileLock?
        func acquire() throws {
            mutex.lock(); defer { mutex.unlock() }
            if lease == nil { lease = try StorageFileLock.acquire(at: AppRuntime.ownershipURL, wait: false) }
        }
    }
    static func prepare() throws {
        try ownership.acquire()
        if isIsolated { try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true) }
    }
    @discardableResult static func resetPreferences() -> Bool {
        var succeeded = true
        for (store, domain) in [(defaults, "com.personal.typhoonminigen.storage3"),
                                (legacyDefaults, "com.personal.typhoonminigen")] {
            if let isolated = store as? IsolatedPreferences { isolated.removeAll(); continue }
            store.persistentDomain(forName: domain)?.keys.forEach { store.removeObject(forKey: $0) }
            store.removePersistentDomain(forName: domain)
            if !store.synchronize() { succeeded = false }
        }
        return succeeded
    }
}

/// File-backed test preferences use neither CFPreferences nor the user's persistent domains.
/// Explicit stores on AppStorage also exercise the real views with these preferences.
final class IsolatedPreferences: UserDefaults {
    private let url: URL
    private let mutex = NSRecursiveLock()
    private var values: [String: Any]
    private var registered: [String: Any] = [:]
    init(url: URL) {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let stored = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                fatalError("Unreadable isolated preferences; refusing to replace them.")
            }
            values = stored
        } else { values = [:] }
        super.init(suiteName: "Typhoonminigen.volatile.\(UUID().uuidString)")!
    }
    override func object(forKey key: String) -> Any? {
        mutex.lock(); defer { mutex.unlock() }; return values[key] ?? registered[key]
    }
    override func set(_ value: Any?, forKey key: String) {
        mutex.lock()
        // AppStorage observes individual preference keys through KVO. Posting only
        // didChangeNotification persists a selection without invalidating its view.
        // Match native UserDefaults while keeping every value in the fixture file.
        willChangeValue(forKey: key)
        values[key] = value
        persist()
        didChangeValue(forKey: key)
        mutex.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }
    private func persist() {
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            try data.write(to: url, options: .atomic)
        } catch { fatalError("Could not save isolated preferences.") }
    }
    func removeAll() {
        mutex.lock()
        let keys = values.keys.sorted()
        keys.forEach { willChangeValue(forKey: $0) }
        values = [:]
        persist()
        keys.reversed().forEach { didChangeValue(forKey: $0) }
        mutex.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }
    override func removeObject(forKey key: String) { set(nil, forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }
    override func double(forKey key: String) -> Double { (object(forKey: key) as? NSNumber)?.doubleValue ?? 0 }
    override func float(forKey key: String) -> Float { (object(forKey: key) as? NSNumber)?.floatValue ?? 0 }
    override func set(_ value: Int, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func set(_ value: Float, forKey key: String) { set(NSNumber(value: value), forKey: key) }
    override func register(defaults: [String: Any]) {
        mutex.lock()
        let keys = defaults.keys.sorted()
        keys.forEach { willChangeValue(forKey: $0) }
        registered.merge(defaults) { _, new in new }
        keys.reversed().forEach { didChangeValue(forKey: $0) }
        mutex.unlock()
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: self)
    }
    override func dictionaryRepresentation() -> [String: Any] { mutex.lock(); defer { mutex.unlock() }; return registered.merging(values) { _, new in new } }
    override func persistentDomain(forName name: String) -> [String: Any]? { mutex.lock(); defer { mutex.unlock() }; return values }
    override func removePersistentDomain(forName name: String) { removeAll() }
    override func synchronize() -> Bool { true }
}

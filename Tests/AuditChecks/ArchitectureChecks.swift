import Foundation

@main struct ArchitectureChecks {
    struct Halt: Error {}
    struct Row: Codable { let id: String; var title: String; var note: String? }
    final class PreferenceObserver: NSObject {
        var selections: [String] = []
        override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                   change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
            guard let keyPath, let preferences = object as? UserDefaults else { return }
            selections.append(preferences.string(forKey: keyPath) ?? "<nil>")
        }
    }
    static func checkPreferenceObservation(in root: URL) throws {
        let key = "librarySelectedStudio"
        // Native registration uses its in-memory domain only: no user preferences
        // are read or written. Establish the notification behavior AppStorage needs.
        guard let native = UserDefaults(suiteName: "org.typhoon.observation-check." + UUID().uuidString) else {
            throw NSError(domain: "Cannot create volatile preference probe", code: 1)
        }
        let nativeObserver = PreferenceObserver()
        native.addObserver(nativeObserver, forKeyPath: key, options: [], context: nil)
        native.register(defaults: [key: "cinema"])
        native.register(defaults: [key: "portrait"])
        native.removeObserver(nativeObserver, forKeyPath: key)
        try require(nativeObserver.selections == ["cinema", "portrait"], "native registration invalidates observed keys")

        let file = root.appendingPathComponent("observed-preferences.plist")
        let preferences = IsolatedPreferences(url: file)
        let observer = PreferenceObserver()
        preferences.addObserver(observer, forKeyPath: key, options: [], context: nil)
        defer { preferences.removeObserver(observer, forKeyPath: key) }
        preferences.register(defaults: [key: "cinema"])
        preferences.set("portrait", forKey: key)
        preferences.set("landscape", forKey: key)
        try require(observer.selections == ["cinema", "portrait", "landscape"],
                    "isolated section selection invalidates immediately without leaving Library")
        try require(IsolatedPreferences(url: file).string(forKey: key) == "landscape", "observed selection persists")
        preferences.removeObject(forKey: key)
        try require(observer.selections.last == "cinema", "removal publishes registered fallback")
        preferences.set("portrait", forKey: key)
        preferences.removeAll()
        try require(observer.selections.suffix(2) == ["portrait", "cinema"], "reset invalidates selected section")
        try require(IsolatedPreferences(url: file).dictionaryRepresentation().isEmpty, "reset erases persisted values")
        print("PASS: isolated preferences match native key observation for selection, registration, removal and reset")
    }
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw NSError(domain: message, code: 1) }
    }
    static func rejects(_ message: String, _ work: () throws -> Void) throws {
        do { try work() } catch { return }
        throw NSError(domain: message, code: 1)
    }
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let mode = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "all"
        if mode == "try-lock" {
            do {
                let lease = try StorageFileLock.acquire(at: root.appendingPathComponent("writer.lock"), wait: false)
                lease.unlock(); return
            } catch { _exit(42) }
        }
        if mode == "migration-crash" || mode == "migration-recover" {
            let source = root.appendingPathComponent("old"), destination = root.appendingPathComponent("new")
            if mode == "migration-crash" {
                try fm.createDirectory(at: source, withIntermediateDirectories: true)
                try Data("original".utf8).write(to: source.appendingPathComponent("data"))
            }
            try DataMigration.prepare(source: source, destination: destination, checkpoint: {
                if mode == "migration-crash", $0 == CommandLine.arguments[3] { _exit(93) }
            })
            try require(try Data(contentsOf: source.appendingPathComponent("data")) == Data(contentsOf: destination.appendingPathComponent("data")), "process-death migration")
            return
        }
        if mode == "transaction-crash" || mode == "transaction-recover" {
            let file = root.appendingPathComponent("file"), a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
            if mode == "transaction-crash" {
                try Data([1]).write(to: file); try Data([2]).write(to: a); try Data([2]).write(to: b)
                try StorageTransaction.delete([file], updates: [.init(url: a, data: Data([3])), .init(url: b, data: Data([3]))], in: root, checkpoint: {
                    if $0 == CommandLine.arguments[3] { _exit(93) }
                })
            } else {
                try StorageTransaction.recover(in: root)
                let expected = CommandLine.arguments[3] == "committed" ? Data([3]) : Data([2])
                try require(try Data(contentsOf: a) == expected && Data(contentsOf: b) == expected, "process-death indexes")
                try require(fm.fileExists(atPath: file.path) == (CommandLine.arguments[3] != "committed"), "process-death file")
            }
            return
        }
        if CommandLine.arguments.count > 2, CommandLine.arguments[2] == "lock" {
            let lease = try StorageFileLock.acquire(at: root.appendingPathComponent("writer.lock"), wait: false)
            try Data().write(to: root.appendingPathComponent("ready"))
            for _ in 0..<1500 {
                if fm.fileExists(atPath: root.appendingPathComponent("exit-owner").path) { _exit(93) }
                Thread.sleep(forTimeInterval: 0.02)
            }
            lease.unlock(); return
        }
        let emptyOld = root.appendingPathComponent("empty-old", isDirectory: true)
        let emptyNew = root.appendingPathComponent("empty-new", isDirectory: true)
        try DataMigration.prepare(source: emptyOld, destination: emptyNew)
        try DataMigration.prepare(source: emptyOld, destination: emptyNew)
        try DataMigration.checkSchema(emptyNew)
        try rejects("missing test root") { _ = try AppRuntime.Context.resolve(["TYPHOON_ISOLATED": "1"]) }
        try rejects("unmarked root") { _ = try AppRuntime.Context.resolve(["TYPHOON_ISOLATED": "1", "TYPHOON_TEST_ROOT": root.path]) }
        try Data(UUID().uuidString.utf8).write(to: root.appendingPathComponent(".isolation-id"))
        try require(try AppRuntime.Context.resolve(["TYPHOON_ISOLATED": "1", "TYPHOON_TEST_ROOT": root.path]).root?.path == root.path, "explicit root accepted")
        let prefsURL = root.appendingPathComponent("test.plist")
        let prefs = IsolatedPreferences(url: prefsURL)
        prefs.set("isolated", forKey: "name"); prefs.set(true, forKey: "enabled"); prefs.set(42, forKey: "count")
        let restart = IsolatedPreferences(url: prefsURL)
        try require(restart.string(forKey: "name") == "isolated" && restart.bool(forKey: "enabled") && restart.integer(forKey: "count") == 42, "file-backed preferences survive restart")
        restart.removeAll(); try require(IsolatedPreferences(url: prefsURL).dictionaryRepresentation().isEmpty, "isolated reset")
        try checkPreferenceObservation(in: root)

        let raw = Data(#"[{"id":"a","title":"old","note":"clear me","future":{"x":7}},{"id":"b","title":"second","vendor":true}]"#.utf8)
        let encoded = try PreservedJSON.encode([Row(id: "b", title: "changed", note: nil), Row(id: "a", title: "first", note: nil)], preserving: raw)
        let rows = try JSONSerialization.jsonObject(with: encoded) as! [[String: Any]]
        try require(rows[0]["vendor"] as? Bool == true && (rows[1]["future"] as? [String: Int])?["x"] == 7, "extension fields follow IDs after reorder")
        try require(rows[1]["note"] == nil, "known optional field can be cleared")

        for phase in ["journal", "copied", "prepared", "committed-root", "none"] {
            let base = root.appendingPathComponent("migration-" + phase)
            let source = base.appendingPathComponent("v2"), destination = base.appendingPathComponent("v3")
            try fm.createDirectory(at: source.appendingPathComponent("Images"), withIntermediateDirectories: true)
            try Data("original image bytes".utf8).write(to: source.appendingPathComponent("Images/test.bin"))
            try raw.write(to: source.appendingPathComponent("records.json"))
            try fm.createSymbolicLink(atPath: source.appendingPathComponent("external").path, withDestinationPath: root.appendingPathComponent("absent-model").path)
            let original = try DataMigration.inventory(source)
            do {
                try DataMigration.prepare(source: source, destination: destination, checkpoint: { if $0 == phase { throw Halt() } })
                try require(phase == "none", "fault hook executed")
            } catch is Halt {}
            try DataMigration.prepare(source: source, destination: destination)
            try DataMigration.prepare(source: source, destination: destination)
            try require(try DataMigration.inventory(source) == original, "originals unchanged")
            try require(try Data(contentsOf: destination.appendingPathComponent("records.json")) == raw, "unknown fields preserved byte-for-byte")
            try Data("new v3 result".utf8).write(to: destination.appendingPathComponent("new-result.bin"))
            let archive = try DataMigration.rollback(destination: destination)
            try require(try DataMigration.rollback(destination: destination) == archive, "rollback is idempotent")
            try require(fm.fileExists(atPath: archive.appendingPathComponent("new-result.bin").path), "post-upgrade data archived on rollback")
            try rejects("rolled-back root cannot be silently remigrated") { try DataMigration.prepare(source: source, destination: destination) }
            try require(try DataMigration.inventory(source) == original, "rollback preserves legacy snapshot")
        }
        let changedSource = root.appendingPathComponent("changed-source"), changedDestination = root.appendingPathComponent("changed-dest")
        try fm.createDirectory(at: changedSource, withIntermediateDirectories: true)
        try Data([1]).write(to: changedSource.appendingPathComponent("data"))
        do { try DataMigration.prepare(source: changedSource, destination: changedDestination, checkpoint: { _ in throw Halt() }) } catch is Halt {}
        try Data([2]).write(to: changedSource.appendingPathComponent("data"))
        try rejects("changed source must stop recovery") { try DataMigration.prepare(source: changedSource, destination: changedDestination) }
        let resetSource = root.appendingPathComponent("reset-old"), resetDest = root.appendingPathComponent("reset-new")
        try fm.createDirectory(at: resetSource, withIntermediateDirectories: true)
        try Data([9]).write(to: resetSource.appendingPathComponent("old-image"))
        try DataMigration.prepare(source: resetSource, destination: resetDest)
        try DataMigration.markExplicitReset(resetDest)
        try fm.removeItem(at: resetDest)
        try DataMigration.prepare(source: resetSource, destination: resetDest)
        try require(!fm.fileExists(atPath: resetDest.appendingPathComponent("old-image").path), "explicit reset does not resurrect legacy data")
        try require(fm.fileExists(atPath: resetSource.appendingPathComponent("old-image").path), "reset leaves rollback originals intact")
        let future = root.appendingPathComponent("future")
        try fm.createDirectory(at: future, withIntermediateDirectories: true)
        try JSONEncoder().encode(DataMigration.Manifest(schema: 999, migrationID: UUID(), sourceSchema: 3, entries: [], warnings: [])).write(to: DataMigration.manifestURL(future))
        let futureBytes = try Data(contentsOf: DataMigration.manifestURL(future))
        try rejects("future schema cannot be rewritten") { try DataMigration.prepare(source: resetSource, destination: future) }
        try require(try Data(contentsOf: DataMigration.manifestURL(future)) == futureBytes, "future bytes preserved")
        for phase in ["rollback-journal", "rollback-archive"] {
            let old = root.appendingPathComponent(phase + "-old"), new = root.appendingPathComponent(phase + "-new")
            try fm.createDirectory(at: old, withIntermediateDirectories: true)
            try Data([1]).write(to: old.appendingPathComponent("original"))
            try DataMigration.prepare(source: old, destination: new)
            try Data([2]).write(to: new.appendingPathComponent("new-result"))
            do { _ = try DataMigration.rollback(destination: new, checkpoint: { if $0 == phase { throw Halt() } }) } catch is Halt {}
            let archive = try DataMigration.rollback(destination: new)
            try require(try Data(contentsOf: archive.appendingPathComponent("new-result")) == Data([2]), "interrupted rollback retains new data")
            try require(try Data(contentsOf: old.appendingPathComponent("original")) == Data([1]), "interrupted rollback retains originals")
        }
        let denied = root.appendingPathComponent("denied")
        try fm.createDirectory(at: denied, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: denied.path)
        do {
            try rejects("denied journal write") { try DataMigration.prepare(source: resetSource, destination: denied.appendingPathComponent("new")) }
        } catch {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
            throw error
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
        try DataMigration.prepare(source: resetSource, destination: denied.appendingPathComponent("new"))

        for phase in ["journal", "files-staged", "index-written", "committed"] {
            let directory = root.appendingPathComponent("transaction-" + phase)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let artifact = directory.appendingPathComponent("original.bin")
            let index1 = directory.appendingPathComponent("a.json"), index2 = directory.appendingPathComponent("b.json")
            try Data([7]).write(to: artifact); try Data("old".utf8).write(to: index1); try Data("old".utf8).write(to: index2)
            do {
                try StorageTransaction.delete([artifact], updates: [.init(url: index1, data: Data("new".utf8)), .init(url: index2, data: Data("new".utf8))], in: directory, checkpoint: { if $0 == phase { throw Halt() } })
            } catch is Halt {}
            try StorageTransaction.recover(in: directory); try StorageTransaction.recover(in: directory)
            let committed = phase == "committed"
            try require(fm.fileExists(atPath: artifact.path) != committed, "file/index recovery agrees")
            try require(try Data(contentsOf: index1) == Data((committed ? "new" : "old").utf8), "first index recovered")
            try require(try Data(contentsOf: index1) == Data(contentsOf: index2), "indexes commit together")
        }
        for text in ["", "} … {", "{broken}", #"{"scene_score":-1,"style_score":99}"#, #"{"scene_score":7.5}"#, "Scene: -1/10 Style: 11/10", "Scene: 4.5/10", String(repeating: "x", count: 65_537)] {
            let scores = ComparisonResponseParser.parse(text)
            try require(scores.scene == -1 && scores.style == -1, "invalid comparison output rejected")
        }
        let valid = ComparisonResponseParser.parse(#"prose {"scene_score":7,"style_score":10,"scene_reason":"nested { text }"} suffix"#)
        try require(valid.scene == 7 && valid.style == 10, "JSON comparison")
        let prose = ComparisonResponseParser.parse("Scene: 0/10\nStyle:** 9 / 10")
        try require(prose.scene == 0 && prose.style == 9, "prose comparison")
        let dataDir = root.appendingPathComponent("dataset")
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try Data("pixels".utf8).write(to: dataDir.appendingPathComponent("a.png"))
        let caption = dataDir.appendingPathComponent("a.txt")
        try Data("before".utf8).write(to: caption)
        let receipt = try TrainingProvenance.capture(dataset: dataDir, origin: "forge")
        try receipt.verify(dataset: dataDir)
        try Data("finder view state".utf8).write(to: dataDir.appendingPathComponent(".DS_Store"))
        try receipt.verify(dataset: dataDir)   // hidden Finder metadata is not a dataset change
        try Data("mutate".utf8).write(to: caption)
        try rejects("same-length caption mutation detected") { try receipt.verify(dataset: dataDir) }
        print("PASS: isolated preferences/context; unknown JSON fields; migration/restart/rollback; multi-index recovery; VLM malformed output; dataset/caption byte identity")
    }
}

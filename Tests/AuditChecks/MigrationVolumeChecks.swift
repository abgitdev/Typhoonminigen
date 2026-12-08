import Foundation

@main struct MigrationVolumeChecks {
    static func check(_ condition: @autoclosure () throws -> Bool, _ name: String) throws {
        if try !condition() { throw NSError(domain: name, code: 1) }
    }
    static func main() throws {
        let fm = FileManager.default, root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let linkedLibrary = root.appendingPathComponent("linked-images")
        let images = linkedLibrary.appendingPathComponent("Images")
        let target = root.appendingPathComponent("image-originals")
        let untouched = target.appendingPathComponent("original.png")
        let dangling = root.appendingPathComponent("missing-images")
        try fm.createDirectory(at: images, withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: untouched)
        try check(!DataMigration.hasLinkedImages(in: linkedLibrary), "regular Images folder reported as linked")
        try fm.removeItem(at: images)
        try fm.createSymbolicLink(at: images, withDestinationURL: target)
        try check(DataMigration.hasLinkedImages(in: linkedLibrary), "linked Images folder not detected")
        try check(try Data(contentsOf: untouched) == Data([1, 2, 3]), "linked Images target changed")
        try check(try fm.contentsOfDirectory(atPath: target.path) == ["original.png"], "entries created at linked target")
        try fm.removeItem(at: images)
        try fm.createSymbolicLink(at: images, withDestinationURL: dangling)
        try check(DataMigration.hasLinkedImages(in: linkedLibrary), "dangling Images link not detected")
        try check(!fm.fileExists(atPath: dangling.path), "dangling target was created")
        print("PASS: detects regular, linked and dangling Images folders without touching the target")

        let old = root.appendingPathComponent("many-old"), new = root.appendingPathComponent("many-new")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        for i in 0..<512 {
            try Data(repeating: UInt8(i % 256), count: 131072).write(to: old.appendingPathComponent(String(format: "%04d-данные.bin", i)))
        }
        let large = old.appendingPathComponent("large-weights.bin")
        fm.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        for _ in 0..<64 { try handle.write(contentsOf: Data(repeating: 42, count: 1048576)) }
        try handle.close()
        let before = try DataMigration.inventory(old), start = Date()
        try DataMigration.prepare(source: old, destination: new)
        try DataMigration.prepare(source: old, destination: new)
        try check(try DataMigration.inventory(old) == before, "many-file originals unchanged")
        try check(try DataMigration.inventory(new).filter { $0.path != "storage-format.json" } == before, "many-file bytes unchanged")
        let migrationID = try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(new))).migrationID
        try DataMigration.prepare(source: old, destination: new)
        try check(try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(new))).migrationID == migrationID, "no duplicate migration")
        print("PASS: 513 files / 128 MiB, Unicode paths, complete byte identities and repeated launch; seconds=\(Date().timeIntervalSince(start))")
        for phase in ["journal", "copied", "prepared", "committed-root"] {
            let base = root.appendingPathComponent("denied-" + phase), source = root.appendingPathComponent("source-" + phase)
            let destination = base.appendingPathComponent("new")
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            try Data([1]).write(to: source.appendingPathComponent("a"))
            try Data([2]).write(to: source.appendingPathComponent("b"))
            let original = try DataMigration.inventory(source)
            var changed: URL?, denied = false
            do {
                try DataMigration.prepare(source: source, destination: destination, checkpoint: { point in
                    guard point == phase, changed == nil else { return }
                    if point == "journal" {
                        let journal = try JSONDecoder().decode(DataMigration.Journal.self, from: Data(contentsOf: destination.appendingPathExtension("migration.json")))
                        let stage = destination.appendingPathExtension("staging-" + journal.id.uuidString)
                        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
                        changed = stage
                    } else { changed = base }
                    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: changed!.path)
                })
            } catch { denied = true }
            if let changed { try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: changed.path) }
            try check(denied, "write refusal exercised at " + phase)
            try DataMigration.prepare(source: source, destination: destination)
            try DataMigration.prepare(source: source, destination: destination)
            try check(try DataMigration.inventory(source) == original, "source unchanged after refusal")
            try check(try Data(contentsOf: destination.appendingPathComponent("a")) == Data([1]), "retry recovered")
            print("PASS: real filesystem write refusal + retry at " + phase)
        }
    }
}

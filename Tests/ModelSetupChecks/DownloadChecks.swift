// Compiled beside the private production delegates by check_model_setup.py.
enum DownloadChecks {
    static func run(at root: URL) async throws {
        try await transferChecks(at: root)
        let url = URL(string: "https://example.invalid/model")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let part = root.appendingPathComponent("range.part")
        for responseTag in ["\"same\"", "\"changed\"", ""] {
            try Data(repeating: 0x55, count: 12).write(to: part)
            let headers = ["Content-Range": "bytes 4-7/12", "ETag": responseTag]
            let delegate = SegmentDelegate(partURL: part, writeOffset: 4, writeLength: 4, totalSize: 12, repoId: "fixture", validator: "\"same\"", onBytes: { _ in })
            let task = session.dataTask(with: url)
            var allowed = false
            delegate.urlSession(session, dataTask: task, didReceive: HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: headers)!) { allowed = $0 == .allow }
            try ModelSetupChecks.require(allowed == (responseTag == "\"same\""), "chunk response must confirm the validator")
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
            let sequential = StreamToFileDelegate(partURL: part, metaURL: root.appendingPathComponent("etag.meta"), requestedOffset: 4, expectedSize: 12, repoId: "fixture", validator: "\"same\"", onFileBytes: { _ in })
            let sequentialHeaders = ["Content-Range": "bytes 4-11/12", "ETag": responseTag]
            sequential.urlSession(session, dataTask: task, didReceive: HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: sequentialHeaders)!) { allowed = $0 == .allow }
            try ModelSetupChecks.require(allowed == (responseTag == "\"same\""), "sequential response must confirm the validator")
            sequential.urlSession(session, task: task, didCompleteWithError: nil)
        }
        for header in ["bytes 4-7/12", "bytes 4-8/12", "bytes 4-7/13", "bytes 0-3/12", "garbage"] {
            try Data(repeating: 0x55, count: 12).write(to: part)
            let delegate = SegmentDelegate(partURL: part, writeOffset: 4, writeLength: 4, totalSize: 12, repoId: "fixture", onBytes: { _ in })
            let task = session.dataTask(with: url) // never resumed: all responses are synthetic
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range":header, "Content-Length":"4"])!
            var allowed = false
            delegate.urlSession(session, dataTask: task, didReceive: response) { allowed = $0 == .allow }
            try ModelSetupChecks.require(allowed == (header == "bytes 4-7/12"), "invalid range permitted")
            if allowed {
                delegate.urlSession(session, dataTask: task, didReceive: Data([1,2,3,4,5]))
                try ModelSetupChecks.require(try Data(contentsOf: part) == Data(repeating: 0x55, count: 12), "segment overrun overwrote neighbors")
            }
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
        }
        for count in [3,4] {
            try Data(repeating: 0x55, count: 12).write(to: part)
            let delegate = SegmentDelegate(partURL: part, writeOffset: 4, writeLength: 4, totalSize: 12, repoId: "fixture", onBytes: { _ in })
            let task = session.dataTask(with: url)
            delegate.urlSession(session, dataTask: task, didReceive: HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range":"bytes 4-7/12"])!) { _ in }
            delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 1, count: count))
            var succeeded = false
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    delegate.continuation = continuation
                    delegate.urlSession(session, task: task, didCompleteWithError: nil)
                }
                succeeded = true
            } catch { }
            try ModelSetupChecks.require(succeeded == (count == 4), "short segment reported success")
            let actual = try Data(contentsOf: part)
            try ModelSetupChecks.require(actual.prefix(4) == Data(repeating: 0x55, count: 4) && actual.suffix(4) == Data(repeating: 0x55, count: 4), "neighbor modified")
        }
        let sequential = StreamToFileDelegate(partURL: part, metaURL: root.appendingPathComponent("range.meta"), requestedOffset: 4, expectedSize: 12, repoId: "fixture", onFileBytes: { _ in })
        let task = session.dataTask(with: url)
        sequential.urlSession(session, dataTask: task, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [:])!) { _ in }
        sequential.urlSession(session, dataTask: task, didReceive: Data(repeating: 2, count: 12))
        sequential.urlSession(session, task: task, didCompleteWithError: nil)
        try ModelSetupChecks.require(try Data(contentsOf: part) == Data(repeating: 2, count: 12), "ignored range appended instead of restarting")
        print("PASS: HTTP range start/end/total, oversized and short body, adjacent segment preservation, 200 restart")
    }

    static func transferChecks(at root: URL) async throws {
        let fm = FileManager.default
        let revision = String(repeating: "a", count: 40)
        let payload = Data("abcdefghijkl".utf8)
        // A completed internal staging name may survive a crash, but its existence is
        // insufficient proof that it is complete. Resume must repair short/empty residue.
        for stagedLength in [0, 3, 12] {
            let destination = root.appendingPathComponent("staged-\(stagedLength)")
            let identity = ResumableDownloader.DownloadIdentity(repo: "fixture/repo", revision: revision, path: "model.bin", size: 12)
            let transfer = destination.appendingPathComponent(".transfers/" + identity.key)
            try fm.createDirectory(at: transfer, withIntermediateDirectories: true)
            try payload.prefix(stagedLength).write(to: transfer.appendingPathComponent("model.bin"))
            let prior = Data("unrelated final".utf8)
            try prior.write(to: destination.appendingPathComponent("model.bin"))
            SyntheticTransferProtocol.reset(payload, etag: "\"strong\"")
            let file = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/repo", revision: revision, filePath: "model.bin", expectedSize: 12, destDir: destination, token: nil) { _, _ in }
            try ModelSetupChecks.require(try Data(contentsOf: file) == payload, "completed staging repair publishes full bytes")
            try ModelSetupChecks.require(SyntheticTransferProtocol.requests.count == (stagedLength == 12 ? 0 : 1), "invalid staging resumes transfer; valid staging reuses bytes")
            let preserved = try fm.contentsOfDirectory(at: transfer, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("previous-") }
            try ModelSetupChecks.require(preserved.count == 1 && (try Data(contentsOf: preserved[0])) == prior, "staging repair preserves unrelated final bytes")
        }
        print("PASS: empty/short completed staging resumes, valid staging reused, previous final preserved")
        for validator in ["", "W/\"weak\"", "Tue, 1 Jan 2000", "\"strong\""] {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let identity = ResumableDownloader.DownloadIdentity(repo: "fixture/repo", revision: revision, path: "model.bin", size: 12)
            let transfer = destination.appendingPathComponent(".transfers/" + identity.key)
            try fm.createDirectory(at: transfer, withIntermediateDirectories: true)
            try (payload.prefix(4) + Data(repeating: 0xff, count: 4)).write(to: transfer.appendingPathComponent("model.bin.part"))
            try JSONEncoder().encode(ResumableDownloader.PartMeta(version: ResumableDownloader.sidecarVersion, etag: validator, durableLength: 4)).write(to: transfer.appendingPathComponent("model.bin.part.meta"))
            try Data("legacy".utf8).write(to: destination.appendingPathComponent("model.bin.part"))
            SyntheticTransferProtocol.reset(payload, etag: "\"strong\"")
            let file = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/repo", revision: revision, filePath: "model.bin", expectedSize: 12, destDir: destination, token: nil) { _, _ in }
            try ModelSetupChecks.require(try Data(contentsOf: file) == payload, "resumed final bytes")
            let requests = SyntheticTransferProtocol.requests
            try ModelSetupChecks.require(requests.count == 1 && (requests[0].value(forHTTPHeaderField: "Range") != nil) == (validator == "\"strong\""), "resume requires strong validator")
            if validator == "\"strong\"" { try ModelSetupChecks.require(requests[0].value(forHTTPHeaderField: "Range") == "bytes=4-", "uncredited tail is truncated before resume") }
            try ModelSetupChecks.require(try Data(contentsOf: destination.appendingPathComponent("model.bin.part")) == Data("legacy".utf8), "unidentified legacy partial preserved")
            _ = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/repo", revision: revision, filePath: "model.bin", expectedSize: 12, destDir: destination, token: nil) { _, _ in }
            try ModelSetupChecks.require(SyntheticTransferProtocol.requests.count == 1, "verified receipt reuses final")
            let changed = Data("ABCDEFGHIJKL".utf8)
            SyntheticTransferProtocol.reset(changed, etag: nil)
            _ = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/other", revision: revision, filePath: "sub/model.bin", expectedSize: 12, destDir: destination, token: nil) { _, _ in }
            try ModelSetupChecks.require(try Data(contentsOf: file) == changed && SyntheticTransferProtocol.requests.count == 1, "same basename and size cannot cross sources")
            try Data(repeating: 0, count: 12).write(to: file)
            _ = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/other", revision: revision, filePath: "sub/model.bin", expectedSize: 12, destDir: destination, token: nil) { _, _ in }
            try ModelSetupChecks.require(try Data(contentsOf: file) == changed && SyntheticTransferProtocol.requests.count == 2, "corrupted final is not accepted by size")
        }
        try ResumableDownloader.checkChunkMaps()
        print("PASS: complete transfer flow with synthetic transport; source identity, receipts, strong/no/weak validators, same-size corruption, preserved legacy partials")
        try await chunkedProbeChecks(at: root)
        try await sequentialCheckpointChecks(at: root)
        try await permanentErrorChecks(at: root)
        try await consumedTransferChecks(at: root)
        try await publishedDigestChecks(at: root)
        try await privateStagingChecks(at: root)
    }

    /// LoRA URL import staging: a permanent failure leaves nothing; a
    /// cancelled import keeps its partial under digest names only (no repository or file name
    /// in any name or byte), and the same URL resumes it; old readable folders are swept.
    static func privateStagingChecks(at root: URL) async throws {
        let fm = FileManager.default
        let repo = "fixture-owner/secret-repo", file = "secret-adapter.safetensors"
        let revision = String(repeating: "b", count: 40)
        let body = payload(1 << 20)
        let imports = root.appendingPathComponent("url-import-" + UUID().uuidString)
        let staging = imports.appendingPathComponent(ResumableDownloader.privateStagingName(repo: repo, revision: revision))
        func download(_ expected: String? = nil) async throws -> URL {
            try await ResumableDownloader.downloadSingleFile(repoId: repo, revision: revision, filePath: file, expectedSize: Int64(body.count),
                destDir: staging, token: nil, retainTransferState: false, expectedSHA256: expected, privateNames: true) { _, _ in }
        }
        func everything() -> [URL] { (fm.enumerator(at: imports, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? [] }
        // Permanent failures: a client HTTP error, then bytes that differ from the published digest.
        for permanent in ["http", "checksum"] {
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            if permanent == "http" { SyntheticTransferProtocol.set(get: 404) }
            do { _ = try await download(permanent == "checksum" ? String(repeating: "0", count: 64) : nil) } catch {}
            ResumableDownloader.sweepPrivateStaging(at: imports)
            try ModelSetupChecks.require(!fm.fileExists(atPath: imports.path),
                "permanent \(permanent) failure left URL-import staging: \(everything().map(\.lastPathComponent))")
        }
        // An earlier build's readable folder is swept.
        // Name exactly as the previous build's stagingKey produced it ('/' and '@' became '-').
        let legacy = imports.appendingPathComponent("fixture-owner-secret-repo-main")
        try fm.createDirectory(at: legacy.appendingPathComponent(".transfers"), withIntermediateDirectories: true)
        try Data(repo.utf8).write(to: legacy.appendingPathComponent(".transfers/source.json"))
        // Cancel mid-transfer: the partial stays, named only by digests.
        SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
        SyntheticTransferProtocol.set(stall: 4096)
        let transfer = Task { try await download() }
        for _ in 0..<250 where !everything().contains(where: { $0.pathExtension == "part" && ((try? Data(contentsOf: $0))?.count ?? 0) == 4096 }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        transfer.cancel()
        _ = try? await transfer.value
        ResumableDownloader.sweepPrivateStaging(at: imports)
        try ModelSetupChecks.require(!fm.fileExists(atPath: legacy.path), "readable staging folder of an earlier build survived the sweep")
        let kept = everything()
        try ModelSetupChecks.require(kept.contains { $0.pathExtension == "part" }, "cancelled URL import lost its partial")
        for url in kept {
            let data = (try? Data(contentsOf: url)) ?? Data()
            for secret in ["secret", "fixture-owner"] {
                try ModelSetupChecks.require(!url.path.dropFirst(imports.path.count).contains(secret) && data.range(of: Data(secret.utf8)) == nil,
                    "URL-import staging names the source: \(url.lastPathComponent)")
            }
        }
        // The same URL again resumes from the kept bytes.
        SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
        let done = try await download()
        let requests = SyntheticTransferProtocol.requests.filter { $0.httpMethod != "HEAD" }
        try ModelSetupChecks.require(requests.count == 1 && requests[0].value(forHTTPHeaderField: "Range") == "bytes=4096-"
            && (try Data(contentsOf: done)) == body, "second import of the same URL did not resume")
        try fm.removeItem(at: done)
        ResumableDownloader.sweepPrivateStaging(at: imports)
        try ModelSetupChecks.require(!fm.fileExists(atPath: imports.path), "completed URL import left staging")
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        // The sweep never acts through a link: neither a linked staging root nor a linked
        // parent (the LoRAs folder) lets it touch the target's folders.
        let foreign = root.appendingPathComponent("foreign-" + UUID().uuidString)
        for name in ["Photos", "Project", String(repeating: "a", count: 64)] {
            try fm.createDirectory(at: foreign.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("keep".utf8).write(to: foreign.appendingPathComponent("Photos/keep.txt"))
        let linkedRootParent = root.appendingPathComponent("loras-" + UUID().uuidString)
        try fm.createDirectory(at: linkedRootParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedRootParent.appendingPathComponent(".url-import"), withDestinationURL: foreign)
        // Linked parent: LoRAs -> elsewhere, whose real .url-import holds another program's folders.
        let linkedParent = root.appendingPathComponent("loras-link-" + UUID().uuidString)
        let realParent = root.appendingPathComponent("loras-real-" + UUID().uuidString)
        let elsewhere = realParent.appendingPathComponent(".url-import")
        for name in ["Photos", String(repeating: "b", count: 64)] {
            try fm.createDirectory(at: elsewhere.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data("keep".utf8).write(to: elsewhere.appendingPathComponent("Photos/keep.txt"))
        try fm.createSymbolicLink(at: linkedParent, withDestinationURL: realParent)
        let before = try fm.contentsOfDirectory(atPath: foreign.path).sorted()
        let beforeElsewhere = try fm.contentsOfDirectory(atPath: elsewhere.path).sorted()
        ResumableDownloader.sweepPrivateStaging(at: linkedRootParent.appendingPathComponent(".url-import"))
        ResumableDownloader.sweepPrivateStaging(at: linkedParent.appendingPathComponent(".url-import"))
        try ModelSetupChecks.require(try fm.contentsOfDirectory(atPath: foreign.path).sorted() == before
            && fm.fileExists(atPath: foreign.appendingPathComponent("Photos/keep.txt").path)
            && (try fm.contentsOfDirectory(atPath: elsewhere.path).sorted()) == beforeElsewhere
            && fm.fileExists(atPath: elsewhere.appendingPathComponent("Photos/keep.txt").path),
            "URL-import sweep deleted folders through a symbolic link")
        // Only provable earlier-build staging is removed recursively: a readable name of the old
        // sanitized form holding nothing but downloader bookkeeping. Anything else survives.
        let mixedRoot = realParent.appendingPathComponent("mixed-import")
        for (folder, entry) in [("Photos", "keep.txt"), ("owner-repo-main", "notes.txt"), ("owner-model-abc", ".transfers")] {
            try fm.createDirectory(at: mixedRoot.appendingPathComponent(folder), withIntermediateDirectories: true)
            if entry == ".transfers" {
                try fm.createDirectory(at: mixedRoot.appendingPathComponent("\(folder)/.transfers"), withIntermediateDirectories: true)
                try Data("x".utf8).write(to: mixedRoot.appendingPathComponent("\(folder)/model.safetensors.part"))
            } else {
                try Data("keep".utf8).write(to: mixedRoot.appendingPathComponent("\(folder)/\(entry)"))
            }
        }
        ResumableDownloader.sweepPrivateStaging(at: mixedRoot)
        try ModelSetupChecks.require(fm.fileExists(atPath: mixedRoot.appendingPathComponent("Photos/keep.txt").path)
            && fm.fileExists(atPath: mixedRoot.appendingPathComponent("owner-repo-main/notes.txt").path),
            "URL-import sweep removed a folder that is not earlier-build staging")
        try ModelSetupChecks.require(!fm.fileExists(atPath: mixedRoot.appendingPathComponent("owner-model-abc").path),
            "URL-import sweep kept earlier-build staging")
        // A real root whose child is a link to a foreign folder: the link is not followed.
        let realRoot = realParent.appendingPathComponent("real-import")
        try fm.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: realRoot.appendingPathComponent("readable-name"), withDestinationURL: foreign.appendingPathComponent("Project"))
        ResumableDownloader.sweepPrivateStaging(at: realRoot)
        try ModelSetupChecks.require(fm.fileExists(atPath: foreign.appendingPathComponent("Project").path), "URL-import sweep followed a child link")
        // A transfer error names the file, never its digest.
        let shortRoot = root.appendingPathComponent("url-import-" + UUID().uuidString)
        let shortStaging = shortRoot.appendingPathComponent(ResumableDownloader.privateStagingName(repo: repo, revision: revision))
        SyntheticTransferProtocol.reset(body.prefix(1000), etag: "\"strong\"")
        var shown = ""
        do {
            _ = try await ResumableDownloader.downloadSingleFile(repoId: repo, revision: revision, filePath: file, expectedSize: Int64(body.count),
                destDir: shortStaging, token: nil, retainTransferState: false, privateNames: true) { _, _ in }
        } catch { shown = (error as? LocalizedError)?.errorDescription ?? "" }
        try ModelSetupChecks.require(shown.contains(file), "transfer error shows a digest instead of the file name: \(shown)")
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        print("PASS: URL-import staging: permanent failures leave nothing; a cancelled partial names no repository or file and resumes; old readable folders swept; linked roots/parents/children never followed; errors name the file")
    }

    /// The tree listing carries each LFS file's published SHA-256, and a download
    /// whose bytes do not match it is refused and not promoted.
    static func publishedDigestChecks(at root: URL) async throws {
        let revision = String(repeating: "a", count: 40)
        let body = Data("abcdefghijkl".utf8)
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let tree: [[String: Any]] = [["type": "file", "path": "adapter.safetensors", "size": 12, "lfs": ["oid": digest, "size": 12]],
                                     ["type": "file", "path": "README.md", "size": 3]]
        SyntheticTransferProtocol.reset(try JSONSerialization.data(withJSONObject: tree), etag: nil)
        URLProtocol.registerClass(SyntheticTransferProtocol.self) // the listing runs on URLSession.shared
        let listed = try await ResumableDownloader.listFiles(repoId: "fixture/adapter", revision: revision, subfolder: nil, token: nil)
        URLProtocol.unregisterClass(SyntheticTransferProtocol.self)
        try ModelSetupChecks.require(listed.map(\.sha256) == [digest, nil], "listing dropped the published SHA-256")
        let destination = root.appendingPathComponent(UUID().uuidString)
        for (expected, accepted) in [(String(repeating: "0", count: 64), false), (digest.uppercased(), true)] {
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            var refused = false
            do {
                _ = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/adapter", revision: revision, filePath: "adapter.safetensors",
                    expectedSize: 12, destDir: destination, token: nil, retainTransferState: false, expectedSHA256: expected) { _, _ in }
            } catch ResumableDownloadError.checksum { refused = true }
            let final = destination.appendingPathComponent("adapter.safetensors")
            try ModelSetupChecks.require(refused != accepted && FileManager.default.fileExists(atPath: final.path) == accepted
                && (!accepted || (try Data(contentsOf: final)) == body), "published SHA-256 not enforced")
        }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        print("PASS: listing carries the LFS SHA-256; mismatching bytes are refused and never promoted")
    }

    /// A download consumed at once (LoRA URL import) leaves no repository or file
    /// identity behind: no receipt, source.json, lock or copy of a replaced file.
    static func consumedTransferChecks(at root: URL) async throws {
        let destination = root.appendingPathComponent(UUID().uuidString)
        let body = Data("abcdefghijkl".utf8)
        for previous in [nil, Data("older".utf8)] {
            if let previous { try previous.write(to: destination.appendingPathComponent("adapter.safetensors")) }
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            let file = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/private-adapter", revision: String(repeating: "a", count: 40),
                filePath: "adapter.safetensors", expectedSize: 12, destDir: destination, token: nil, retainTransferState: false) { _, _ in }
            try ModelSetupChecks.require(try Data(contentsOf: file) == body, "consumed download bytes")
            let left = try FileManager.default.contentsOfDirectory(atPath: destination.path)
            try ModelSetupChecks.require(left == ["adapter.safetensors"], "consumed download left transfer bookkeeping: \(left.sorted())")
        }
        print("PASS: consumed one-shot download leaves only its file (no receipt, source identity, lock or replaced copy)")
    }

    /// Large deterministic payload; a prime-length pattern exposes any misplaced range.
    static func payload(_ size: Int) -> Data {
        let pattern = Data((0..<4093).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        var data = Data(capacity: size + pattern.count)
        while data.count < size { data.append(pattern) }
        return data.prefix(size)
    }

    /// A failed or unusable HEAD probe at resume keeps a sidecar-backed partial.
    static func chunkedProbeChecks(at root: URL) async throws {
        let fm = FileManager.default
        let revision = String(repeating: "c", count: 40)
        let size = (64 << 20) + 4096, credited = 1 << 20
        let body = payload(size)
        URLProtocol.registerClass(SyntheticTransferProtocol.self) // HEAD runs on URLSession.shared
        defer { URLProtocol.unregisterClass(SyntheticTransferProtocol.self) }
        func seed(_ destination: URL, savedTag: String) throws -> (part: URL, sidecar: URL) {
            let identity = ResumableDownloader.DownloadIdentity(repo: "fixture/chunked", revision: revision, path: "model.bin", size: Int64(size))
            let transfer = destination.appendingPathComponent(".transfers/" + identity.key)
            try fm.createDirectory(at: transfer, withIntermediateDirectories: true)
            let part = transfer.appendingPathComponent("model.bin.part"), sidecar = transfer.appendingPathComponent("model.bin.part.chunks")
            try (body.prefix(credited) + Data(count: size - credited)).write(to: part)
            let map = ResumableDownloader.ChunkSidecar(version: ResumableDownloader.sidecarVersion, etag: savedTag,
                chunks: [ResumableDownloader.ChunkState(start: 0, length: Int64(size), done: Int64(credited))])
            try JSONEncoder().encode(map).write(to: sidecar)
            return (part, sidecar)
        }
        func download(_ destination: URL) async throws -> URL {
            try await ResumableDownloader.downloadSingleFile(repoId: "fixture/chunked", revision: revision, filePath: "model.bin",
                expectedSize: Int64(size), destDir: destination, token: nil) { _, _ in }
        }
        // Offline after wake, a server error and an answer without a strong ETag prove nothing
        // about range support; the credited megabyte must survive for the next attempt.
        for (head, tag) in [(-1, "\"strong\""), (503, "\"strong\""), (nil, "W/\"weak\""), (nil, nil)] as [(Int?, String?)] {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let (part, sidecar) = try seed(destination, savedTag: "\"strong\"")
            let partBefore = try Data(contentsOf: part), sidecarBefore = try Data(contentsOf: sidecar)
            SyntheticTransferProtocol.reset(body, etag: tag)
            SyntheticTransferProtocol.set(head: head)
            var failed = false
            do { _ = try await download(destination) } catch { failed = true }
            try ModelSetupChecks.require(failed, "inconclusive HEAD probe restarted a chunked download")
            try ModelSetupChecks.require(SyntheticTransferProtocol.requests.allSatisfy { $0.httpMethod == "HEAD" }, "inconclusive HEAD probe fetched payload")
            try ModelSetupChecks.require(try Data(contentsOf: part) == partBefore && (try Data(contentsOf: sidecar)) == sidecarBefore,
                "inconclusive HEAD probe discarded the partial or its chunk map")
            // The next attempt with a matching answer resumes after the credited bytes.
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            let file = try await download(destination)
            let gets = SyntheticTransferProtocol.requests.filter { $0.httpMethod != "HEAD" }
            try ModelSetupChecks.require(gets.count == 1 && gets[0].value(forHTTPHeaderField: "Range") == "bytes=\(credited)-\(size - 1)",
                "chunked resume did not continue after credited bytes")
            try ModelSetupChecks.require(try Data(contentsOf: file) == body, "resumed chunked bytes")
            try fm.removeItem(at: destination)
        }
        // A definite client error to the probe (token revoked, file removed) is reported as the
        // same HTTP error a fresh download gives, not "ended early"; the partial stays on disk.
        for status in [401, 404] {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let (part, sidecar) = try seed(destination, savedTag: "\"strong\"")
            let partBefore = try Data(contentsOf: part), sidecarBefore = try Data(contentsOf: sidecar)
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            SyntheticTransferProtocol.set(head: status)
            var reported: Int?
            do { _ = try await download(destination) } catch ResumableDownloadError.http(let code, _) { reported = code } catch {}
            try ModelSetupChecks.require(reported == status, "HEAD \(status) on resume was not reported as that HTTP error")
            try ModelSetupChecks.require(SyntheticTransferProtocol.requests.allSatisfy { $0.httpMethod == "HEAD" }
                && (try Data(contentsOf: part)) == partBefore && (try Data(contentsOf: sidecar)) == sidecarBefore,
                "HEAD \(status) on resume changed the partial")
            try fm.removeItem(at: destination)
        }
        // A segment answered with the whole file (200: Range ignored by a proxy or edge) while
        // chunks are credited keeps the partial; the next attempt resumes after them.
        do {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let (part, sidecar) = try seed(destination, savedTag: "\"strong\"")
            // The attempt re-persists the map; JSONEncoder key order varies, so compare content
            // (validator and credited chunks; the whole-file streak is meant to change).
            func map() -> String? {
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                return (try? Data(contentsOf: sidecar)).flatMap { try? JSONDecoder().decode(ResumableDownloader.ChunkSidecar.self, from: $0) }
                    .map { ResumableDownloader.ChunkSidecar(version: $0.version, etag: $0.etag, chunks: $0.chunks) }
                    .flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            }
            let partBefore = try Data(contentsOf: part), mapBefore = map()
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            SyntheticTransferProtocol.ignoringRanges()
            var outcome = "completed"
            do { _ = try await download(destination) } catch { outcome = "\(error)" }
            try ModelSetupChecks.require(outcome.hasPrefix("incomplete") && (try? Data(contentsOf: part)) == partBefore && mapBefore != nil && map() == mapBefore,
                "segment 200 discarded a credited chunked partial (\(outcome))")
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            let file = try await download(destination)
            let gets = SyntheticTransferProtocol.requests.filter { $0.httpMethod != "HEAD" }
            try ModelSetupChecks.require(gets.count == 1 && gets[0].value(forHTTPHeaderField: "Range") == "bytes=\(credited)-\(size - 1)"
                && (try Data(contentsOf: file)) == body, "resume after a segment 200 did not continue the credited chunks")
            try fm.removeItem(at: destination)
        }
        // Escape hatch for a path that ignores Range for good: three attempts in a row that end
        // with a whole-file answer and add no byte fall back to the single stream (a); fewer
        // keep the partial and resume normally (b); see the sequences below for what counts.
        do {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let (part, _) = try seed(destination, savedTag: "\"strong\"")
            for attempt in 1...2 {
                SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
                SyntheticTransferProtocol.ignoringRanges()
                var outcome = "completed"
                do { _ = try await download(destination) } catch { outcome = "\(error)" }
                try ModelSetupChecks.require(outcome.hasPrefix("incomplete") && fm.fileExists(atPath: part.path),
                    "whole-file answer \(attempt) of 2 did not keep the partial (\(outcome))")
            }
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            SyntheticTransferProtocol.ignoringRanges()
            let file = try await download(destination)
            let ranged = SyntheticTransferProtocol.requests.filter { $0.httpMethod != "HEAD" && $0.value(forHTTPHeaderField: "Range") == nil }
            try ModelSetupChecks.require(!ranged.isEmpty && (try Data(contentsOf: file)) == body,
                "third whole-file answer in a row did not fall back to the single stream")
            try fm.removeItem(at: destination)
        }
        do {
            let destination = root.appendingPathComponent(UUID().uuidString)
            _ = try seed(destination, savedTag: "\"strong\"")
            for _ in 1...2 {
                SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
                SyntheticTransferProtocol.ignoringRanges()
                _ = try? await download(destination)
            }
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            let file = try await download(destination)
            let gets = SyntheticTransferProtocol.requests.filter { $0.httpMethod != "HEAD" }
            try ModelSetupChecks.require(gets.count == 1 && gets[0].value(forHTTPHeaderField: "Range") == "bytes=\(credited)-\(size - 1)"
                && (try Data(contentsOf: file)) == body, "two whole-file answers discarded the partial")
            try fm.removeItem(at: destination)
        }
        // Count semantics on one seeded partial (no backoff: 404 is permanent, never retried).
        // "S" = 200 that is the same file (If-Range ETag, full length), "E" = 200 with another
        // ETag, "L" = 200 with another length (a proxy page), "N" = 404, "P" = real progress
        // (a 206 stalls after 8 MiB and the attempt is cancelled), "R" = normal ranged answers.
        func run(_ steps: String) async throws -> [String] {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let (part, _) = try seed(destination, savedTag: "\"strong\"")
            defer { try? fm.removeItem(at: destination) }
            var outcomes: [String] = []
            for step in steps {
                SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
                switch step {
                case "S": SyntheticTransferProtocol.ignoringRanges()
                case "E": SyntheticTransferProtocol.ignoringRanges(etag: "\"proxy\"")
                case "L": SyntheticTransferProtocol.ignoringRanges(length: 512)
                case "N": SyntheticTransferProtocol.set(get: 404)
                case "P": SyntheticTransferProtocol.set(stall: 8 << 20)
                default: break
                }
                if step == "P" {
                    let moved = Locked(false)
                    let transfer = Task { try await ResumableDownloader.downloadSingleFile(repoId: "fixture/chunked",
                        revision: String(repeating: "c", count: 40), filePath: "model.bin", expectedSize: Int64(size),
                        destDir: destination, token: nil) { fraction, _ in if fraction > 0.05 { moved.set(true) } } }
                    for _ in 0..<500 where !moved.get() { try await Task.sleep(for: .milliseconds(20)) }
                    transfer.cancel()
                    _ = try? await transfer.value
                    outcomes.append(moved.get() ? "progress" : "no-progress")
                    continue
                }
                var outcome = "completed"
                do { _ = try await download(destination) } catch ResumableDownloadError.http(let code, _) { outcome = "http\(code)" }
                    catch { outcome = "\(error)".hasPrefix("incomplete") ? "kept" : "\(error)" }
                let fallback = SyntheticTransferProtocol.requests.contains { $0.httpMethod != "HEAD" && $0.value(forHTTPHeaderField: "Range") == nil }
                if outcome == "completed" { outcome = fallback ? "fallback" : "resumed" }
                if outcome != "fallback" && outcome != "resumed" && !fm.fileExists(atPath: part.path) { outcome += "-lost" }
                outcomes.append(outcome)
            }
            return outcomes
        }
        let errorsInBetween = try await run("NSSNS")
        try ModelSetupChecks.require(errorsInBetween == ["http404", "kept", "kept", "http404", "fallback"],
            "errors inside the loop counted or reset the whole-file streak: \(errorsInBetween)")
        let progressInBetween = try await run("SSPS")
        try ModelSetupChecks.require(progressInBetween == ["kept", "kept", "progress", "kept"],
            "progress did not reset the whole-file streak: \(progressInBetween)")
        let otherAnswers = try await run("EEELLLR")
        try ModelSetupChecks.require(otherAnswers == ["kept", "kept", "kept", "kept", "kept", "kept", "resumed"],
            "a 200 that is not the same file counted toward the fallback: \(otherAnswers)")
        // A corrupt whole-file count decodes clamped (0...3); a non-integer is ignored, not fatal
        // to the map. Asserted on the decode first, so the old code fails here instead of trapping.
        for (raw, expected) in [("\(Int.max)", 3), ("-5", 0), ("\"x\"", 0), ("2.5", 0), ("2", 2)] {
            let json = "{\"version\":\(ResumableDownloader.sidecarVersion),\"etag\":\"\\\"strong\\\"\",\"chunks\":[{\"start\":0,\"length\":\(size),\"done\":\(credited)}],\"wholeFileAnswers\":\(raw)}"
            let decoded = try? JSONDecoder().decode(ResumableDownloader.ChunkSidecar.self, from: Data(json.utf8))
            try ModelSetupChecks.require(decoded?.chunks.first?.done == Int64(credited) && (decoded?.wholeFileAnswers ?? 0) == expected,
                "whole-file count \(raw) decoded as \(String(describing: decoded?.wholeFileAnswers)) (map kept: \(decoded != nil))")
        }
        do {
            let destination = root.appendingPathComponent(UUID().uuidString)
            let (_, sidecar) = try seed(destination, savedTag: "\"strong\"")
            var map = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as! [String: Any]
            map["wholeFileAnswers"] = Int.max
            try JSONSerialization.data(withJSONObject: map).write(to: sidecar)
            SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
            SyntheticTransferProtocol.ignoringRanges()
            let file = try await download(destination)   // saturated count: falls back, no overflow
            try ModelSetupChecks.require((try Data(contentsOf: file)) == body, "saturated whole-file count did not finish the download")
            try fm.removeItem(at: destination)
        }
        // A definite answer naming another revision still starts a fresh map over the partial.
        let destination = root.appendingPathComponent(UUID().uuidString)
        _ = try seed(destination, savedTag: "\"previous\"")
        SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
        let file = try await download(destination)
        let gets = SyntheticTransferProtocol.requests.filter { $0.httpMethod != "HEAD" }
        try ModelSetupChecks.require(gets.count == 1 && gets[0].value(forHTTPHeaderField: "Range") == "bytes=0-\(size - 1)"
            && (try Data(contentsOf: file)) == body, "changed revision reused stale chunks")
        try fm.removeItem(at: destination)
        print("PASS: failed/5xx/weak/missing HEAD validator or a segment 200 keeps chunked partial and map; HEAD 401/404 reported as HTTP error, partial kept; third same-file whole answer in a row falls back, two do not, errors and other 200s never count, progress resets; matching answer resumes; changed revision restarts")
    }

    /// Sequential progress becomes durable during the first attempt.
    static func sequentialCheckpointChecks(at root: URL) async throws {
        let fm = FileManager.default
        let revision = String(repeating: "d", count: 40)
        let size = 48 << 20, written = 40 << 20
        let body = payload(size)
        let destination = root.appendingPathComponent(UUID().uuidString)
        let identity = ResumableDownloader.DownloadIdentity(repo: "fixture/sequential", revision: revision, path: "model.bin", size: Int64(size))
        let transfer = destination.appendingPathComponent(".transfers/" + identity.key)
        try fm.createDirectory(at: transfer, withIntermediateDirectories: true)
        do {
            let url = URL(string: "https://example.invalid/model")!
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let task = session.dataTask(with: url) // never resumed: the stream is driven directly
            let stream = StreamToFileDelegate(partURL: transfer.appendingPathComponent("model.bin.part"),
                metaURL: transfer.appendingPathComponent("model.bin.part.meta"), requestedOffset: 0,
                expectedSize: Int64(size), repoId: "fixture", onFileBytes: { _ in })
            stream.urlSession(session, dataTask: task, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["ETag": "\"strong\"", "Content-Length": String(size)])!) { _ in }
            stream.urlSession(session, dataTask: task, didReceive: body.prefix(written))
            // Simulated kill: didCompleteWithError never runs for this attempt.
        }
        SyntheticTransferProtocol.reset(body, etag: "\"strong\"")
        let file = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/sequential", revision: revision, filePath: "model.bin",
            expectedSize: Int64(size), destDir: destination, token: nil) { _, _ in }
        let requests = SyntheticTransferProtocol.requests
        try ModelSetupChecks.require(requests.count == 1 && requests[0].value(forHTTPHeaderField: "Range") == "bytes=\(written)-"
            && requests[0].value(forHTTPHeaderField: "If-Range") == "\"strong\"", "killed sequential download restarted from zero")
        try ModelSetupChecks.require(try Data(contentsOf: file) == body, "resumed sequential bytes")
        try fm.removeItem(at: destination)
        print("PASS: sequential partial survives a kill during its first attempt and resumes from the checkpoint")
    }

    /// A client error is reported at once, not after six backoff rounds.
    static func permanentErrorChecks(at root: URL) async throws {
        let revision = String(repeating: "e", count: 40)
        SyntheticTransferProtocol.reset(Data("abcdefghijkl".utf8), etag: "\"strong\"")
        SyntheticTransferProtocol.set(get: 404)
        let started = Date()
        var status: Int?
        do {
            _ = try await ResumableDownloader.downloadSingleFile(repoId: "fixture/missing", revision: revision, filePath: "model.bin",
                expectedSize: 12, destDir: root.appendingPathComponent(UUID().uuidString), token: nil) { _, _ in }
        } catch ResumableDownloadError.http(let code, _) { status = code }
        try ModelSetupChecks.require(status == 404 && SyntheticTransferProtocol.requests.count == 1 && Date().timeIntervalSince(started) < 1.5,
            "permanent HTTP error was retried with backoff")
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        print("PASS: client HTTP error surfaces after one request")
    }
}

final class SyntheticTransferProtocol: URLProtocol, @unchecked Sendable {
    private static let mutex = NSLock()
    nonisolated(unsafe) private static var body = Data()
    nonisolated(unsafe) private static var tag: String?
    nonisolated(unsafe) private static var received: [URLRequest] = []
    nonisolated(unsafe) private static var failure: URLError?
    /// HEAD probe outcome: nil answers with the ETag, -1 fails offline, otherwise that HTTP status.
    nonisolated(unsafe) private static var headOutcome: Int?
    /// Every GET answers with this HTTP status and no body.
    nonisolated(unsafe) private static var getStatus: Int?
    /// GETs ignore Range and answer 200 with the whole body (a proxy without range support).
    nonisolated(unsafe) private static var ignoreRange = false
    /// With ignoreRange: the 200's ETag / a short body of this length (a proxy's own page).
    nonisolated(unsafe) private static var wholeFileTag: String?
    nonisolated(unsafe) private static var wholeFileLength: Int?
    /// GET bodies stop after this many bytes and never finish (a stalled transfer).
    nonisolated(unsafe) private static var stallAfter: Int?
    static var requests: [URLRequest] { mutex.lock(); defer { mutex.unlock() }; return received }
    static func reset(_ data: Data, etag: String?) { mutex.lock(); defer { mutex.unlock() }; body = data; tag = etag; received = []; failure = nil; headOutcome = nil; getStatus = nil; stallAfter = nil; ignoreRange = false; wholeFileTag = nil; wholeFileLength = nil }
    static func ignoringRanges(etag: String? = nil, length: Int? = nil) { mutex.lock(); defer { mutex.unlock() }; ignoreRange = true; wholeFileTag = etag; wholeFileLength = length }
    static func offline() { mutex.lock(); defer { mutex.unlock() }; received = []; failure = URLError(.notConnectedToInternet) }
    static func set(head: Int? = nil, get: Int? = nil, stall: Int? = nil) { mutex.lock(); defer { mutex.unlock() }; headOutcome = head; getStatus = get; stallAfter = stall }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.mutex.lock(); Self.received.append(request); let body = Self.body; let tag = Self.tag; let failure = Self.failure
        let head = Self.headOutcome, getStatus = Self.getStatus, stall = Self.stallAfter, ignoreRange = Self.ignoreRange
        let wholeFileTag = Self.wholeFileTag, wholeFileLength = Self.wholeFileLength; Self.mutex.unlock()
        if let failure { client?.urlProtocol(self, didFailWithError: failure); return }
        var headers = ["Content-Length": String(body.count)]
        if let tag { headers["ETag"] = tag }
        if request.httpMethod == "HEAD" {
            if head == -1 { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: head ?? 200, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if let getStatus {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: getStatus, httpVersion: nil, headerFields: ["Content-Length": "0"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var status = 200, data = body
        if ignoreRange, request.value(forHTTPHeaderField: "Range") != nil {
            if let wholeFileTag { headers["ETag"] = wholeFileTag }
            if let wholeFileLength { data = Data(repeating: 0x3c, count: wholeFileLength); headers["Content-Length"] = String(wholeFileLength) }
        }
        if !ignoreRange, let range = request.value(forHTTPHeaderField: "Range"), request.value(forHTTPHeaderField: "If-Range") == tag {
            let bounds = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2, let start = Int(bounds[0]), start < body.count {
                let end = bounds[1].isEmpty ? body.count - 1 : min(Int(bounds[1]) ?? body.count - 1, body.count - 1)
                status = 206; data = body.subdata(in: start..<(end + 1))
                headers["Content-Range"] = "bytes \(start)-\(end)/\(body.count)"
                headers["Content-Length"] = String(data.count)
            }
        }
        // A declared type stops URLSession from holding a short stalled body back for sniffing.
        if stall != nil { headers["Content-Type"] = "application/json" }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        if let stall { client?.urlProtocol(self, didLoad: data.prefix(stall)); return }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension ResumableDownloader {
    static func checkChunkMaps() throws {
        let good = [ChunkState(start: 0, length: 4, done: 4), ChunkState(start: 4, length: 8, done: 1)]
        try ModelSetupChecks.require(validCoverage(good, total: 12), "valid chunk coverage")
        for bad in [[ChunkState(start: 0, length: 12, done: 13)], [ChunkState(start: 1, length: 11, done: 0)], [ChunkState(start: 0, length: 4, done: 0), ChunkState(start: 3, length: 9, done: 0)], [ChunkState(start: 0, length: Int64.max, done: 0)]] {
            try ModelSetupChecks.require(!validCoverage(bad, total: 12), "invalid chunk coverage")
        }
    }
}

/// A value shared with a @Sendable progress callback.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Value) { lock.lock(); defer { lock.unlock() }; value = newValue }
}

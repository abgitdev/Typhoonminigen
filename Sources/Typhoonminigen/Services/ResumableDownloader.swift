import Foundation
import CryptoKit

// Resumable HuggingFace downloader.
//
// The engine's downloaders (swift-transformers HubApi + Flux2ModelDownloader) fetch each file
// into a URLSession whole-file TEMP and only move it on completion — so a cancel / app-quit /
// network stall mid-file throws away ALL in-flight bytes (a 4 GB encoder restarts from 0).
//
// This downloader STREAMS bytes straight to a `<name>.part` file on disk via an HTTP `Range`
// request, so an interruption keeps what it already got and the next attempt continues from the
// exact offset — even across an app restart (the `.part` is persistent). It also auto-retries a
// stalled connection (60 s idle timeout → resume). Files land FLAT (basename) in `destDir`.
//
// Xet note: HF's `/resolve/` URL serves Xet-backed files as plain bytes via the xet-bridge CDN
// WITH `Accept-Ranges: bytes` — so plain HTTP Range works for LFS and Xet alike. The native
// xet/CAS protocol is deliberately not used (it doesn't support naive byte-range resume).

enum ResumableDownloadError: LocalizedError {
    case badURL(String)
    case http(Int, String)        // status code, repo id
    case incomplete(String)       // file name
    case badHeader(String)        // file name — remote safetensors header unreadable
    case checksum(String)         // file name — bytes differ from the published SHA-256

    var errorDescription: String? {
        switch self {
        case .badURL(let u): return L10n.tr("Bad download URL: \(u)")
        case .http(let code, let repo):
            switch code {
            case 401, 403:
                return L10n.tr("Access denied (HTTP \(code)) for \(repo) — it's gated. Check your HuggingFace token and that you accepted the model's license on its page.")
            case 404:
                return L10n.tr("Not found (HTTP 404): \(repo).")
            default:
                return L10n.tr("Download failed (HTTP \(code)) for \(repo).")
            }
        case .incomplete(let f):
            return L10n.tr("Download of \(f) ended early — it will resume on the next attempt.")
        case .badHeader(let f):
            return L10n.tr("Couldn't read the safetensors header of \(f) — it may not be a safetensors file.")
        case .checksum(let f):
            return L10n.tr("Integrity check failed for \(f). Resume to download this file again.")
        }
    }
}

struct HTTPByteRange: Equatable {
    let start: Int64
    let end: Int64
    let total: Int64
    init?(_ header: String?) {
        guard let header, header.hasPrefix("bytes ") else { return nil }
        let parts = header.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { return nil }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, end < total else { return nil }
        self.start = start; self.end = end; self.total = total
    }
}

enum ResumableDownloader {
    struct RemoteFile: Sendable { let path: String; let size: Int64; var sha256: String? = nil }

    // MARK: File list (HF tree API)

    static func listFiles(repoId: String, revision: String, subfolder: String?, token: String?) async throws -> [RemoteFile] {
        try AppRuntime.requireExternalExecution()
        let url = try sourceURL(repoId: repoId, revision: revision, filePath: subfolder ?? "", action: "tree", api: true)
        var req = URLRequest(url: url)
        if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await URLSession.shared.data(for: req, delegate: AuthRedirectStripper.shared)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw ResumableDownloadError.http(code, repoId) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        return json.compactMap { item in
            guard (item["type"] as? String) == "file", let path = item["path"] as? String else { return nil }
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            // LFS files publish their SHA-256 (lfs.oid); downloadSingleFile can enforce it.
            let oid = (item["lfs"] as? [String: Any])?["oid"] as? String
            let sha256 = oid.flatMap { $0.count == 64 && $0.allSatisfy(\.isHexDigit) ? $0.lowercased() : nil }
            return RemoteFile(path: path, size: size, sha256: sha256)
        }
    }

    // MARK: Single named file

    /// Download ONE file of `repoId` into `destDir` (flat basename) with Range resume, retries
    /// and parallel chunks for large files. Returns the final file URL.
    /// `retainTransferState: false` is for a caller that consumes or verifies the file
    /// itself: on success no receipt (and no receipt hash), source identity, lock or
    /// replaced file is left in `destDir`.
    /// `privateNames` (user-chosen sources, the LoRA URL import): every name on disk is a
    /// digest of the source identity and no source.json is written, so a kept partial
    /// names no repository or file; a permanent failure (client HTTP error, published
    /// digest mismatch) removes the whole transfer, since nothing is left to resume.
    static func downloadSingleFile(
        repoId: String,
        revision: String,
        filePath: String,
        expectedSize: Int64,
        destDir: URL,
        token: String?,
        requireExistingDirectory: Bool = false,
        retainTransferState: Bool = true,
        expectedSHA256: String? = nil,
        privateNames: Bool = false,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        try AppRuntime.requireExternalExecution()
        if requireExistingDirectory {
            guard FileManager.default.fileExists(atPath: destDir.path) else { throw CocoaError(.fileNoSuchFile) }
        } else {
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        }
        guard StoredPath.isRelative(filePath), expectedSize >= 0, expectedSize < 1_000_000_000_000 else {
            throw ResumableDownloadError.badHeader("Invalid source identity")
        }
        let revision = try await resolvedRevision(repoId: repoId, revision: revision, token: token)
        let identity = DownloadIdentity(repo: repoId, revision: revision, path: filePath, size: expectedSize)
        let name = (filePath as NSString).lastPathComponent   // messages only when privateNames
        let storedName = privateNames ? identity.key : name
        let finalURL = try StoredPath.child(storedName, in: destDir)
        let transfers = try StoredPath.child(".transfers", in: destDir)
        let folder = try StoredPath.child(identity.key, in: transfers)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lockURL = destDir.appendingPathComponent(".download-" + storedName + ".lock")
        let lease = try StorageFileLock.acquire(at: lockURL, wait: false)
        defer { lease.unlock() }
        func discardTransfer() {
            try? FileManager.default.removeItem(at: folder)
            if (try? FileManager.default.contentsOfDirectory(atPath: transfers.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: transfers)
            }
            try? FileManager.default.removeItem(at: lockURL)
        }
        let receiptURL = folder.appendingPathComponent("receipt.json")
        if let data = try? Data(contentsOf: receiptURL),
           let receipt = try? JSONDecoder().decode(DownloadReceipt.self, from: data),
           receipt.source == identity, fileSize(finalURL) == receipt.length,
           (try? FileDigest.sha256(finalURL, cancellable: true)) == receipt.sha256 {
            onProgress(1.0, L10n.tr("Download complete"))
            return finalURL
        }
        // Legacy .part/.chunks files outside this identity-specific folder remain untouched.
        // A basename, a sanitized repository name and a matching length are not provenance.
        if !privateNames {
            try JSONEncoder().encode(identity).write(to: folder.appendingPathComponent("source.json"), options: .atomic)
        }
        let staged = folder.appendingPathComponent(storedName)
        // A crash after .part promotion can leave a completed staging name. Reuse only
        // regular, complete bytes; damaged owned staging must re-enter normal resume.
        if FileManager.default.fileExists(atPath: staged.path) {
            let attributes = try FileManager.default.attributesOfItem(atPath: staged.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw ResumableDownloadError.badHeader(name)
            }
            let length = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            if length <= 0 || (expectedSize > 0 && length != expectedSize) {
                try FileManager.default.removeItem(at: staged)
            }
        }
        if !FileManager.default.fileExists(atPath: staged.path) {
            do {
                try await downloadFile(repoId: repoId, revision: revision, filePath: filePath,
                                       expectedSize: expectedSize, finalURL: staged, token: token) { bytes in
                    report(bytes, expectedSize, name, onProgress)
                }
            } catch let error as ResumableDownloadError where privateNames {
                if isPermanent(error) { discardTransfer() }
                // Inner messages name the digest-named .part; the user knows the file by name.
                if case .incomplete = error { throw ResumableDownloadError.incomplete(name) }
                throw error
            }
        }
        let length = fileSize(staged)
        guard length > 0, expectedSize == 0 || length == expectedSize else {
            throw ResumableDownloadError.incomplete(name)
        }
        let digest = retainTransferState || expectedSHA256 != nil ? try FileDigest.sha256(staged, cancellable: true) : nil
        if let expectedSHA256, digest != expectedSHA256.lowercased() {
            // The repository's published digest identifies these bytes; never promote others.
            try? FileManager.default.removeItem(at: staged)
            if privateNames { discardTransfer() }
            throw ResumableDownloadError.checksum(name)
        }
        let receipt = retainTransferState ? digest.map { DownloadReceipt(source: identity, length: length, sha256: $0) } : nil
        // Preserve a pre-existing unverified final file. A crash at either rename is retryable:
        // staged bytes and the previous file stay in this transfer's owned directory.
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.moveItem(at: finalURL, to: folder.appendingPathComponent("previous-" + UUID().uuidString))
        }
        try FileManager.default.moveItem(at: staged, to: finalURL)
        if let receipt {
            try JSONEncoder().encode(receipt).write(to: receiptURL, options: .atomic)
        } else {
            // The repository and file names must not outlive the consumed download.
            discardTransfer()
        }
        onProgress(1.0, L10n.tr("Download complete"))
        return finalURL
    }

    /// Staging folder name for one user-chosen source (repository + revision as entered):
    /// a digest, so the folder names no repository; re-entering the same URL finds it again.
    static func privateStagingName(repo: String, revision: String) -> String {
        SHA256.hash(data: Data("\(repo)@\(revision)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Under a private staging root: remove empty folders, and the readable staging folders
    /// of earlier builds (whose partials cannot be resumed under the new names), then the root
    /// once empty. A readable folder is removed only when it is provably such staging: its
    /// name has the old sanitized form (letters, digits, '-', '_', '.', with the '-' that
    /// replaced '/' and '@') and it holds nothing but downloader bookkeeping, at least one
    /// item of which only the downloader writes (.transfers, .download-*.lock, *.part*).
    /// Never acts through a link: the root and its parent must be real directories with the
    /// root contained in the parent, only real child directories are removed, and empty
    /// folders go with rmdir(2), which refuses one that gained content meanwhile.
    static func sweepPrivateStaging(at root: URL) {
        let fm = FileManager.default
        func isRealDirectory(_ url: URL) -> Bool {
            (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
        }
        let parent = root.deletingLastPathComponent()
        guard isRealDirectory(parent), isRealDirectory(root),
              (try? StoredPath.child(root.lastPathComponent, in: parent)) != nil,
              let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        func isEarlierStaging(_ folder: URL) -> Bool {
            let name = folder.lastPathComponent
            guard !name.hasPrefix("."), name.contains("-"),
                  name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }),
                  let entries = try? fm.contentsOfDirectory(atPath: folder.path), !entries.isEmpty else { return false }
            func downloaderOnly(_ entry: String) -> Bool {
                entry == ".transfers" || (entry.hasPrefix(".download-") && entry.hasSuffix(".lock"))
                    || entry.hasSuffix(".part") || entry.hasSuffix(".part.chunks") || entry.hasSuffix(".part.meta")
            }
            // Bookkeeping is a `.transfers` folder plus regular files; a folder under any other
            // of these names, or a link, is not something the downloader left.
            func kind(_ entry: String) -> FileAttributeType? {
                (try? fm.attributesOfItem(atPath: folder.appendingPathComponent(entry).path))?[.type] as? FileAttributeType
            }
            return entries.contains(where: downloaderOnly)
                && entries.allSatisfy { entry in
                    entry == ".transfers" ? kind(entry) == .typeDirectory
                        : (downloaderOnly(entry) || entry.hasSuffix(".safetensors")) && kind(entry) == .typeRegular
                }
        }
        for folder in folders where isRealDirectory(folder) {
            let name = folder.lastPathComponent
            let digestNamed = name.count == 64 && name.allSatisfy { $0.isHexDigit && !$0.isUppercase }
            if !digestNamed, isEarlierStaging(folder) {
                try? fm.removeItem(at: folder)          // removes links inside, never their targets
            } else {
                _ = rmdir(folder.path)                  // fails, harmlessly, unless empty
            }
        }
        _ = rmdir(root.path)
    }

    struct DownloadIdentity: Codable, Equatable, Sendable {
        let repo: String
        let revision: String
        let path: String
        let size: Int64
        var key: String {
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            return SHA256.hash(data: try! encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }
    private struct DownloadReceipt: Codable { let source: DownloadIdentity; let length: Int64; let sha256: String }
    private static func sourceURL(repoId: String, revision: String, filePath: String = "", action: String = "resolve", api: Bool = false) throws -> URL {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let repo = repoId.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(repo.count), repo.allSatisfy({ StoredPath.isComponent(String($0)) && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              !revision.isEmpty, revision.utf8.count <= 512,
              filePath.isEmpty || StoredPath.isRelative(filePath) else { throw ResumableDownloadError.badURL("Invalid source path") }
        let encodedRevision = revision.addingPercentEncoding(withAllowedCharacters: allowed)!
        let suffix = filePath.isEmpty ? "" : "/" + filePath.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: allowed)! }.joined(separator: "/")
        guard let url = URL(string: "https://huggingface.co/" + (api ? "api/models/" : "") + repoId + "/" + action + "/" + encodedRevision + suffix) else { throw ResumableDownloadError.badURL("Invalid source path") }
        return url
    }
    private static func resolvedRevision(repoId: String, revision: String, token: String?) async throws -> String {
        let url = try sourceURL(repoId: repoId, revision: revision, action: "revision", api: true)
        if revision.count == 40, revision.allSatisfy(\.isHexDigit) { return revision.lowercased() }
        var request = URLRequest(url: url)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request, delegate: AuthRedirectStripper.shared)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sha = json["sha"] as? String, sha.count == 40, sha.allSatisfy(\.isHexDigit) else {
            throw ResumableDownloadError.badHeader("The source revision could not be confirmed")
        }
        return sha.lowercased()
    }

    /// Fetch JUST the safetensors JSON header of a remote file via HTTP Range (8-byte length
    /// prefix, then the header bytes) — the pre-flight compatibility gate reads tier/format
    /// from this without downloading the tensor data.
    static func fetchSafetensorsHeader(
        repoId: String, revision: String, filePath: String, token: String?
    ) async throws -> Data {
        let name = (filePath as NSString).lastPathComponent
        let prefix = try await fetchRange(repoId: repoId, revision: revision, filePath: filePath,
                                          from: 0, to: 7, token: token)
        guard prefix.count == 8 else { throw ResumableDownloadError.badHeader(name) }
        let headerLen = prefix.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }   // little-endian
        guard headerLen > 0, headerLen < 50_000_000 else {   // same sanity cap as the local inspector
            throw ResumableDownloadError.badHeader(name)
        }
        let header = try await fetchRange(repoId: repoId, revision: revision, filePath: filePath,
                                          from: 8, to: 8 + Int64(headerLen) - 1, token: token)
        guard header.count == Int(headerLen) else { throw ResumableDownloadError.badHeader(name) }
        return header
    }

    /// GET an absolute byte range of `/resolve/` content. Streams via AsyncBytes and stops as
    /// soon as it has the requested window, so a server that ignores Range (200, full body)
    /// costs only the skipped prefix — never a whole-file buffer.
    private static func fetchRange(
        repoId: String, revision: String, filePath: String,
        from: Int64, to: Int64, token: String?
    ) async throws -> Data {
        let url = try sourceURL(repoId: repoId, revision: revision, filePath: filePath)
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")

        // Same cross-host Authorization strip as the streaming delegates — this range GET
        // carries the token and follows the /resolve/ 302 to the CDN like everything else.
        try AppRuntime.requireExternalExecution()
        let (bytes, resp) = try await URLSession.shared.bytes(for: req, delegate: AuthRedirectStripper.shared)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        guard code == 206 || code == 200 else { throw ResumableDownloadError.http(code, repoId) }
        // Trust the ACTUAL range start, not the status code alone: the HF CDN has been seen
        // answering a Range request with the whole file as a 206 (Content-Range start 0) — see
        // StreamToFileDelegate. Blindly assuming a 206 body starts at `from` would shift the
        // header window by the 8-byte prefix and fail the pre-flight on a perfectly good file.
        var skip = Int(from)                          // 200 = body starts at byte 0
        if code == 206 {
            let start = contentRangeStart(http?.value(forHTTPHeaderField: "Content-Range"))
            let actualStart = start >= 0 ? start : from   // absent header → assume the echoed offset
            guard actualStart <= from else {              // body starts PAST the window → unusable
                throw ResumableDownloadError.badHeader((filePath as NSString).lastPathComponent)
            }
            skip = Int(from - actualStart)
        }
        let want = Int(to - from + 1)
        var data = Data()
        data.reserveCapacity(want)
        for try await byte in bytes {
            if skip > 0 { skip -= 1; continue }
            data.append(byte)
            if data.count >= want { break }           // dropping the sequence cancels the task
        }
        return data
    }

    // MARK: Shared transfer plumbing

    /// One URLSession recipe for BOTH transfer paths (sequential stream + every parallel
    /// segment), so a config change cannot reach one path and silently miss the other.
    /// 60 s idle timeout is what turns a stalled connection into a resume-retry; the 24 h
    /// resource ceiling covers multi-GB weights on slow links.
    private static func makeTransferSession(delegate: URLSessionDataDelegate) -> URLSession {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60          // idle/stall timeout → triggers a resume-retry
        cfg.timeoutIntervalForResource = 24 * 3600  // whole-file ceiling (multi-GB on slow links)
        cfg.waitsForConnectivity = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    /// Backoff before resuming after a transient failure (stall/timeout/drop) — shared by
    /// the sequential and the chunked retry loops.
    private static let retryBackoffNanos: UInt64 = 2_000_000_000

    /// Failures a repeated request cannot fix: a client HTTP status (except timeout and
    /// rate limit) or a full, read-only or forbidden destination. Both retry loops surface
    /// these at once instead of after six backoff rounds.
    private static func isPermanent(_ error: Error) -> Bool {
        if case ResumableDownloadError.http(let code, _) = error {
            return (400..<500).contains(code) && code != 408 && code != 429
        }
        let error = error as NSError
        switch error.domain {
        case NSPOSIXErrorDomain:
            return [ENOSPC, EDQUOT, EROFS, EACCES, EPERM].contains(Int32(error.code))
        case NSCocoaErrorDomain:
            return [CocoaError.Code.fileWriteOutOfSpace, .fileWriteVolumeReadOnly, .fileWriteNoPermission]
                .contains(CocoaError.Code(rawValue: error.code))
        default:
            return false
        }
    }

    // MARK: Single file (Range-resume + retry; large files go parallel-chunked)

    private static func downloadFile(
        repoId: String, revision: String, filePath: String,
        expectedSize: Int64, finalURL: URL, token: String?,
        onFileBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let partURL = URL(fileURLWithPath: finalURL.path + ".part")
        let sidecarURL = URL(fileURLWithPath: finalURL.path + ".part.chunks")
        // Sequential-path revision validator (see PartMeta) — same lifecycle as the .chunks
        // sidecar: created with the first response, removed on promote/restart.
        let metaURL = URL(fileURLWithPath: finalURL.path + ".part.meta")

        // Guard against a preallocated .part masquerading as complete: a chunk-sized .part
        // of EXACTLY expectedSize with NO sidecar is never a trustworthy sequential leftover.
        // The sequential loop breaks the moment fileSize(partURL) == expectedSize and the
        // very same call then moveItem()s the .part away, so a genuinely complete sequential
        // .part only survives a crash between its last byte and that rename. A chunked .part,
        // by contrast, is truncated to full size and stays ZERO-FILLED until its segments
        // land; without its sidecar it would be classified as a completed sequential download
        // and promoted as real weights. The two cases are indistinguishable from here, so
        // delete and restart: at worst that re-downloads one complete file after a rare
        // crash-before-rename.
        let hasSidecar = FileManager.default.fileExists(atPath: sidecarURL.path)
        if !hasSidecar, expectedSize >= chunkThreshold, fileSize(partURL) == expectedSize {
            try? FileManager.default.removeItem(at: partURL)
            try? FileManager.default.removeItem(at: metaURL)
        }

        // PARALLEL fast path for big files: N concurrent range streams into a preallocated
        // .part (the single-stream path leaves most of the link idle). A pre-existing SEQUENTIAL
        // .part (no chunk map) keeps its bytes and stays on the sequential path (except the
        // suspicious exactly-full-size case handled above).
        let legacySequentialPart = fileSize(partURL) > 0 && !hasSidecar
        var chunkedDone = false
        if expectedSize >= chunkThreshold, !legacySequentialPart {
            do {
                try await downloadFileChunked(repoId: repoId, revision: revision, filePath: filePath,
                                              expectedSize: expectedSize, partURL: partURL,
                                              sidecarURL: sidecarURL, token: token, onFileBytes: onFileBytes)
                chunkedDone = true
            } catch is RangeUnsupported {
                // Server won't serve mid-file ranges (or preallocation failed) — clean the
                // chunked scaffolding and fall back to the proven sequential stream.
                try? FileManager.default.removeItem(at: partURL)
                try? FileManager.default.removeItem(at: sidecarURL)
            }
            // Every other error (incl. cancellation) already went through the chunked retry
            // loop and its sidecar persist — rethrow happened inside downloadFileChunked.
        }

        let maxAttempts = 6
        var attempt = 0
        while !chunkedDone {
            attempt += 1
            try Task.checkCancellation()

            var offset = max(0, fileSize(partURL))
            if expectedSize > 0, offset > expectedSize {      // corrupt/over-long partial → restart
                try? FileManager.default.removeItem(at: partURL); offset = 0
                try? FileManager.default.removeItem(at: metaURL)   // validator described the removed bytes
            }

            // Revision-splice gate: a bare `bytes=offset-` resumes blindly, so a repo
            // force-pushed between attempts (or across an app restart) with a SAME-SIZE file
            // would silently splice two revisions into one .part — corrupt weights that pass
            // the size check. The validator captured from this download's first response
            // lives in .part.meta; a resume sends it as `If-Range`, making the Range
            // conditional: on mismatch the server answers 200 + full body, and
            // StreamToFileDelegate already truncates + restarts on any 200 (verified below).
            // A .part with NO usable meta can't be validated at all → restart it
            // from zero. Missing, weak and date validators always restart the current file.
            var ifRange: String? = nil
            if offset > 0 {
                if let data = try? Data(contentsOf: metaURL),
                   let meta = try? JSONDecoder().decode(PartMeta.self, from: data), meta.version == sidecarVersion,
                   let durable = meta.durableLength, durable > 0, durable <= offset,
                   let strong = strongValidator(meta.etag) {
                    ifRange = strong
                    if durable < offset {
                        let handle = try FileHandle(forWritingTo: partURL); defer { try? handle.close() }
                        try handle.truncate(atOffset: UInt64(durable))
                        offset = durable
                    }
                } else {
                    try? FileManager.default.removeItem(at: partURL)
                    offset = 0
                }
            }

            if expectedSize > 0, offset == expectedSize { break }
            do {
                try await fetchInto(partURL: partURL, metaURL: metaURL, repoId: repoId,
                                    revision: revision, filePath: filePath, offset: offset,
                                    ifRange: ifRange, token: token, expectedSize: expectedSize,
                                    onFileBytes: onFileBytes)
                break   // success
            } catch is CancellationError {
                throw CancellationError()
            } catch let e as URLError where e.code == .cancelled {
                throw CancellationError()
            } catch {
                if attempt >= maxAttempts || isPermanent(error) { throw error }
                // transient (stall/timeout/drop) → back off, then resume from the larger .part
                try? await Task.sleep(nanoseconds: retryBackoffNanos)
            }
        }

        // Promote the completed .part to the final file.
        if expectedSize > 0, fileSize(partURL) != expectedSize {
            throw ResumableDownloadError.incomplete(finalURL.lastPathComponent)
        }
        // Unknown tree-API size (some config/index JSON report 0): a 0-byte .part means the body
        // never arrived — retry instead of promoting an empty stub the engine would later choke on.
        if expectedSize <= 0, fileSize(partURL) <= 0 {
            throw ResumableDownloadError.incomplete(finalURL.lastPathComponent)
        }
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
        }
        try FileManager.default.moveItem(at: partURL, to: finalURL)
        try? FileManager.default.removeItem(at: metaURL)
        try? FileManager.default.removeItem(at: sidecarURL)
    }

    private static func fetchInto(
        partURL: URL, metaURL: URL, repoId: String, revision: String, filePath: String,
        offset: Int64, ifRange: String?, token: String?, expectedSize: Int64,
        onFileBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let url = try sourceURL(repoId: repoId, revision: revision, filePath: filePath)
        var req = URLRequest(url: url)
        if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if offset > 0 {
            req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            // Conditional resume: a changed revision returns 200-full-restart instead of
            // silently serving another revision's tail (see the gate in downloadFile).
            if let ifRange { req.setValue(ifRange, forHTTPHeaderField: "If-Range") }
        }

        let delegate = StreamToFileDelegate(partURL: partURL, metaURL: metaURL, requestedOffset: offset, expectedSize: expectedSize, repoId: repoId, validator: ifRange, onFileBytes: onFileBytes)
        let session = makeTransferSession(delegate: delegate)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: req)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.continuation = cont
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: Parallel chunked download

    /// Files at least this large download as parallel range chunks (small ones gain nothing).
    private static let chunkThreshold: Int64 = 64 << 20    // 64 MB
    private static let chunkWorkers = 6                    // concurrent range streams per file
    private static let chunkSize: Int64 = 128 << 20        // 128 MB segments (an 8 GB file ≈ 62)

    /// One segment of a chunked download; the sidecar persists the array so a quit/cancel
    /// resumes every segment from its exact offset.
    fileprivate struct ChunkState: Codable {
        var start: Int64      // absolute offset in the file
        var length: Int64
        var done: Int64
    }

    /// Version stamp shared by BOTH sidecar formats (.part.chunks container + .part.meta).
    /// Bump it whenever the meaning of persisted fields changes — an old-version (or
    /// unversioned) sidecar is REJECTED on load, never migrated.
    fileprivate static let sidecarVersion = 4

    /// Versioned `.part.chunks` container. The original format was a BARE `[ChunkState]` JSON
    /// array whose `done` values could be INFLATED (fire-and-forget display flushes were folded
    /// into the persisted counters, so a retry could persist `done` past bytes that were never
    /// written). Trusting such a map would inherit zero-filled holes into a file that then
    /// passes the size check. The version gate makes rejection explicit; a bare array also
    /// fails the container decode outright (array vs object). On rejection the .part file is
    /// kept and the chunks restart from zero over it.
    fileprivate struct ChunkSidecar: Codable {
        var version: Int
        /// Strong revision validator (quoted ETag) of the repo file these bytes came from;
        /// a resume requires it to match a fresh HEAD (see downloadFileChunked).
        var etag: String
        var chunks: [ChunkState]
        /// Resume attempts in a row that ended with a whole-file (200) answer to a ranged
        /// request and credited no byte. Optional: sidecars written before it existed decode as 0,
        /// and older readers ignore the key.
        var wholeFileAnswers: Int? = nil
    }

    /// The third such attempt in a row gives up on ranges for this partial (see downloadFileChunked).
    fileprivate static let wholeFileFallbackAttempts = 3

    /// Sequential-path `.part.meta` sidecar: just the revision validator for the plain-stream
    /// `.part` (which has no chunk map to carry it). Same version gate as the chunk sidecar.
    fileprivate struct PartMeta: Codable {
        var version: Int
        var etag: String   // "" = server offered no validator → restart without a strong validator
        var durableLength: Int64? = nil
    }

    /// Chunking impossible (server ignored a mid-file Range / preallocation failed) —
    /// the caller falls back to the sequential stream. Never surfaced to the user.
    fileprivate struct RangeUnsupported: Error {}

    /// A segment's 206 named a different ETag than the HEAD probe.
    fileprivate struct ValidatorMismatch: Error {}

    /// Best-effort persist for the RUNNING download (throttled updates + persistNow). The
    /// INITIAL persist of a fresh map deliberately does NOT go through here — it must throw
    /// (see downloadFileChunked): losing a mid-run update only under-counts progress, but
    /// losing the very first map would leave a full-size .part unclassifiable.
    fileprivate static func persistSidecar(_ chunks: [ChunkState], etag: String, wholeFileAnswers: Int, to url: URL) {
        if let data = try? JSONEncoder().encode(ChunkSidecar(version: sidecarVersion, etag: etag, chunks: chunks,
                                                             wholeFileAnswers: wholeFileAnswers > 0 ? wholeFileAnswers : nil)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Sequential streams record their durable length at least this often (see StreamToFileDelegate).
    fileprivate static let durableCheckpointBytes: Int64 = 32 << 20

    /// Written by StreamToFileDelegate BEFORE the first body byte lands (fileprivate for that).
    fileprivate static func storePartValidator(_ etag: String, length: Int64 = 0, to url: URL) {
        if let data = try? JSONEncoder().encode(PartMeta(version: sidecarVersion, etag: etag, durableLength: length)) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Current revision validator of a repo file: the ETag of a HEAD on the /resolve/ URL.
    /// nil when the probe was inconclusive (request failed, timeout, 408/429, 5xx); "" when
    /// the server answered without an ETag. A definite client error (401/403/404 …) throws
    /// the same HTTP error a download request would. Only a strong (quoted) ETag permits chunking.
    ///
    /// Why a HEAD probe: the chunked path can't lean on If-Range the
    /// way the sequential path does — SegmentDelegate must refuse ANY 200 body (writing a
    /// full-file body at a mid-file offset corrupts the other workers' segments), so the
    /// 200-full-restart a mismatched If-Range produces is unusable there. Comparing validators
    /// once, BEFORE spawning workers, is the least complex variant that still catches the
    /// dangerous case: resuming yesterday's half-download against a force-pushed same-size
    /// file. (A force-push in the seconds mid-transfer remains theoretically possible — the
    /// same exposure any single-shot HTTP download has.)
    private static func fetchValidator(repoId: String, revision: String, filePath: String,
                                       token: String?) async throws -> String? {
        guard let url = try? sourceURL(repoId: repoId, revision: revision, filePath: filePath) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        // The redirect-stripping delegate is NOT optional here: /resolve/ HEADs 302 to the CDN,
        // and URLSession.shared alone would re-send the Bearer there (token exposure) — and
        // S3-style hosts REJECT doubly-authenticated requests, so the probe would fail for
        // exactly the gated repos this validator protects, silently disabling the revision gate.
        guard let (_, resp) = try? await URLSession.shared.data(for: req, delegate: AuthRedirectStripper.shared),
              let http = resp as? HTTPURLResponse else { return nil }
        let answer = ResumableDownloadError.http(http.statusCode, repoId)
        if http.statusCode != 405, isPermanent(answer) { throw answer }   // 405: HEAD itself refused
        guard (200...299).contains(http.statusCode) else { return nil }
        return http.value(forHTTPHeaderField: "ETag") ?? ""
    }

    private static func downloadFileChunked(
        repoId: String, revision: String, filePath: String,
        expectedSize: Int64, partURL: URL, sidecarURL: URL, token: String?,
        onFileBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        // Revision validator FIRST (one cheap HEAD per multi-GB file): the resume gate below
        // compares it against the sidecar's stored value, and a fresh sidecar records it.
        // See fetchValidator for why a HEAD probe and not per-segment If-Range.
        let currentValidator = try await fetchValidator(repoId: repoId, revision: revision,
                                                        filePath: filePath, token: token)
        try Task.checkCancellation()
        var saved: ChunkSidecar? = nil
        if let data = try? Data(contentsOf: sidecarURL),
           let decoded = try? JSONDecoder().decode(ChunkSidecar.self, from: data),
           decoded.version == sidecarVersion,   // old/unknown versions are UNTRUSTED — see ChunkSidecar
           validCoverage(decoded.chunks, total: expectedSize),
           fileSize(partURL) == expectedSize {
            saved = decoded
        }
        guard let currentValidator = currentValidator.flatMap(strongValidator) else {
            // A failed probe (offline after wake, 5xx) or an answer without a strong ETag
            // does not prove the server cannot serve ranges. Recorded progress stays on
            // disk for the next attempt; only a download with nothing to lose falls back
            // to the sequential stream, whose caller discards the chunk scaffolding.
            if saved?.chunks.contains(where: { $0.done > 0 }) == true {
                throw ResumableDownloadError.incomplete(partURL.lastPathComponent)
            }
            throw RangeUnsupported()
        }

        // Load a resumable chunk map, or preallocate a fresh (sparse) full-size .part + map.
        var resumed: [ChunkState]? = nil
        let etag = currentValidator
        if let saved, saved.etag == currentValidator {
            resumed = saved.chunks
        }
        // (A rejected/missing sidecar keeps the .part file — the fresh all-zero map below
        // simply re-downloads every byte over it.)

        let chunks: [ChunkState]
        if let resumed {
            chunks = resumed
        } else {
            var fresh: [ChunkState] = []
            var offset: Int64 = 0
            while offset < expectedSize {
                let len = min(chunkSize, expectedSize - offset)
                fresh.append(ChunkState(start: offset, length: len, done: 0))
                offset += len
            }
            // CRASH ORDERING — the sidecar is written STRICTLY BEFORE the full-size truncate,
            // and this first persist THROWS. Truncating first (or persisting via a silent try?)
            // would let a quit/crash/failed persist between the two leave a full-size
            // ZERO-FILLED .part with no sidecar, which the next attempt would classify as a
            // completed sequential download and promote as real weights. Writing the (tiny,
            // atomic) all-zero map first means a crash at any point leaves either nothing, a
            // sidecar without a .part (rebuilt fresh next time), or a consistent sidecar + .part
            // pair. If this very first persist can't be written (disk full / permissions), the
            // download must FAIL LOUDLY here rather than fall through to the zero-filled state.
            let data = try JSONEncoder().encode(ChunkSidecar(version: sidecarVersion, etag: etag, chunks: fresh))
            try data.write(to: sidecarURL, options: .atomic)

            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: partURL) else {
                throw RangeUnsupported()   // caller cleans .part + sidecar, falls back sequential
            }
            do { try handle.truncate(atOffset: UInt64(expectedSize)) }
            catch { try? handle.close(); throw RangeUnsupported() }
            try? handle.close()
            chunks = fresh
        }

        let coordinator = ChunkCoordinator(chunks: chunks, etag: etag, wholeFileAnswers: resumed != nil ? saved?.wholeFileAnswers ?? 0 : 0,
                                           sidecarURL: sidecarURL, onTotal: onFileBytes)
        let maxAttempts = 6
        var attempt = 0
        while true {
            attempt += 1
            try Task.checkCancellation()
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for _ in 0 ..< chunkWorkers {
                        group.addTask {
                            while let job = await coordinator.claimNext() {
                                try Task.checkCancellation()
                                try await fetchSegment(job, repoId: repoId, revision: revision,
                                                       filePath: filePath, partURL: partURL,
                                                       token: token, expectedSize: expectedSize, validator: etag, coordinator: coordinator)
                            }
                        }
                    }
                    try await group.waitForAll()
                }
                break
            } catch is CancellationError {
                await coordinator.persistNow(); throw CancellationError()
            } catch let e as URLError where e.code == .cancelled {
                await coordinator.persistNow(); throw CancellationError()
            } catch let error where error is RangeUnsupported || error is ValidatorMismatch {
                // A segment answered with the whole file (200: a proxy or edge ignored Range)
                // or with another ETag spelling. Neither shows that this server cannot serve
                // ranges, and credited chunks are valid bytes: keep them for the next attempt,
                // whose HEAD decides between resume and a fresh map. Only a download with
                // nothing credited falls back to the single stream - or a partial whose path
                // answered whole files on the third attempt in a row without adding a byte
                // (e.g. a TLS-inspecting proxy): that one could never finish otherwise.
                let wholeFileAnswers = error is RangeUnsupported ? await coordinator.noteWholeFileAnswer() : 0
                await coordinator.persistNow()
                if await coordinator.hasProgress, wholeFileAnswers < wholeFileFallbackAttempts {
                    throw ResumableDownloadError.incomplete(partURL.lastPathComponent)
                }
                throw RangeUnsupported()
            } catch {
                await coordinator.persistNow()
                if attempt >= maxAttempts || isPermanent(error) { throw error }
                try? await Task.sleep(nanoseconds: retryBackoffNanos)   // transient → back off, resume
                await coordinator.requeueUnfinished()
            }
        }

        await coordinator.persistNow()
        guard await coordinator.allDone else {
            throw ResumableDownloadError.incomplete(partURL.lastPathComponent)
        }
    }

    private static func fetchSegment(
        _ job: ChunkCoordinator.Job, repoId: String, revision: String, filePath: String,
        partURL: URL, token: String?, expectedSize: Int64, validator: String, coordinator: ChunkCoordinator
    ) async throws {
        let from = job.start + job.done
        let to = job.start + job.length - 1
        guard from <= to else { await coordinator.release(job.index); return }

        let url = try sourceURL(repoId: repoId, revision: revision, filePath: filePath)
        var req = URLRequest(url: url)
        if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
        req.setValue(validator, forHTTPHeaderField: "If-Range")

        let index = job.index
        // The delegate's flushes feed ONLY the progress display — they're posted as
        // fire-and-forget Tasks from URLSession's queue, so they are unordered and can land
        // arbitrarily late. The AUTHORITATIVE per-chunk accounting happens below, in this
        // awaited scope, from the delegate's synchronous byte counter.
        let delegate = SegmentDelegate(partURL: partURL, writeOffset: from, writeLength: to - from + 1, totalSize: expectedSize, repoId: repoId, validator: validator,
                                       onBytes: { n in Task { await coordinator.noteDisplayBytes(index, n) } })
        let session = makeTransferSession(delegate: delegate)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: req)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    delegate.continuation = cont
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            // AUTHORITATIVE accounting, failure path: credit exactly the bytes this attempt
            // actually wrote (they sit at their correct absolute offsets in the .part) and
            // release the claim. Awaited HERE — strictly before the retry loop can requeue and
            // re-claim the chunk — so a late display flush can never be double-counted into
            // the resume offset (overlapped bytes marked done would let the preallocated .part
            // be promoted with a zero-filled hole in the chunk's tail).
            await coordinator.attemptEnded(index, wrote: delegate.bytesWritten)
            throw error
        }
        // AUTHORITATIVE accounting, success path: runs before this group task returns, i.e.
        // strictly before waitForAll → allDone — so a final fire-and-forget flush landing
        // after the completion check cannot yield a spurious `.incomplete` on a fully-written
        // file. done == length keeps the chunk unclaimable.
        await coordinator.attemptEnded(index, wrote: delegate.bytesWritten)
    }

    static func strongValidator(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("\"") && text.hasSuffix("\"") && text.count > 2 ? text : nil
    }
    fileprivate static func validCoverage(_ chunks: [ChunkState], total: Int64) -> Bool {
        guard total > 0, !chunks.isEmpty, chunks.count <= 100_000 else { return false }
        var next: Int64 = 0
        for chunk in chunks {
            guard chunk.start == next, chunk.length > 0, chunk.length <= total - next,
                  chunk.done >= 0, chunk.done <= chunk.length else { return false }
            next += chunk.length
        }
        return next == total
    }

    // MARK: helpers

    /// Start byte of a "Content-Range: bytes START-END/TOTAL" header (-1 if absent/unparseable).
    private static func contentRangeStart(_ header: String?) -> Int64 {
        guard let header, let r = header.range(of: "bytes ") else { return -1 }
        let rest = header[r.upperBound...]
        guard let dash = rest.firstIndex(of: "-") else { return -1 }
        return Int64(rest[rest.startIndex..<dash].trimmingCharacters(in: .whitespaces)) ?? -1
    }

    private static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return -1 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? -1
    }

    private static func report(_ done: Int64, _ total: Int64, _ name: String,
                               _ onProgress: @escaping @Sendable (Double, String) -> Void) {
        let frac = total > 0 ? min(0.999, Double(done) / Double(total)) : 0
        onProgress(frac, L10n.tr("Downloading \(name) · \(Int(frac * 100))%"))
    }
}

/// In an extension, so the memberwise init stays. A corrupt whole-file count is clamped to
/// 0...wholeFileFallbackAttempts, and a non-integer is ignored: it neither traps nor rejects
/// the valid chunks it sits beside.
extension ResumableDownloader.ChunkSidecar {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        etag = try container.decode(String.self, forKey: .etag)
        chunks = try container.decode([ResumableDownloader.ChunkState].self, forKey: .chunks)
        wholeFileAnswers = ((try? container.decodeIfPresent(Int.self, forKey: .wholeFileAnswers)) ?? nil)
            .map { min(max($0, 0), ResumableDownloader.wholeFileFallbackAttempts) }
    }
}

/// Hands out unfinished segments to workers and owns the AUTHORITATIVE per-chunk byte
/// accounting. Two strictly separated inputs:
///
///  • `attemptEnded` — awaited by the worker AFTER its segment's continuation resumed. The
///    ONLY mutator of `chunks[].done`, which is both the completion criterion (`allDone`)
///    and the per-chunk resume offset (`claimNext` / the persisted sidecar).
///  • `noteDisplayBytes` — fire-and-forget flushes from the URLSession delegates. They feed
///    a display-only overlay so the progress bar moves mid-segment; they can arrive late or
///    out of order, which is exactly why they must never touch `chunks[].done`. (Fed into the
///    real counters, a flush landing after waitForAll would produce a spurious `.incomplete`
///    on a complete file, and one landing after a retry re-claimed the chunk would double-count
///    overlapped bytes — a chunk reading "done" with a never-written tail, and the promoted
///    file passing the size check because the .part is preallocated.)
///
/// The sidecar is the versioned container (version + revision etag + [ChunkState]); older or
/// bare-array sidecars are REJECTED on load and the chunks restart from zero. `done` is only ever advanced from awaited
/// attempt results, and the segment delegate fsyncs its handle before the continuation
/// resumes — so by the time a `done` value reaches the persisted sidecar, the bytes it
/// covers are durable on disk. A hard crash/power loss can therefore lose only the current
/// attempt's in-flight tail, which UNDER-counts (those bytes re-download over the same
/// offsets) — never over-counts.
private actor ChunkCoordinator {
    struct Job: Sendable { let index: Int; let start: Int64; let length: Int64; let done: Int64 }

    private var chunks: [ResumableDownloader.ChunkState]
    private var claimed: Set<Int> = []
    /// Display-only bytes of each claimed chunk's CURRENT attempt. Never persisted, never
    /// folded into `chunks[].done`.
    private var displayInFlight: [Int: Int64] = [:]
    private let totalLength: Int64
    /// Revision validator recorded in every persist — the resume gate compares it against a
    /// fresh HEAD before trusting the map (see downloadFileChunked).
    private let etag: String
    private let sidecarURL: URL
    private let onTotal: @Sendable (Int64) -> Void
    private var lastPersist = Date()
    private var lastReported: Int64 = 0
    /// Credited bytes when this attempt started, and the persisted whole-file streak:
    /// any attempt that credits a byte resets the streak (see noteWholeFileAnswer).
    private let doneAtStart: Int64
    private var wholeFileAnswers: Int

    init(chunks: [ResumableDownloader.ChunkState], etag: String, wholeFileAnswers: Int, sidecarURL: URL,
         onTotal: @escaping @Sendable (Int64) -> Void) {
        self.chunks = chunks
        self.totalLength = chunks.reduce(Int64(0)) { $0 + $1.length }
        self.doneAtStart = chunks.reduce(Int64(0)) { $0 + $1.done }
        self.wholeFileAnswers = wholeFileAnswers
        self.etag = etag
        self.sidecarURL = sidecarURL
        self.onTotal = onTotal
    }

    func claimNext() -> Job? {
        for (i, c) in chunks.enumerated() where c.done < c.length && !claimed.contains(i) {
            claimed.insert(i)
            displayInFlight[i] = 0
            return Job(index: i, start: c.start, length: c.length, done: c.done)
        }
        return nil
    }

    /// Display-only. A flush that lands after its attempt ended is dropped (the chunk is
    /// unclaimed or finished by then); the worst a surviving late one can do is nudge the
    /// progress BAR, never the accounting.
    func noteDisplayBytes(_ index: Int, _ bytes: Int64) {
        guard claimed.contains(index), chunks.indices.contains(index),
              chunks[index].done < chunks[index].length else { return }
        displayInFlight[index, default: 0] += bytes
        reportTotal()
    }

    /// AUTHORITATIVE: fold an attempt's actually-written bytes into the chunk — success and
    /// failure alike, since either way those bytes are on disk at their correct offsets —
    /// and release the claim. Reached only from awaited worker code, so its ordering against
    /// retry re-claims and the final `allDone` check is guaranteed by structured concurrency,
    /// not by delegate-callback timing.
    func attemptEnded(_ index: Int, wrote: Int64) {
        guard chunks.indices.contains(index) else { return }
        chunks[index].done = min(chunks[index].length, chunks[index].done + max(0, wrote))
        displayInFlight[index] = nil
        claimed.remove(index)                       // done == length keeps it unclaimable
        reportTotal()
        if Date().timeIntervalSince(lastPersist) > 2 {
            lastPersist = Date()
            ResumableDownloader.persistSidecar(chunks, etag: etag, wholeFileAnswers: streak, to: sidecarURL)
        }
    }

    private var addedBytes: Bool { chunks.reduce(Int64(0)) { $0 + $1.done } > doneAtStart }
    /// The persisted streak: zero once this attempt credited a byte.
    private var streak: Int { addedBytes ? 0 : wholeFileAnswers }
    /// This attempt ended with a whole-file answer; returns the new streak.
    func noteWholeFileAnswer() -> Int {
        wholeFileAnswers = addedBytes ? 0 : min(wholeFileAnswers, ResumableDownloader.wholeFileFallbackAttempts - 1) + 1
        return wholeFileAnswers
    }

    /// Progress display = authoritative done + the current attempts' in-flight overlay,
    /// throttled like the sequential path (~every 4 MB) and clamped to the file size.
    private func reportTotal() {
        let done = chunks.reduce(Int64(0)) { $0 + $1.done }
        let total = min(totalLength, done + displayInFlight.values.reduce(0, +))
        if total - lastReported >= 4_000_000 {
            lastReported = total
            onTotal(total)
        }
    }

    /// Degenerate claim (segment already complete at claim time) — un-claim, nothing to account.
    func release(_ index: Int) {
        claimed.remove(index)
        displayInFlight[index] = nil
    }

    func requeueUnfinished() {
        claimed.removeAll()
        displayInFlight.removeAll()
    }
    func persistNow() { ResumableDownloader.persistSidecar(chunks, etag: etag, wholeFileAnswers: streak, to: sidecarURL) }
    var allDone: Bool { chunks.allSatisfy { $0.done >= $0.length } }
    var hasProgress: Bool { chunks.contains { $0.done > 0 } }
}

/// Task-level delegate for the ONE-SHOT token-carrying requests (the validator HEAD and the
/// safetensors-header range GETs): strips Authorization when a redirect leaves the original
/// host — the same rule the two streaming delegates implement below. Stateless, so one shared
/// instance serves every request; passed per-call via `URLSession.shared.data(for:delegate:)`.
final class AuthRedirectStripper: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = AuthRedirectStripper()
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        var req = request
        if let origHost = task.originalRequest?.url?.host?.lowercased(),
           req.url?.host?.lowercased() != origHost {
            req.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(req)
    }
}

/// Streams one 206 range body into the preallocated `.part` at an absolute offset. Anything
/// but a 206 whose Content-Range starts EXACTLY at the requested offset is refused — writing
/// a full 200 body at a mid-file offset would corrupt the other workers' segments.
private final class SegmentDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partURL: URL
    private let writeLength: Int64
    private let totalSize: Int64
    private let writeOffset: Int64
    private let repoId: String
    private let validator: String?
    private let onBytes: @Sendable (Int64) -> Void   // DISPLAY-ONLY flushes, every ~2 MB
    var continuation: CheckedContinuation<Void, Error>?

    /// Bytes actually written to the .part this attempt — the AUTHORITATIVE figure the
    /// awaiting task folds into the chunk map. Safe without a lock: all writes happen on
    /// URLSession's serial delegate queue, and the reader only looks after the continuation
    /// resumed (didCompleteWithError is the final callback, so the resume orders every
    /// write strictly before the read).
    private(set) var bytesWritten: Int64 = 0

    private var handle: FileHandle?
    private var unflushed: Int64 = 0
    private var earlyError: Error?

    init(partURL: URL, writeOffset: Int64, writeLength: Int64, totalSize: Int64, repoId: String, validator: String? = nil, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.partURL = partURL
        self.writeOffset = writeOffset
        self.writeLength = writeLength
        self.totalSize = totalSize
        self.repoId = repoId
        self.validator = validator
        self.onBytes = onBytes
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        guard code == 206 else {
            if code == 200 {
                // Only a whole-file answer that is demonstrably this file (the If-Range ETag and
                // the full length) shows that ranges are ignored; any other 200 - a proxy's own
                // page - is treated like an ETag mismatch and never counts toward the fallback.
                let sameFile = validator != nil && http?.value(forHTTPHeaderField: "ETag") == validator
                    && response.expectedContentLength == totalSize
                earlyError = sameFile ? ResumableDownloader.RangeUnsupported() : ResumableDownloader.ValidatorMismatch()
            } else {
                earlyError = ResumableDownloadError.http(code, repoId)
            }
            completionHandler(.cancel)
            return
        }
        if let validator, http?.value(forHTTPHeaderField: "ETag") != validator {
            earlyError = ResumableDownloader.ValidatorMismatch()
            completionHandler(.cancel)
            return
        }
        guard let range = HTTPByteRange(http?.value(forHTTPHeaderField: "Content-Range")),
              range.start == writeOffset, range.end - range.start + 1 == writeLength,
              range.total == totalSize,
              response.expectedContentLength < 0 || response.expectedContentLength == writeLength else {
            earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
            completionHandler(.cancel)
            return
        }
        handle = try? FileHandle(forWritingTo: partURL)
        do { try handle?.seek(toOffset: UInt64(writeOffset)) }
        catch { handle = nil }
        guard handle != nil else {
            earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // After a failed write, URLSession can still deliver data callbacks already queued
        // before the cancel landed. Writing those would skip the failed span (the FileHandle
        // position never advanced past it) yet still count the bytes — a silent hole credited
        // as done. Once this attempt errored, drop everything.
        guard earlyError == nil else { return }
        guard Int64(data.count) <= writeLength - bytesWritten else {
            earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
            dataTask.cancel()
            return
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {
            earlyError = error
            dataTask.cancel()
            return
        }
        bytesWritten += Int64(data.count)   // authoritative counter — read after the continuation resumes
        unflushed += Int64(data.count)
        if unflushed >= 2_000_000 {
            onBytes(unflushed)
            unflushed = 0
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // fsync BEFORE the continuation resumes (crash ordering against a power-loss
        // over-count): attemptEnded() — which runs strictly AFTER this resume and may persist
        // the sidecar — credits `bytesWritten` as done. The multi-MB data writes sit in the
        // page cache while the sidecar's atomic rename is tiny and commits first; after a
        // power loss the persisted map would then claim MORE bytes than the .part actually
        // holds, and the hole would be promoted inside "complete" weights. Synchronizing the
        // handle here makes every byte that can ever reach a persisted `done` durable FIRST.
        // Runs on failure paths too — attemptEnded credits a failed attempt's bytes as well.
        // Cost: one fsync per segment attempt (~128 MB); the coordinator's 2 s persist
        // cadence is unchanged.
        if bytesWritten > 0 {
            do { try handle?.synchronize() }
            catch { earlyError = error; bytesWritten = 0 }
        }
        try? handle?.close()
        handle = nil
        if unflushed > 0 { onBytes(unflushed); unflushed = 0 }   // last display flush (UI only)
        if let earlyError {
            continuation?.resume(throwing: earlyError)
        } else if let error {
            continuation?.resume(throwing: error)
        } else if bytesWritten != writeLength {
            continuation?.resume(throwing: ResumableDownloadError.incomplete(partURL.lastPathComponent))
        } else {
            continuation?.resume(returning: ())
        }
        continuation = nil
    }

    /// Cross-host redirect (huggingface.co → xet-bridge/CDN): URLSession re-sends the original
    /// headers on the redirected request, which would hand the HuggingFace Bearer token to
    /// whatever host the redirect names. Strip Authorization the moment the redirect leaves
    /// the original host; everything else (Range) must survive — the CDN is exactly where the
    /// range is served from (S3-style hosts even REJECT requests carrying a foreign auth header).
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        var req = request
        if let origHost = task.originalRequest?.url?.host?.lowercased(),
           req.url?.host?.lowercased() != origHost {
            req.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(req)
    }
}

/// Streams an HTTP response body straight to a `.part` file (append on 206, truncate on 200).
/// URLSession serializes these delegate callbacks (delegateQueue: nil → a private serial queue),
/// so the mutable state here needs no extra locking.
private final class StreamToFileDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let partURL: URL
    private let metaURL: URL   // revision-validator sidecar for the sequential .part
    private let expectedSize: Int64
    private let requestedOffset: Int64
    private let repoId: String
    private let validator: String?
    private let onFileBytes: @Sendable (Int64) -> Void
    var continuation: CheckedContinuation<Void, Error>?

    private var handle: FileHandle?
    private var base: Int64 = 0
    private var received: Int64 = 0
    private var lastReported: Int64 = 0
    /// Bytes of this attempt already synchronized and recorded as durable in the meta.
    private var checkpointed: Int64 = 0
    private var earlyError: Error?

    init(partURL: URL, metaURL: URL, requestedOffset: Int64, expectedSize: Int64, repoId: String, validator: String? = nil, onFileBytes: @escaping @Sendable (Int64) -> Void) {
        self.partURL = partURL
        self.metaURL = metaURL
        self.requestedOffset = requestedOffset
        self.expectedSize = expectedSize
        self.repoId = repoId
        self.validator = validator
        self.onFileBytes = onFileBytes
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 206, requestedOffset > 0, let validator,
           (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") != validator {
            earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
            completionHandler(.cancel)
            return
        }
        switch code {
        case 206:                       // partial — append, but TRUST the server's actual range start
            guard let range = HTTPByteRange((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")),
                  range.start == requestedOffset || range.start == 0,
                  expectedSize <= 0 || (range.total == expectedSize && range.end == expectedSize - 1) else {
                earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
                completionHandler(.cancel)
                return
            }
            base = range.start
            openHandle(truncate: base == 0)
        case 200:                       // full body (no range / server ignored it) — start fresh
            base = 0
            openHandle(truncate: true)
        default:
            earlyError = ResumableDownloadError.http(code, repoId)
            completionHandler(.cancel)
            return
        }
        if handle == nil {              // FileHandle open failed (disk full / perms) — don't silently 0-download
            earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
            completionHandler(.cancel)
            return
        }
        // Record the revision validator BEFORE the first body byte can land in the .part —
        // a crash mid-stream must never leave resumable bytes whose revision wasn't recorded
        // (the resume gate in downloadFile would then restart them from zero). A fresh start
        // (base == 0: plain 200, or a CDN whole-file 206) overwrites with the new revision's
        // validator; a mid-file resume keeps the existing record — the bytes already on disk
        // are of THAT revision, and If-Range guaranteed this response matches it. "" is a
        // real value: "server offered no validator" → later attempts restart.
        if base == 0 || !FileManager.default.fileExists(atPath: metaURL.path) {
            let validator = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") ?? ""
            ResumableDownloader.storePartValidator(validator, to: metaURL)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Same guard as SegmentDelegate: data callbacks queued before a cancel landed must not
        // be written past a failed span — the resume-by-file-size logic would count the hole.
        guard earlyError == nil else { return }
        guard expectedSize <= 0 || Int64(data.count) <= expectedSize - base - received else {
            earlyError = ResumableDownloadError.incomplete(partURL.lastPathComponent)
            dataTask.cancel()
            return
        }
        do {
            try handle?.write(contentsOf: data)
        } catch {                       // disk full / IO error — surface it, don't loop 6 silent retries
            earlyError = error
            dataTask.cancel()
            return
        }
        received += Int64(data.count)
        // Periodic durability checkpoint: without it the .part counts only after
        // didCompleteWithError, so a crash, force quit or power loss during the first
        // attempt (usually the whole file) would restart it from zero. Same ordering as
        // below: data fsync strictly before the meta that credits it.
        if received - checkpointed >= ResumableDownloader.durableCheckpointBytes {
            do { try recordDurableLength() } catch {
                earlyError = error
                dataTask.cancel()
                return
            }
        }
        let cumulative = base + received
        if cumulative - lastReported >= 4_000_000 {   // throttle UI updates to ~every 4 MB
            lastReported = cumulative
            onFileBytes(cumulative)
        }
    }

    private func recordDurableLength() throws {
        try handle?.synchronize()
        checkpointed = received
        if let data = try? Data(contentsOf: metaURL),
           let meta = try? JSONDecoder().decode(ResumableDownloader.PartMeta.self, from: data) {
            ResumableDownloader.storePartValidator(meta.etag, length: base + received, to: metaURL)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Same crash-ordering as SegmentDelegate: the resume offset here is the .part's FILE
        // SIZE, and APFS can commit the size metadata before the cached data pages — a power
        // loss would then leave a zero-filled tail the next attempt counts as downloaded.
        // One fsync per attempt (before the size becomes authoritative) closes that.
        if received > 0 {
            do { try recordDurableLength() } catch { earlyError = error }
        }
        try? handle?.close()
        handle = nil
        if let earlyError {
            continuation?.resume(throwing: earlyError)
        } else if let error {
            continuation?.resume(throwing: error)
        } else {
            onFileBytes(base + received)   // final tick
            continuation?.resume(returning: ())
        }
        continuation = nil
    }

    /// Same token-hygiene as SegmentDelegate: never let the HuggingFace Bearer header follow
    /// a redirect off the original host (huggingface.co → CDN).
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        var req = request
        if let origHost = task.originalRequest?.url?.host?.lowercased(),
           req.url?.host?.lowercased() != origHost {
            req.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(req)
    }

    private func openHandle(truncate: Bool) {
        let fm = FileManager.default
        if truncate || !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: partURL)
        if truncate {
            try? handle?.truncate(atOffset: 0)
        } else {
            _ = try? handle?.seekToEnd()
        }
    }
}

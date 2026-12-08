import Foundation
import AppKit
import CryptoKit

/// Transient match keys only: never retain a tombstone containing deleted user content.
enum GenerationPrivacy {
    // Set synchronously by UI delete actions, before their first suspension. Generate and
    // vision starters check it on the same actor so a new task cannot retain deleted inputs.
    @MainActor static var isDeleting = false
    static func prompts(for generations: [Generation]) -> Set<String> {
        Set(generations.flatMap { [$0.prompt, $0.enhancedPrompt ?? "", $0.replay?.rawPrompt ?? "",
                                  $0.replay?.effectivePrompt ?? ""] + ($0.regionComposition?.promptComponents ?? []) }.filter { !$0.isEmpty })
    }

    /// Keep prompt fields typed: numeric prompts and seeds cannot be distinguished later
    /// from the mixed log/pasteboard tokens. Raw rows also cover rejected older records.
    static func prompts(in row: [String: Any]) -> Set<String> {
        var values = ["prompt", "enhancedPrompt"].compactMap { row[$0] as? String }
        if let replay = row["replay"] as? [String: Any] {
            values += ["rawPrompt", "effectivePrompt"].compactMap { replay[$0] as? String }
            values += RegionComposition.promptComponents(in: replay["regionComposition"])
        }
        return Set(values.filter { !$0.isEmpty })
    }

    static func tokens(for generations: [Generation]) -> [String] {
        var tokens = prompts(for: generations)
        for gen in generations {
            tokens.formUnion([String(gen.seed), gen.id.uuidString, gen.imageFileName,
                              gen.prompt, gen.enhancedPrompt ?? "", gen.characterSheetSubject ?? "",
                              gen.replay?.effectivePrompt ?? ""])
            // The image UUID is independent of the gallery record UUID.
            let stem = (gen.imageFileName as NSString).deletingPathExtension
            tokens.formUnion(referenceNames(for: [gen]))
            tokens.formUnion(gen.managedReferenceIDs ?? [])
            tokens.formUnion(gen.referenceImagePixelHashes ?? [])
            tokens.formUnion(gen.replay?.referencePixelHashes ?? [])
            tokens.formUnion(gen.referenceImagePaths ?? [])
            tokens.formUnion((gen.referenceImagePaths ?? []).map { ($0 as NSString).lastPathComponent })
            if let path = gen.referenceImagePath { tokens.formUnion([path, (path as NSString).lastPathComponent]) }
            if let range = stem.range(of: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}",
                                      options: .regularExpression) {
                tokens.insert(String(stem[range]))
            }
        }
        return tokens.filter { !$0.isEmpty }
    }

    static func contains(_ text: String, tokens: [String], exactIdentities: Bool = false) -> Bool {
        !matchingRanges(in: text, tokens: tokens, exactIdentities: exactIdentities).isEmpty
    }

    /// Numeric seeds cannot match a digit fragment; complete identities and filenames
    /// cannot match a longer identity. Prompt text may occur inside a log message, but
    /// a complete word such as "cat" must not erase an unrelated word such as "category".
    private static func matchingRanges(in text: String, tokens: [String], exactIdentities: Bool = false) -> [NSRange] {
        let whole = NSRange(text.startIndex..<text.endIndex, in: text)
        return tokens.filter { !$0.isEmpty }.flatMap { token -> [NSRange] in
            let left: String, right: String
            if token.allSatisfy(\.isNumber) {
                left = "(?<![\\p{Nd}])"; right = "(?![\\p{Nd}])"
            } else if UUID(uuidString: token) != nil {
                left = "(?<![\\p{L}\\p{N}-])"; right = "(?![\\p{L}\\p{N}-])"
            } else if exactIdentities || token.hasSuffix(".png") {
                left = "(?<![\\p{L}\\p{N}_.-])"; right = "(?![\\p{L}\\p{N}_.-])"
            } else {
                func isWord(_ character: Character?) -> Bool {
                    character.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false
                }
                left = isWord(token.first) ? "(?<![\\p{L}\\p{N}_])" : ""
                right = isWord(token.last) ? "(?![\\p{L}\\p{N}_])" : ""
            }
            let pattern = left + NSRegularExpression.escapedPattern(for: token) + right
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
            return expression.matches(in: text, range: whole).map(\.range)
        }
    }

    /// Match the complete prompt before choosing physical lines. Splitting a multiline
    /// prompt into needles would erase unrelated messages containing only one short word.
    static func removingMatchingLines(from text: String, tokens: [String], exactIdentities: Bool = false) -> String {
        let original = text as NSString
        let ranges = matchingRanges(in: text, tokens: tokens, exactIdentities: exactIdentities).map { original.lineRange(for: $0) }
            .sorted { $0.location < $1.location }
        var merged: [NSRange] = []
        for range in ranges {
            if let last = merged.last, NSMaxRange(last) >= range.location {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else { merged.append(range) }
        }
        let result = NSMutableString(string: text)
        for range in merged.reversed() { result.deleteCharacters(in: range) }
        return result as String
    }

    static func referenceNames(for generations: [Generation]) -> Set<String> {
        referenceNames(for: Set(generations.map(\.imageFileName)))
    }

    static func referenceNames(for names: Set<String>) -> Set<String> {
        Set(names.flatMap { name in
            let stem = (name as NSString).deletingPathExtension
            return [name, stem + "_x2.png", stem + "_x4.png"]
        })
    }

    @MainActor static var pasteboard: NSPasteboard {
        if let id = AppRuntime.context.identifier { return NSPasteboard(name: .init("Typhoonminigen.test.\(id)")) }
        return .general
    }

    @MainActor static var dragPasteboard: NSPasteboard {
        if let id = AppRuntime.context.identifier { return NSPasteboard(name: .init("Typhoonminigen.test.drag.\(id)")) }
        return NSPasteboard(name: .drag)
    }

    @MainActor static func clearPasteboards(matching generations: [Generation], all: Bool = false) {
        clearPasteboards(containing: tokens(for: generations), all: all)
    }

    /// Only representations that can hold this app's own copies are read: one plain-text
    /// representation per item (Copy prompt, copied paths), URL types (dragged and copied file
    /// URLs) and a PNG's recipe text (a dragged result). Another app's rich text, documents and
    /// pixel data are never requested, so their lazy providers are not forced. A board left
    /// unchanged since a scan for the same keys is not read again: the Gallery and Generate
    /// cleanups of one deletion read each item at most once.
    private static let textScanLimit = 1 << 20
    private static let plainTextTypes = ["public.utf8-plain-text", "public.utf16-plain-text", "public.utf16-external-plain-text",
                                         "public.plain-text", "NSStringPboardType"].map { NSPasteboard.PasteboardType($0) }
    private static let urlTypes = ["public.file-url", "public.url", "NSURLPboardType"].map { NSPasteboard.PasteboardType($0) }
    /// Only a digest of the keys is kept, never the deleted text itself.
    @MainActor private static var unmatchedScans: [NSPasteboard.Name: (changeCount: Int, keys: SHA256Digest)] = [:]

    @MainActor static func clearPasteboards(containing values: [String], all: Bool = false) {
        let tokens = values.filter { !$0.isEmpty }
        func matches(_ item: NSPasteboardItem) -> Bool {
            let types = Set(item.types)
            if let type = plainTextTypes.first(where: types.contains), let text = item.string(forType: type),
               contains(String(text.prefix(textScanLimit)), tokens: tokens) { return true }
            for type in urlTypes where types.contains(type) {
                guard let text = item.string(forType: type) else { continue }
                if contains(text, tokens: tokens) || text.removingPercentEncoding.map({ contains($0, tokens: tokens) }) == true { return true }
            }
            guard types.contains(.png), let recipe = item.data(forType: .png).flatMap(PNGMetadata.parameters(from:)) else { return false }
            return contains(recipe, tokens: tokens)
        }
        let keys = SHA256.hash(data: Data(Set(tokens).sorted().joined(separator: "\u{0}").utf8))
        for board in [pasteboard, dragPasteboard] {
            if all { board.clearContents(); unmatchedScans[board.name] = nil; continue }
            let changeCount = board.changeCount
            if let scan = unmatchedScans[board.name], scan.changeCount == changeCount, scan.keys == keys { continue }
            if board.pasteboardItems?.contains(where: matches) == true {
                board.clearContents()
                unmatchedScans[board.name] = nil
            } else {
                // A write by another process during the scan is not recorded as scanned.
                unmatchedScans[board.name] = board.changeCount == changeCount ? (changeCount, keys) : nil
            }
        }
    }
}

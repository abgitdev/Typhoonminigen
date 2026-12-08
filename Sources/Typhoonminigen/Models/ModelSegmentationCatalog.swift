import Foundation
import CryptoKit

/// Official Apache-2.0 Apple conversion. Only this complete, pinned package set
/// is eligible for the optional offline object-selection model slot.
enum ModelSegmentationCatalog {
    static let repo = "apple/coreml-sam2.1-tiny"
    static let revision = "39ae0a8a83e5e6cd196e804bf7cccc5f8171f306"
    static let downloadBytes: Int64 = 79646476
    static let packages = ["SAM2_1TinyImageEncoderFLOAT16.mlpackage",
                           "SAM2_1TinyMaskDecoderFLOAT16.mlpackage",
                           "SAM2_1TinyPromptEncoderFLOAT16.mlpackage"]
    static let files: [ModelDownloadFile] = [
        ModelDownloadFile(path: "SAM2_1TinyImageEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/model.mlmodel", size: 154372,
                          sha256: "6cbc50301ee3ff4a9366083f9647e1f06762759542d8dd0fac394ebc3682cce7", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyImageEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/weights/weight.bin", size: 67069504,
                          sha256: "eab96eb8ff35720c79eedc0cac2a4ef32d685f9c994c39736027078528c48a97", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyImageEncoderFLOAT16.mlpackage/Manifest.json", size: 617,
                          sha256: "dd72aa75e3f2f92d0653696bf4d8350d87690d92b116b34912fe640f2b116e08", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyMaskDecoderFLOAT16.mlpackage/Data/com.apple.CoreML/model.mlmodel", size: 75167,
                          sha256: "4601f302d4c6936e15de3a22089c2afe1fa009ef703f82147ff829b4be677577", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyMaskDecoderFLOAT16.mlpackage/Data/com.apple.CoreML/weights/weight.bin", size: 10222400,
                          sha256: "f5a8635981199fa1199007ed6798c61a326288548b74553b3c2ddb932fcdc8de", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyMaskDecoderFLOAT16.mlpackage/Manifest.json", size: 617,
                          sha256: "dc6121b61ac560498080d55f9d5fb293cdb305f942a85adb5b71dc8e9d14a8aa", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyPromptEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/model.mlmodel", size: 20618,
                          sha256: "3a83c167d8bd63e80f86349a78c2ab0527ce97eca1f848a4ce57fe5351241fa3", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyPromptEncoderFLOAT16.mlpackage/Data/com.apple.CoreML/weights/weight.bin", size: 2101056,
                          sha256: "af466cf28ef8838f409c2bfd8cc0049b9efbf9db335d60a57dbfc5160af883f2", gitSHA1: nil),
        ModelDownloadFile(path: "SAM2_1TinyPromptEncoderFLOAT16.mlpackage/Manifest.json", size: 617,
                          sha256: "0c0f9b80f0445017dac52f81e93aeb50b9c2c9918708c882df4a65671fda2bd4", gitSHA1: nil)
    ].map { file in
        var nested = file; nested.relativeDestination = file.path; return nested
    }
    // Model identity remains the nine payload files, so existing offline imports
    // remain valid. New downloads also retain the pinned original model card.
    static let downloadFiles = files + [ModelDownloadFile(path: "README.md", size: 1508,
        sha256: "4c08ea911cf81e7f14f0017d18530b7b2c3360604618754849ee985473575c17", gitSHA1: nil)]
    static let paths = Set(downloadFiles.map(\.path))

    /// Only called for app-owned install directories. Imported originals stay
    /// untouched; the same complete notices are always available in the app.
    static func installNotices(at directory: URL) throws {
        for (resource, destination) in [("sam21-tiny-README.md", "README.md"),
                                      ("sam2-LICENSE.txt", "LICENSE"),
                                      ("sam21-tiny-NOTICE.txt", "SAM-NOTICE.txt")] {
            guard let source = Bundle.module.url(forResource: resource, withExtension: nil,
                subdirectory: "ThirdPartyNotices/models") else { throw ModelSetupError.manifest }
            let target = try StoredPath.relative(destination, in: directory)
            try Data(contentsOf: source).write(to: target, options: .atomic)
        }
    }

    static func isCandidate(_ directory: URL) -> Bool {
        packages.allSatisfy { package in
            guard let manifest = try? StoredPath.relative(package + "/Manifest.json", in: directory) else { return false }
            return FileManager.default.fileExists(atPath: manifest.path)
        }
    }

    /// Verify payload identity before registration or reuse. Compilation/inference
    /// is deliberately absent from model import, browsing and integrity checks.
    static func inspect(at directory: URL) throws -> ExternalModelValidation.Inspection {
        var stamps: [ExternalModelValidation.FileStamp] = []
        for file in files {
            try Task.checkCancellation()
            let url = try StoredPath.relative(file.path, in: directory)
            let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard attributes.isRegularFile == true, attributes.fileSize.map(Int64.init) == file.size else {
                throw ExternalModelError.incomplete
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var digest = SHA256()
            var count: Int64 = 0
            while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                count += Int64(data.count)
                guard count <= file.size else { throw ExternalModelError.changed }
                digest.update(data: data)
            }
            let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == file.size, actual == file.sha256 else { throw ExternalModelError.changed }
            stamps.append(.init(name: file.path, size: UInt64(count), digest: actual))
        }
        return .init(manifest: stamps.sorted { $0.name < $1.name }, compatibility: .init(
            architecture: "SAM 2.1 Tiny", storedPrecision: "Float16", format: "Core ML / mlpackage",
            tensorCount: 0, isFullyChecked: false))
    }
}

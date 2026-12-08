import Foundation
import Darwin

// Data-only collaborators. All file opening, JSON IO, download repair and transfer logic is
// production code. Fixtures never load real models or visit the user's application data.
enum L10n { static func tr(_ text: String) -> String { text } }
enum AppRuntime { static func requireExternalExecution() throws {} }
enum AppLog { static func error(_ text: StaticString) {} }
enum AppPaths { static var training: URL { URL(fileURLWithPath: CommandLine.arguments[2]) } }
struct ValidationPrompt: Codable, Sendable, Hashable {
    let id: UUID
    var prompt: String
    var applyTrigger: Bool
    var seed: UInt64?
    init(prompt: String, applyTrigger: Bool, seed: UInt64? = nil) {
        id = UUID(); self.prompt = prompt; self.applyTrigger = applyTrigger; self.seed = seed
    }
}
enum ModelTier { case klein4B, klein9B }
struct LoRAInspection { let tier: ModelTier?; let note: String; let trigger: String? }
enum ImportableComponent {
    case sam21Tiny, transformer4B, vae, transformer9B, transformer4BBF16, transformer4BBase, transformer9BBase
    case qwen4B, qwen4B4bit, qwen8B, qwen8B4bit, qwenVLM35, qwenVLM358bit, qwenVLM3508B4bit, qwenVLM352B4bit, qwenVLM359B4bit, qwenVLM3827B4bit
}
enum ExternalModelError: Error { case incomplete }
enum ModelImportService { static let maximumJSONBytes = 4 * 1024 * 1024 }
enum ModelTensorCompatibility {
    struct Tensor { let shape: [Int]; let dtype: String }
    struct Report {}
    struct Failure: Error { let detail: String }
    static func validate(_ tensors: [String: Tensor], config: [String: Any], component: ImportableComponent) throws -> Report { Report() }
}
enum ModelSegmentationCatalog {
    static func inspect(at directory: URL) throws -> ExternalModelValidation.Inspection { throw ExternalModelError.incomplete }
}
enum ModelSetupChecks {
    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw CheckFailure(message: message) }
    }
}
struct CheckFailure: Error { let message: String }

@main enum StorageReviewChecks {
    static let prompts = [ValidationPrompt(prompt: "fixture", applyTrigger: false)]
    static func requireFailure(_ message: String, _ operation: () throws -> Void) throws {
        do { try operation() }
        catch { return }
        throw CheckFailure(message: message)
    }
    static func main() async {
        do {
            let mode = CommandLine.arguments[1]
            let root = AppPaths.training
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let store = ValidationPromptSetStore.fileURL
            switch mode {
            case "prompt-save", "prompt-delete":
                let original = try ValidationPromptSetStore.add(name: "original", prompts: prompts)
                let bytes = try Data(contentsOf: store)
                guard chmod(root.path, 0o500) == 0 else { throw POSIXError(.EACCES) }
                defer { chmod(root.path, 0o700) }
                try requireFailure("prompt store falsely reported committed \(mode)") {
                    if mode == "prompt-save" { _ = try ValidationPromptSetStore.add(name: "new", prompts: prompts) }
                    else { _ = try ValidationPromptSetStore.remove(original[0].id) }
                }
                try ModelSetupChecks.require(try Data(contentsOf: store) == bytes, "failed mutation changed committed store")
            case "prompt-read":
                _ = try ValidationPromptSetStore.add(name: "original", prompts: prompts)
                let bytes = try Data(contentsOf: store)
                guard chmod(store.path, 0) == 0 else { throw POSIXError(.EACCES) }
                defer { chmod(store.path, 0o600) }
                try requireFailure("unreadable prompt store was overwritten") {
                    _ = try ValidationPromptSetStore.add(name: "replacement", prompts: prompts)
                }
                chmod(store.path, 0o600)
                try ModelSetupChecks.require(try Data(contentsOf: store) == bytes, "unreadable store bytes changed")
            case "prompt-quarantine":
                let bytes = Data("recoverable damaged JSON".utf8)
                try bytes.write(to: store)
                guard chmod(root.path, 0o500) == 0 else { throw POSIXError(.EACCES) }
                defer { chmod(root.path, 0o700) }
                try requireFailure("failed prompt store quarantine was silently accepted") { _ = try ValidationPromptSetStore.load() }
                try ModelSetupChecks.require(try Data(contentsOf: store) == bytes, "failed quarantine lost original")
            case "prompt-success":
                try ModelSetupChecks.require(try ValidationPromptSetStore.load().isEmpty, "missing store is empty")
                let original = try ValidationPromptSetStore.add(name: "original", prompts: prompts)
                try ModelSetupChecks.require(try ValidationPromptSetStore.load() == original, "successful save persists")
                try ModelSetupChecks.require(try ValidationPromptSetStore.remove(original[0].id).isEmpty, "successful removal")
                try Data("damaged".utf8).write(to: store)
                try ModelSetupChecks.require(try ValidationPromptSetStore.load().isEmpty, "recoverable corruption")
                let copies = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("prompt-sets.corrupt.") }
                try ModelSetupChecks.require(copies.count == 1 && (try Data(contentsOf: copies[0])) == Data("damaged".utf8), "corrupt bytes preserved before replacement")
                _ = try ValidationPromptSetStore.add(name: "recovered", prompts: prompts)
            case "download":
                try await DownloadChecks.run(at: root)
            case "lora-regular", "lora-fifo":
                let file = root.appendingPathComponent("adapter.safetensors")
                if mode == "lora-fifo" { guard mkfifo(file.path, 0o600) == 0 else { throw POSIXError(.EIO) } }
                else { try safetensors().write(to: file) }
                let result = SafetensorsInspector.inspect(at: file)
                try ModelSetupChecks.require((result.tier != nil) == (mode == "lora-regular"), "LoRA header admission")
            case "model-regular", "model-fifo", "json-fifo":
                let config = root.appendingPathComponent("config.json")
                let weights = root.appendingPathComponent("diffusion_pytorch_model.safetensors")
                try Data("{}".utf8).write(to: config)
                try safetensors().write(to: weights)
                if mode != "model-regular" {
                    let bad = mode == "json-fifo" ? config : weights
                    try fm.removeItem(at: bad)
                    guard mkfifo(bad.path, 0o600) == 0 else { throw POSIXError(.EIO) }
                    try requireFailure("FIFO admitted to model inspector") { _ = try ExternalModelValidation.inspect(at: root, component: .transformer4B) }
                } else {
                    let value = try ExternalModelValidation.inspect(at: root, component: .transformer4B)
                    try ModelSetupChecks.require(value.manifest.count == 2, "regular model files inspected")
                }
            default: throw CheckFailure(message: "unknown case")
            }
            print("PASS: \(mode)")
        } catch {
            print("FAIL: \(CommandLine.arguments[1]): \(error)")
            exit(1)
        }
    }
    static func safetensors() throws -> Data {
        let header = try JSONSerialization.data(withJSONObject: ["fixture": ["dtype": "F32", "shape": [1], "data_offsets": [0, 4]]])
        var length = UInt64(header.count).littleEndian
        var data = withUnsafeBytes(of: &length) { Data($0) }
        data.append(header); data.append(Data(repeating: 0, count: 4))
        return data
    }
}

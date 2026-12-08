import Foundation

/// Outcome line shown under the Models / LoRA / Training / System actions. `isError` lets
/// the views paint failures red so an error never reads like routine status.
struct ActionMessage: Equatable, Sendable {
    private enum Content: Equatable, Sendable {
        case localized(L10n.Message)
        case joined([L10n.Message], String)
        case failure(L10n.ErrorMessage)
    }
    private let content: Content
    var text: String {
        switch content {
        case .localized(let message): L10n.tr(message)
        case .joined(let messages, let separator): L10n.tr(messages, separator: separator)
        case .failure(let error): error.text
        }
    }
    let isError: Bool

    private init(content: Content, isError: Bool) {
        self.content = content
        self.isError = isError
    }
    static func error(_ error: any Error) -> ActionMessage { .init(content: .failure(L10n.error(error)), isError: true) }
    static func ok(localized message: L10n.Message) -> ActionMessage {
        .init(content: .localized(message), isError: false)
    }
    static func error(localized message: L10n.Message) -> ActionMessage {
        .init(content: .localized(message), isError: true)
    }
    static func ok(localizedParts messages: [L10n.Message], separator: String = "") -> ActionMessage {
        .init(content: .joined(messages, separator), isError: false)
    }
    static func error(localizedParts messages: [L10n.Message], separator: String = "") -> ActionMessage {
        .init(content: .joined(messages, separator), isError: true)
    }
}

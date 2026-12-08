/// Queue feedback carries intent, not a frozen count. Deleting, duplicating or draining
/// tasks updates the displayed text through the observable queue, including on other tabs.
enum GenerationFeedback {
    case message(String)
    case localized(L10n.Message)
    case queued

    func text(pendingCount: Int) -> String {
        switch self {
        case .message(let text): return text
        case .localized(let message): return L10n.tr(message)
        case .queued:
            guard pendingCount > 0 else { return "" }
            return pendingCount == 1
                ? L10n.tr("Added to queue — \(pendingCount) task waiting")
                : L10n.tr("Added to queue — \(pendingCount) tasks waiting")
        }
    }
}

import Foundation
import Observation

@MainActor
@Observable
final class ModelsViewModel {
    let setup = ModelSetupController()
    var hfToken: String = ""
    var lastAction: ActionMessage? = nil
    /// Fired when the model setup changes so the header model chip (driven by
    /// GenerateViewModel) re-syncs immediately instead of waiting for a tab switch.
    @ObservationIgnored var onModelStateChange: (() -> Void)? = nil

    /// The input confirmed as stored in the Keychain; drives the "saved" pills.
    private var confirmedStoredToken: String?
    private(set) var tokenSaved: Bool {
        get {
            let input = hfToken.trimmingCharacters(in: .whitespacesAndNewlines)
            return !input.isEmpty && input == confirmedStoredToken
        }
        set { confirmedStoredToken = newValue ? hfToken.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
    }

    init() {
        hfToken = HFToken.current(for: .klein9B) ?? ""  // 9B = the only gated inference tier
        tokenSaved = HFToken.isStored(hfToken)
        setup.tokenProvider = { [weak self] in HFToken.effectiveInput(self?.hfToken) }
        setup.onChange = { [weak self] in self?.onModelStateChange?() }
    }

    var hasToken: Bool { HFToken.effectiveInput(hfToken) != nil }

    // MARK: Token

    func persistToken() {
        hfToken = hfToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let ok = HFToken.save(hfToken)  // Keychain, not plaintext UserDefaults
        tokenSaved = ok && HFToken.isStored(hfToken)
        if !ok {
            lastAction = .error(localized: "Couldn't update the token in the Keychain — please try again.")
        } else if HFToken.hasEnvironmentOverride {
            lastAction = .ok(localized: "Keychain updated. The HF_TOKEN set before launch still takes priority; restart without it to use this change.")
        } else if !hasToken {
            lastAction = .ok(localized: "Token removed.")
        } else {
            lastAction = .ok(localized: "Token saved to the Keychain.")
        }
    }
}

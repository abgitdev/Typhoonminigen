import Foundation

extension AppAppearance {
    /// The production preference domain. Presentation checks provide an isolated suite.
    static let shared = AppAppearance(defaults: AppRuntime.defaults)
}

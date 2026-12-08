import Foundation

// Pure CPU audit executables do not load the application's resource bundle.
extension Bundle {
    static var module: Bundle { .main }
}

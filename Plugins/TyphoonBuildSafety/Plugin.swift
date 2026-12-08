import Foundation
import PackagePlugin

/// Runs for direct Xcode/SwiftPM builds as well as the documented build wrappers.
/// All compiler caches, fixtures and generated files stay in the plugin work directory.
@main
struct TyphoonBuildSafety: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let root = context.package.directoryURL
        let work = context.pluginWorkDirectoryURL
        return [
            .prebuildCommand(
                displayName: "Verify Typhoonminigen safety and regression gates",
                executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: [root.appendingPathComponent("tools/run_target_preflight.sh").path,
                            root.path, work.path],
                outputFilesDirectory: work.appendingPathComponent("Generated", isDirectory: true)
            )
        ]
    }
}

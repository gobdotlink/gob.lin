import PackagePlugin
import Foundation

@main
struct BuildIdentity: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // Keep generated resources separate from the old Swift stamp in incremental builds.
        let resources = context.pluginWorkDirectoryURL.appendingPathComponent("Resources")
        return [.prebuildCommand(displayName: "Stamp gob.lin build identity",
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [context.package.directoryURL.appendingPathComponent("scripts/build-identity.sh").path,
                        context.package.directoryURL.path, resources.path],
            outputFilesDirectory: resources)]
    }
}

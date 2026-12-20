import Foundation

/// The build configuration each action of a scheme uses when none is chosen, from the scheme's file.
public struct SchemeConfigurations: Equatable, Sendable {
    /// The Run action's, which `xcodebuild build` also uses.
    public var run: String?
    /// The Test action's.
    public var test: String?
    /// The Analyze action's, which `xcodebuild analyze` uses.
    public var analyze: String?
    /// The Archive action's, which `xcodebuild archive` uses.
    public var archive: String?
    public init(run: String? = nil, test: String? = nil, analyze: String? = nil, archive: String? = nil) {
        self.run = run
        self.test = test
        self.analyze = analyze
        self.archive = archive
    }
    /// The configuration that xcodebuild uses for `operation` without `-configuration`, when the scheme names it.
    public func configuration(for operation: Operation) -> String? {
        switch operation {
        case .test, .discoverTests: test
        case .analyze: analyze
        case .build, .run: run
        case .archive: archive
        // An export signs an archive that is already built.
        case .export: nil
        // Package actions resolve dependencies and build nothing.
        case .resolvePackages, .resolveStrictly, .updatePackages, .resetPackageCache: nil
        }
    }
}

extension XcodeClient {
    /// Best-effort starting choices while Xcode loads its complete list.
    public func localSchemes(_ container: Container) -> [String] {
        var names = Set<String>()
        var visited = Set<String>()
        func read(_ bundle: URL) {
            guard ["xcodeproj", "xcworkspace"].contains(bundle.pathExtension),
                visited.insert(bundle.resolvingSymlinksInPath().path).inserted
            else { return }
            let directory = bundle.appendingPathComponent("xcshareddata/xcschemes")
            let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for file in files ?? [] where file.pathExtension == "xcscheme" {
                names.insert(file.deletingPathExtension().lastPathComponent)
            }
            guard bundle.pathExtension == "xcworkspace" else { return }
            for reference in Self.workspaceReferences(bundle) { read(reference) }
        }
        let bundle = URL(fileURLWithPath: container.path)
        read(bundle)
        // New projects often have no shared scheme files. A single app target gives us a likely
        // automatic scheme to validate in parallel with -list. Avoid parsing every project in a workspace.
        if names.isEmpty, container.kind == .project,
            let data = try? Data(contentsOf: bundle.appendingPathComponent("project.pbxproj")),
            let project = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let objects = project["objects"] as? [String: [String: Any]]
        {
            let apps = objects.values.filter {
                $0["isa"] as? String == "PBXNativeTarget"
                    && $0["productType"] as? String == "com.apple.product-type.application"
            }
            if apps.count == 1, let name = apps.first?["name"] as? String, !name.isEmpty { names.insert(name) }
        }
        return names.sorted()
    }

    private func schemeRoot(_ container: Container, scheme: String) -> XMLElement? {
        guard !scheme.contains("/") else { return nil }
        let file = scheme + ".xcscheme"
        for bundle in Self.bundles(container) {
            for path in ["xcshareddata/xcschemes/" + file, "xcuserdata/\(NSUserName()).xcuserdatad/xcschemes/" + file] {
                guard let data = try? Data(contentsOf: bundle.appendingPathComponent(path)),
                    let root = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]).rootElement()
                else { continue }
                return root
            }
        }
        return nil
    }

    public func launchSettings(_ container: Container, scheme: String) -> LaunchSettings {
        guard let action = schemeRoot(container, scheme: scheme)?.elements(forName: "LaunchAction").first
        else { return LaunchSettings() }
        var rows: [LaunchSettings.Row] = []
        for item in action.elements(forName: "CommandLineArguments").first?.elements(forName: "CommandLineArgument")
            ?? []
        {
            guard let value = item.attribute(forName: "argument")?.stringValue else { continue }
            rows.append(.init(value: value, enabled: item.attribute(forName: "isEnabled")?.stringValue != "NO"))
        }
        for item in action.elements(forName: "EnvironmentVariables").first?.elements(forName: "EnvironmentVariable")
            ?? []
        {
            guard let key = item.attribute(forName: "key")?.stringValue, !key.isEmpty, !key.contains("=") else {
                continue
            }
            rows.append(
                .init(
                    key: key, value: item.attribute(forName: "value")?.stringValue ?? "",
                    enabled: item.attribute(forName: "isEnabled")?.stringValue != "NO"))
        }
        return LaunchSettings(rows: rows)
    }

    /// The build configuration each of the scheme's actions uses by default, from its shared or personal scheme
    /// file. Empty for a scheme that Xcode generates, which has no file.
    public func schemeConfigurations(_ container: Container, scheme: String) -> SchemeConfigurations {
        guard let root = schemeRoot(container, scheme: scheme) else { return SchemeConfigurations() }
        func configuration(_ action: String) -> String? {
            guard
                let name = root.elements(forName: action).first?.attribute(forName: "buildConfiguration")?
                    .stringValue, !name.isEmpty
            else { return nil }
            return name
        }
        return SchemeConfigurations(
            run: configuration("LaunchAction"), test: configuration("TestAction"),
            analyze: configuration("AnalyzeAction"), archive: configuration("ArchiveAction"))
    }

    /// The project or workspace and, for a workspace, the projects and workspaces it refers to.
    static func bundles(_ container: Container) -> [URL] {
        var bundles: [URL] = []
        var visited = Set<String>()
        func read(_ bundle: URL) {
            guard ["xcodeproj", "xcworkspace"].contains(bundle.pathExtension),
                visited.insert(bundle.resolvingSymlinksInPath().path).inserted
            else { return }
            bundles.append(bundle)
            guard bundle.pathExtension == "xcworkspace" else { return }
            for reference in Self.workspaceReferences(bundle) { read(reference) }
        }
        read(URL(fileURLWithPath: container.path))
        return bundles
    }

    /// The projects and workspaces a workspace refers to, in its order.
    static func workspaceReferences(_ bundle: URL) -> [URL] {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("contents.xcworkspacedata")),
            let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
            let root = document.rootElement()
        else { return [] }
        let containerRoot = bundle.deletingLastPathComponent()
        var references: [URL] = []
        func walk(_ element: XMLElement, relativeTo base: URL) {
            var location = base
            if let reference = element.attribute(forName: "location")?.stringValue {
                let parts = reference.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return }
                let path = String(parts[1])
                switch parts[0] {
                case "group": location = base.appendingPathComponent(path)
                case "container": location = containerRoot.appendingPathComponent(path)
                case "self": location = bundle.appendingPathComponent(path)
                case "absolute": location = URL(fileURLWithPath: path)
                default: return
                }
            }
            if element.name == "FileRef" {
                references.append(location)
            } else {
                for child in element.children ?? [] {
                    if let child = child as? XMLElement { walk(child, relativeTo: location) }
                }
            }
        }
        walk(root, relativeTo: containerRoot)
        return references
    }
}

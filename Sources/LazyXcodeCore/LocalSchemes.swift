import Foundation

extension XcodeClient {
    private func schemeFiles(_ container: Container, named scheme: String? = nil) -> [String: URL] {
        var schemes: [String: URL] = [:]
        var visited = Set<String>()
        func read(_ bundle: URL) {
            if scheme != nil && !schemes.isEmpty { return }
            guard ["xcodeproj", "xcworkspace"].contains(bundle.pathExtension),
                visited.insert(bundle.resolvingSymlinksInPath().path).inserted
            else { return }
            var paths = ["xcshareddata/xcschemes"]
            if scheme != nil { paths.append("xcuserdata/\(NSUserName()).xcuserdatad/xcschemes") }
            for path in paths {
                let directory = bundle.appendingPathComponent(path)
                let files = try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                for file in files ?? [] where file.pathExtension == "xcscheme" {
                    let name = file.deletingPathExtension().lastPathComponent
                    if scheme == nil || name == scheme { schemes[name] = file }
                    if scheme != nil && !schemes.isEmpty { return }
                }
            }
            guard bundle.pathExtension == "xcworkspace" else { return }
            for reference in Self.workspaceReferences(bundle) { read(reference) }
        }
        read(URL(fileURLWithPath: container.path))
        return schemes
    }

    public func launchSettings(_ container: Container, scheme: String) -> LaunchSettings {
        guard let url = schemeFiles(container, named: scheme)[scheme],
            let data = try? Data(contentsOf: url),
            let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
            let action = document.rootElement()?.elements(forName: "LaunchAction").first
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

    /// Best-effort starting choices while Xcode loads its complete list.
    public func localSchemes(_ container: Container) -> [String] {
        var names = Set(schemeFiles(container).keys)
        let bundle = URL(fileURLWithPath: container.path)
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

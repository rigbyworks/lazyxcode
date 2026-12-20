import Foundation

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

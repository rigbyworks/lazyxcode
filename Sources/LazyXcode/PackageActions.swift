import Foundation
import LazyXcodeCore

extension WorkspaceModel {
    func showPackages() {
        cancelPending()
        closeMenu()
        let operations: [LazyXcodeCore.Operation] = [
            .resolvePackages, .resolveStrictly, .updatePackages, .resetPackageCache,
        ]
        let actions = operations.compactMap { operation -> MenuItem? in
            guard let title = operation.packageTitle else { return nil }
            return MenuItem(title) { [weak self] in self?.requestPackages(operation, title: title) }
        }
        var lines = ["Packages · \(container.name)", "[Enter] Package actions", ""]
        do {
            let pins = try PackagePin.read(in: container)
            if pins.isEmpty {
                lines.append("No pins in Package.resolved. Choose Resolve packages to fetch dependencies.")
            }
            for pin in pins {
                lines += ["\(pin.name)  \(pin.reference)", "  \(pin.location)", ""]
            }
        } catch { lines.append(error.localizedDescription) }
        showDetail(lines.joined(separator: "\n"), actions: actions)
    }

    private func requestPackages(_ operation: LazyXcodeCore.Operation, title: String) {
        closeMenu()
        let question: String
        switch operation {
        case .updatePackages: question = "Update packages to the newest allowed versions?"
        case .resetPackageCache: question = "Clear this project's package checkout and resolve again?"
        default:
            queue(operation)
            return
        }
        showMenu(
            question,
            [
                MenuItem("Cancel") { self.closeMenu() },
                MenuItem(title) {
                    self.closeMenu()
                    self.queue(operation)
                },
            ], promptKind: .permission)
        menu?.searchable = false
    }
}

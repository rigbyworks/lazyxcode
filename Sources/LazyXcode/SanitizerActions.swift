import LazyXcodeCore

extension WorkspaceModel {
    var sanitizerLabel: String {
        guard sanitizers != Sanitizers() else { return "" }
        return (pinSanitizers ? "Pinned " : "Next ") + sanitizers.label
    }

    func sanitizerItems(refresh: @escaping @MainActor () -> Void) -> [MenuItem] {
        func toggle(_ title: String, _ enabled: Bool, change: @escaping @MainActor () -> Void) -> MenuItem {
            MenuItem("\(title): \(enabled ? "on" : "off")", id: title) {
                let previous = self.sanitizers.mode
                change()
                if let previous, let current = self.sanitizers.mode, previous != current {
                    self.status = "\(previous.rawValue) off. ASan and TSan cannot run together."
                } else {
                    self.status =
                        self.sanitizerLabel.isEmpty ? "Sanitizers off" : "\(self.sanitizerLabel) · Separate build"
                }
                refresh()
                let index = self.menu?.items.firstIndex { $0.id == title } ?? 0
                self.menu?.index = index
            }
        }
        return [
            toggle("Address Sanitizer", sanitizers.mode == .address) {
                self.sanitizers.mode = self.sanitizers.mode == .address ? nil : .address
            },
            toggle("Thread Sanitizer", sanitizers.mode == .thread) {
                self.sanitizers.mode = self.sanitizers.mode == .thread ? nil : .thread
            },
            toggle("Undefined Behavior Sanitizer", sanitizers.undefinedBehavior) {
                self.sanitizers.undefinedBehavior.toggle()
            },
            toggle("Pin sanitizers for session", pinSanitizers) { self.pinSanitizers.toggle() },
        ]
    }
}

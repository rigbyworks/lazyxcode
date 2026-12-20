import Foundation
import LazyXcodeCore

struct Recording {
    let device: String
    let stop = AsyncStream<Void>.makeStream()
    enum Phase { case preparing, recording, saving }
    var phase = Phase.preparing

    var action: String {
        switch phase {
        case .preparing: "Cancel"
        case .recording: "Stop and save"
        case .saving: "Saving"
        }
    }

    var message: String {
        switch phase {
        case .preparing: "Starting recording of \(device)..."
        case .recording: "Recording \(device)"
        case .saving: "Saving recording of \(device)..."
        }
    }
}

extension WorkspaceModel {
    func captureActions(for device: Destination? = nil) -> [MenuItem] {
        if let recording {
            return [
                MenuItem("Record · Stop \(recording.device)") {
                    self.closeMenu()
                    self.showingDevices = false
                    self.stopRecording()
                }
            ]
        }
        return [
            MenuItem("Screenshot") { self.startCapture(device ?? self.destination, video: false) },
            MenuItem("Record") { self.startCapture(device ?? self.destination, video: true) },
            MenuItem("Clean status bar: \(cleanStatusBar ? "on" : "off")") {
                self.closeMenu()
                self.cleanStatusBar.toggle()
                self.status = "Clean status bar \(self.cleanStatusBar ? "on" : "off")"
                if self.showingDevices { self.deviceStatus = self.status }
            },
        ]
    }

    private func startCapture(_ device: Destination?, video: Bool) {
        closeMenu()
        guard !shuttingDown, captureTask == nil else { return }
        guard let device else {
            status = "Choose a simulator or device first"
            return
        }
        guard !isErasing(device) else { return }
        showingDevices = false
        recording = video ? Recording(device: device.name) : nil
        let stop = recording?.stop.stream
        status = recording?.message ?? "Taking screenshot of \(device.name)..."
        showDetail(status)
        let task = Task { [cleanStatusBar] in
            defer {
                recording = nil
                capturing = nil
            }
            let text: String
            do {
                let capture = try await client.capture(
                    device, clean: cleanStatusBar, directory: captureDirectory, stateRoot: preferencesRoot, until: stop
                ) { @MainActor in
                    guard !Task.isCancelled, self.captureTask?.isCancelled == false,
                        let current = self.recording, current.phase == .preparing
                    else { return }
                    self.recording?.phase = .recording
                    if self.status == current.message { self.status = "Recording \(current.device)" }
                    if self.cloudMode, self.savedLocalOutput.detail == current.message {
                        self.savedLocalOutput.detail = self.recording?.message
                    } else if self.detailText == current.message {
                        self.detailText = self.recording?.message
                    }
                }
                text = capture.file.path
                status = capture.warning ?? "\(video ? "Recording" : "Screenshot") saved · [y] Copy path"
            } catch is CancellationError {
                status = "Capture cancelled"
                text = status
            } catch {
                status = "Capture failed"
                text = error.localizedDescription
            }
            if cloudMode {
                savedLocalOutput = OutputPosition(follow: false, detail: text)
            } else {
                showDetail(text)
            }
        }
        capturing = (device, task)
    }

    func stopRecording() {
        guard let recording, recording.phase != .saving else { return }
        if recording.phase == .preparing {
            captureTask?.cancel()
            return
        }
        self.recording?.phase = .saving
        recording.stop.continuation.yield()
        recording.stop.continuation.finish()
        if let message = self.recording?.message {
            status = message
            if !cloudMode { showDetail(message) }
        }
    }
}

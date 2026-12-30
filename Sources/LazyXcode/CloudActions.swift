import Foundation
import LazyXcodeCore

extension WorkspaceModel {
    func toggleMode() {
        cancelPending()
        closeMenu()
        outputHighlight = nil
        let current = OutputPosition(
            offset: outputOffset, follow: follow, detail: detailText, actions: detailActions, paused: pausedOutput)
        if cloudMode { savedCloudOutput = current } else { savedLocalOutput = current }
        cancelCloudDetails()
        cloudMode.toggle()
        cloudNotice = nil
        let restored = cloudMode ? savedCloudOutput : savedLocalOutput
        detailText = restored.detail
        detailActions = restored.actions
        pausedOutput = restored.paused
        outputOffset = restored.offset
        follow = restored.follow
        buildRow = 0
        if cloudMode { refreshCloud(offerSetup: true) }
    }
    /// Loads the selected product's runs. With `offerSetup`, as when the person switches to Cloud or presses r, an
    /// account that isn't set up opens the setup form; timed refreshes only report it.
    func refreshCloud(older: Bool = false, offerSetup: Bool = false) {
        if offerSetup { cloudNotice = nil }
        guard cloudMode, !cloudRefreshing else { return }
        let token = cloudGeneration
        let advance = older && selectedCloud?.id == cloudPage.items.last?.id
        cloudRefreshing = true
        cloudLastRefresh = Date()
        cloudRefresh = Task {
            defer {
                if token == cloudGeneration {
                    cloudRefreshing = false
                    cloudRefresh = nil
                }
            }
            do {
                let cloud: CloudClient
                if let cloudClient {
                    cloud = cloudClient
                } else {
                    cloud = makeCloudClient(
                        try CloudCredentials.load(
                            environment: environment, root: preferencesRoot, keys: cloudKeys))
                    cloudClient = cloud
                }
                if cloudProducts.isEmpty {
                    let products = try await cloud.products()
                    try Task.checkCancellation()
                    guard token == cloudGeneration else { return }
                    cloudProducts = products
                    if !products.contains(where: { $0.id == cloudProduct }) {
                        cloudProduct = products.count == 1 ? products[0].id : ""
                        cloudWorkflow = ""
                    }
                }
                guard !cloudProduct.isEmpty else {
                    cloudStatus =
                        cloudProducts.isEmpty ? "No Xcode Cloud products visible to this key" : "Choose a product"
                    // Opening a menu cancels the pending load, such as the setup form's key check.
                    if cloudMode && menu == nil && textPrompt == nil && !loading {
                        openCloudProducts(prompting: !cloudProducts.isEmpty)
                    }
                    return
                }
                let workflows = try await cloud.workflows(cloudProduct)
                try Task.checkCancellation()
                guard token == cloudGeneration else { return }
                cloudWorkflows = workflows
                if !workflows.contains(where: { $0.id == cloudWorkflow }) { cloudWorkflow = "" }
                let page = try await cloud.runs(
                    product: cloudProduct, workflow: cloudWorkflow, cursor: older ? cloudPage.next : "")
                try Task.checkCancellation()
                guard token == cloudGeneration else { return }
                cloudPage.merge(page, older: older)
                if !older {
                    // Runs loaded as older pages aren't on the first page, so an active one would never finish.
                    let fresh = Set(page.items.map(\.id))
                    for run in cloudPage.items.filter({ $0.active && !fresh.contains($0.id) }).prefix(5) {
                        let update = try? await cloud.run(run.id)
                        try Task.checkCancellation()
                        guard token == cloudGeneration else { return }
                        if let update { cloudPage.update(update) }
                    }
                }
                if !cloudPage.items.contains(where: { $0.id == selectedCloudID }) {
                    selectedCloudID = cloudPage.items.first?.id
                }
                if advance, let id = page.items.first?.id { selectedCloudID = id }
                cloudStatus = "Connected · refreshed \(Date().formatted(date: .omitted, time: .standard))"
                if let warning = await cloud.credentials.warning { cloudStatus += "\n" + warning }
                preferences.cloudProducts[container.path] = cloudProduct
                preferences.cloudWorkflows[container.path] = cloudWorkflow
                savePreferences()
                if let notice = cloudNotice, Date().timeIntervalSince(notice.at) >= 10 { cloudNotice = nil }
                if cloudMode, let id = selectedCloud?.id { loadCloudDetails(id, force: offerSetup) }
            } catch {
                if !Task.isCancelled && token == cloudGeneration {
                    cloudStatus = error.localizedDescription + (cloudPage.items.isEmpty ? "" : "\nShowing stale data")
                    cloudNotice = nil
                    if error is CloudNotConfigured, offerSetup, cloudMode, menu == nil, textPrompt == nil {
                        setUpCloud()
                    }
                }
            }
        }
    }
    func selectCloud(_ id: String) {
        cancelPending()
        outputHighlight = nil
        cloudNotice = nil
        selectedCloudID = id
        detailText = nil
        detailActions = []
        pausedOutput = nil
        outputOffset = 0
        follow = true
        loadCloudDetails(id)
    }
    /// Whether the Output pane shows a build's summary, which keeps updating while it's scrolled.
    var showingCloudSummary: Bool {
        cloudMode && detailText == nil
            && !(cloudRaw && selectedCloud.map { cloudDetails[$0.id]?.complete == true } == true)
    }
    /// Loads a run's details unless they're loading or, without `force`, can't have changed.
    func loadCloudDetails(_ id: String, force: Bool = false) {
        guard let cloud = cloudClient, let run = cloudPage.items.first(where: { $0.id == id }) else { return }
        if case .loading(id) = cloudDetailLoad { return }
        cancelCloudDetails()
        if !force, cloudDetails[id]?.settled(for: run) == true {
            cloudDetailLoad = nil
            loadCloudLogs(automatic: true)
            return
        }
        cloudDetailLoad = .loading(id)
        cloudDetailTask = Task {
            do {
                let details = try await cloud.details(run) { await self.showPartialCloudDetails($0) }
                try Task.checkCancellation()
                cloudDetailLoad = nil
                cloudDetailTask = nil
                let previous = cloudDetails[id]?.artifacts.filter(\.isLog).map(\.logFingerprint)
                if previous != details.artifacts.filter(\.isLog).map(\.logFingerprint) { cloudLogs[id] = nil }
                cloudDetails[id] = details
                loadCloudLogs(automatic: true)
            } catch {
                guard !Task.isCancelled else { return }
                cloudDetailLoad = .failed(id, error.localizedDescription)
                cloudDetailTask = nil
            }
        }
    }
    /// Fills in the summary as details arrive. A reload keeps showing the complete details it will replace.
    private func showPartialCloudDetails(_ details: CloudDetails) {
        guard !Task.isCancelled, cloudDetails[details.run.id]?.complete != true else { return }
        cloudDetails[details.run.id] = details
    }
    func cancelCloudDetails() {
        cloudDetailTask?.cancel()
        cloudDetailTask = nil
        if case .loading = cloudDetailLoad { cloudDetailLoad = nil }
    }
    func cloudSummary(for run: CloudResource) -> String {
        let details = cloudDetails[run.id]
        let summary =
            details?.text(run: run, page: cloudPage, now: clock)
            ?? CloudDetails.summary(run: run, page: cloudPage, now: clock)
        let complete = details?.complete == true
        switch cloudDetailLoad {
        case .failed(run.id, let message):
            return summary + "\n\nCould not load build details: \(message)\n[r] Retry"
        case .loading(run.id) where !complete:
            return summary + "\n\nLoading build details..."
        default:
            return complete ? summary : summary + "\n\n[r] Load build details"
        }
    }
    func openCloudSetting() {
        switch buildRow {
        case 0: openCloudProducts()
        case 1:
            let all = MenuItem("All workflows") { self.chooseCloudWorkflow("") }
            showMenu(
                "Workflow",
                [all]
                    + cloudWorkflows.map { workflow in
                        MenuItem(workflow.name, id: workflow.id) { self.chooseCloudWorkflow(workflow.id) }
                    })
        default: showDetail(cloudInformation)
        }
    }
    func openCloudProducts(prompting: Bool = false) {
        let shouldPrompt = prompting && !cloudProducts.isEmpty
        showMenu(
            "Cloud product",
            cloudProducts.map { product in
                MenuItem(product.name, id: product.id) {
                    self.closeMenu()
                    self.cloudProduct = product.id
                    self.cloudWorkflow = ""
                    self.resetCloudSelection()
                    self.refreshCloud()
                }
            },
            promptKind: shouldPrompt ? .question : nil,
            promptMessage: shouldPrompt ? "Choose an Xcode Cloud product" : nil)
    }
    func chooseCloudWorkflow(_ id: String) {
        closeMenu()
        cloudWorkflow = id
        resetCloudSelection()
        refreshCloud()
    }
    func resetCloudSelection() {
        cancelPending()
        cancelCloudDetails()
        cloudRefresh?.cancel()
        cloudRefresh = nil
        cloudRefreshing = false
        cloudGeneration = UUID()
        cloudPage = CloudPage(items: [], included: [], next: "")
        selectedCloudID = nil
        cloudDetailLoad = nil
        cloudDetails = [:]
        cloudLogs = [:]
        detailText = nil
        detailActions = []
        outputOffset = 0
    }
    func openArtifacts(resultsOnly: Bool = false) {
        guard let run = selectedCloud, let details = cloudDetails[run.id] else {
            if case .loading = cloudDetailLoad {
                status = "Wait for build details to load"
            } else {
                status = "Press r to load build details"
            }
            return
        }
        let artifacts = resultsOnly ? details.testResultBundles : details.artifacts
        guard !artifacts.isEmpty else {
            let tests = details.actions.filter(\.isTest)
            if !details.complete {
                status = "Wait for build details to load"
            } else if let problem = (resultsOnly ? tests : details.actions).flatMap(\.problems).first {
                status = problem
            } else if !resultsOnly {
                status = "No artifacts in this run"
            } else if tests.isEmpty {
                status = "This run has no test action"
            } else if tests.contains(where: \.action.active) {
                status = "Test results aren't ready yet"
            } else {
                status = "No test-result artifacts in this run"
            }
            return
        }
        showMenu(
            resultsOnly ? "Test-result artifact" : "Download artifact",
            artifacts.map { artifact in
                MenuItem("\(artifact.name) · \(Int(artifact.attributes["fileSize"].number)) bytes", id: artifact.id) {
                    self.downloadArtifact(artifact, run: run, inspect: resultsOnly)
                }
            })
    }
    func downloadArtifact(_ artifact: CloudResource, run: CloudResource, inspect: Bool) {
        guard let cloud = cloudClient, let store = manager?.store else { return }
        load("Downloading \(artifact.name)... Esc or x cancels") {
            let destination = try store.artifactURL(run: run.id, artifact: artifact.id, name: artifact.name)
            let file = try await cloud.download(artifact, to: destination)
            try Task.checkCancellation()
            self.closeMenu()
            self.status = "Downloaded \(file.path)"
            if inspect {
                let result = try await ResultArchive.expandAsync(file)
                try Task.checkCancellation()
                self.resultMenu(path: result.path, record: nil)
            } else {
                self.showDetail("Downloaded \(artifact.name)\n\n\(file.path)")
            }
        }
    }
    func toggleOutput() {
        pausedOutput = nil
        outputHighlight = nil
        detailText = nil
        detailActions = []
        outputOffset = 0
        follow = true
        guard cloudMode else {
            raw.toggle()
            pageEnd = nil
            newerPages = []
            outputVersion = -1
            tick()
            return
        }
        cloudRaw.toggle()
        loadCloudLogs()
    }
    /// Loads the selected run's logs for the raw view. An `automatic` load, after a refresh, waits for its turn
    /// instead of cancelling a download or closing off an open menu.
    func loadCloudLogs(automatic: Bool = false) {
        guard !automatic || cloudMode && !loading && menu == nil && textPrompt == nil else { return }
        guard cloudRaw, let run = selectedCloud, cloudLogs[run.id] == nil,
            let details = cloudDetails[run.id], details.complete, let cloud = cloudClient, let store = manager?.store
        else { return }
        let artifacts = details.artifacts.filter(\.isLog)
        load("Downloading build logs...") {
            var text = ""
            var remainingFiles = 64
            var remainingBytes = 256 * 1024
            var truncated = false
            for artifact in artifacts {
                if remainingFiles == 0 || remainingBytes == 0 {
                    truncated = true
                    break
                }
                let path = try store.artifactURL(run: run.id, artifact: artifact.id, name: artifact.name)
                let file = try await cloud.download(artifact, to: path)
                try Task.checkCancellation()
                var source = file
                if file.pathExtension.lowercased() == "zip" {
                    source = try await ResultArchive.expandAsync(file, requireResult: false)
                    try Task.checkCancellation()
                }
                let excerpt = try await CloudLogReader.read(
                    source, maxFiles: remainingFiles, maxBytes: remainingBytes)
                try Task.checkCancellation()
                remainingFiles -= excerpt.filesRead
                remainingBytes -= excerpt.bytesRead
                truncated = truncated || excerpt.truncated
                text += excerpt.text
            }
            if truncated { text += "\n\nEarlier log content omitted. Open the downloaded artifact for complete logs." }
            // A refresh can find new logs while these download.
            let current = self.cloudDetails[run.id]?.artifacts.filter(\.isLog).map(\.logFingerprint)
            guard current == artifacts.map(\.logFingerprint) else {
                self.loadCloudLogs()
                return
            }
            self.cloudLogs[run.id] = text.isEmpty ? "No log artifacts available" : text
        }
    }
}

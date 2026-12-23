import CryptoKit
import Foundation
import LazyXcodeCore

/// The values the Xcode Cloud setup form has collected so far.
struct CloudSetupDraft {
    var file: String
    var key: P256.Signing.PrivateKey
    var keyID = ""
    var issuerID = ""
}

extension WorkspaceModel {
    /// The account the setup form saved, or nil before setup.
    var cloudAccount: CloudAccount? { try? CloudAccount.load(root: preferencesRoot) }

    /// The `:` menu's entries for the saved key, in Cloud mode.
    func cloudAccountItems() -> [MenuItem] {
        guard let account = cloudAccount else {
            return [MenuItem("Set up Xcode Cloud...") { self.setUpCloud() }]
        }
        return [
            MenuItem("Change App Store Connect key (\(account.keyID))...") { self.setUpCloud() },
            MenuItem("Remove App Store Connect key (\(account.keyID))...") { self.confirmRemoveCloudAccount(account) },
        ]
    }

    /// Step 1 of 3: the `.p8` file. Its key is read once and kept in memory until the form saves it.
    func setUpCloud(path: String = "", error: String? = nil) {
        promptText(
            "Set up Xcode Cloud · 1 of 3",
            detail: "The AuthKey_<key id>.p8 from App Store Connect › Users and Access › Integrations",
            label: "Key file", text: path, error: error
        ) { text in
            let file = CloudAccount.expandPath(text, relativeTo: FileManager.default.currentDirectoryPath)
            do {
                let draft = CloudSetupDraft(file: file, key: try CloudAccount.readKeyFile(file))
                self.askCloudKeyID(draft)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    /// Step 2 of 3: the key ID, filled in from an App Store Connect file name.
    func askCloudKeyID(_ draft: CloudSetupDraft) {
        let saved = cloudAccount
        let guess = CloudAccount.keyID(fromFileName: draft.file) ?? saved?.keyID ?? ""
        promptText(
            "Set up Xcode Cloud · 2 of 3", detail: "The key's ID, shown beside it in App Store Connect",
            label: "Key ID", text: draft.keyID.isEmpty ? guess : draft.keyID
        ) { text in
            let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CloudAccount.validKeyID(id) else { return "Enter the key ID, such as 2X9R4HXF34" }
            var draft = draft
            draft.keyID = id
            if draft.issuerID.isEmpty { draft.issuerID = saved?.issuerID ?? "" }
            self.askCloudIssuer(draft)
            return nil
        }
    }

    /// Step 3 of 3: the issuer ID. Submitting checks the key with App Store Connect before saving it.
    func askCloudIssuer(_ draft: CloudSetupDraft, error: String? = nil) {
        promptText(
            "Set up Xcode Cloud · 3 of 3", detail: "The Issuer ID shown above the team keys in App Store Connect",
            label: "Issuer ID", text: draft.issuerID, error: error
        ) { text in
            let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CloudAccount.validIssuerID(id) else {
                return "Enter the issuer ID, such as 57246542-96fe-1a63-e053-0824d011072a"
            }
            var draft = draft
            draft.issuerID = id
            self.verifyCloudSetup(draft)
            return nil
        }
    }

    /// Lists the account's Xcode Cloud products with the key, and saves the key only if that works.
    func verifyCloudSetup(_ draft: CloudSetupDraft) {
        let client = makeCloudClient(
            CloudCredentials(issuer: draft.issuerID, keyID: draft.keyID, privateKey: draft.key))
        load("Checking the key with App Store Connect... Esc cancels") {
            let products: [CloudResource]
            do {
                products = try await client.products()
            } catch {
                try Task.checkCancellation()
                self.askCloudIssuer(draft, error: error.localizedDescription)
                return
            }
            try Task.checkCancellation()
            try CloudAccount(issuerID: draft.issuerID, keyID: draft.keyID)
                .save(key: draft.key, root: self.preferencesRoot, keys: self.cloudKeys)
            let overridden = CloudCredentials.environmentOverrides(self.environment)
            if !overridden {
                self.resetCloudSelection()
                self.cloudClient = client
                self.cloudProducts = []
                if self.cloudMode { self.refreshCloud() }
            }
            let found =
                products.isEmpty
                ? "No Xcode Cloud products are visible to this key."
                : "Found \(products.count) Xcode Cloud product\(products.count == 1 ? "" : "s")."
            self.status =
                overridden
                ? "Saved the key, but the LAZYXCODE_ASC_* variables override it until you unset them."
                : "Saved the key to your keychain. \(found)"
            self.offerToTrashKeyFile(draft.file)
        }
    }

    /// Once the key is in the keychain, lazyxcode no longer needs the `.p8` file.
    func offerToTrashKeyFile(_ file: String) {
        let name = URL(fileURLWithPath: file).lastPathComponent
        showMenu(
            "Key file",
            [
                MenuItem("Move \(name) to the Trash") {
                    self.closeMenu()
                    do {
                        try FileManager.default.trashItem(at: URL(fileURLWithPath: file), resultingItemURL: nil)
                        self.status = "Moved \(name) to the Trash"
                    } catch {
                        self.status = "Could not move \(name) to the Trash: \(error.localizedDescription)"
                    }
                },
                MenuItem("Keep \(name)") { self.closeMenu() },
            ],
            promptKind: .question,
            promptMessage:
                "The key is in your keychain, so lazyxcode no longer reads \(name). App Store Connect lets you download a key only once, so keep a copy in a password manager if you may need it elsewhere."
        )
    }

    func confirmRemoveCloudAccount(_ account: CloudAccount) {
        showMenu(
            "Remove key \(account.keyID)",
            [
                MenuItem("Remove the key from lazyxcode and the keychain") {
                    self.closeMenu()
                    self.removeCloudAccount()
                },
                MenuItem("Cancel") { self.closeMenu() },
            ], nested: true, promptKind: .question,
            promptMessage:
                "Setting up Xcode Cloud again needs the .p8 file. The key stays valid in App Store Connect until you revoke it there."
        )
    }

    func removeCloudAccount() {
        do {
            try CloudAccount.remove(root: preferencesRoot, keys: cloudKeys)
        } catch {
            status = error.localizedDescription
            return
        }
        resetCloudSelection()
        cloudClient = nil
        cloudProducts = []
        cloudWorkflows = []
        cloudStatus = CloudNotConfigured().localizedDescription
        status = "Removed the App Store Connect key"
    }
}

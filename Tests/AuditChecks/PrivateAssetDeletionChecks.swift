import Foundation

extension PrivacyDeletionChecks {
    @MainActor static func privateAssetDeletion(_ action: String, root: URL) async throws {
        AppPaths.bootstrap()
        let name = "SyntheticPrivateAdapter.safetensors"
        let trigger = "SyntheticPrivateTrigger"
        let about = "SyntheticPrivateDescription"
        let survivor = "SyntheticUnrelatedAdapter.safetensors"
        let owned = AppPaths.loras.appendingPathComponent(name)
        try write(Data("synthetic adapter bytes; no model is loaded".utf8), to: owned)
        let item = LoRAItem(id: name, fileName: name, url: owned, tier: nil, note: "", trigger: trigger, about: about)
        let store = LoRAStore()
        let files = [AppPaths.logFile, AppPaths.logFile.appendingPathExtension("1"),
                     AppPaths.legacyLogFile, AppPaths.legacyLogFile.appendingPathExtension("1")]
        if action == "privateLoRALogs" || action == "privateCardLogs" {
            let token = action == "privateLoRALogs" ? name : "custom.synthetic-private-id"
            let nearName = token + ".unrelated"
            AppLog.fixtureLegacyInfo("legacy private event " + token)
            AppLog.fixtureLegacyInfo("legacy survivor " + nearName)
            AppLog.fixtureLegacyInfo("unrelated diagnostic survives")
            for file in files {
                try write(Data(("legacy private event " + token + "\nunrelated diagnostic survives\nlegacy survivor " + nearName + "\n").utf8), to: file)
            }
            if action == "privateLoRALogs" { try await store.delete(item) }
            else {
                let cards = CustomRecipeStore()
                let recipe = SceneRecipe(id: token, studio: "custom.synthetic", title: "Synthetic card",
                    subjectExample: "Synthetic subject", chipIDs: [], note: "", badge: .green, featured: false)
                try require(cards.save(recipe), "Synthetic card setup failed")
                try require(cards.remove(token), "Private card deletion failed")
            }
            for file in files {
                let contents = try String(contentsOf: file, encoding: .utf8)
                try require(!contents.contains("private event " + token), "Private asset token survives in a log generation")
                try require(contents.contains(nearName), "Deleting an identity erased a longer unrelated identity")
                try require(contents.contains("unrelated diagnostic survives"), "Unrelated log was removed")
            }
            try require(!AppLog.shared.recent().joined().contains("private event " + token), "Private asset token survives in memory log")
        } else {
            let triggers = AppPaths.loras.appendingPathComponent(".triggers.json")
            let cards = AppPaths.loras.appendingPathComponent(".cards.json")
            let quarantine = AppPaths.loras.appendingPathComponent(".triggers.json.corrupt.100")
            if action == "privateLoRASidecars" {
                let dict: [String: Any] = [name: trigger, survivor: "unrelated trigger", "wrongType": 42]
                try JSONSerialization.data(withJSONObject: dict).write(to: triggers)
                try JSONSerialization.data(withJSONObject: dict).write(to: quarantine)
                try JSONSerialization.data(withJSONObject: [name: ["about": about], survivor: ["about": "unrelated description"], "wrongType": 42]).write(to: cards)
                try await store.delete(item)
                let entries = try fm.contentsOfDirectory(at: AppPaths.loras, includingPropertiesForKeys: nil)
                for file in entries where file.lastPathComponent.hasPrefix(".triggers.json") || file.lastPathComponent.hasPrefix(".cards.json") {
                    let data = try Data(contentsOf: file)
                    for token in [name, trigger, about] {
                        try require(data.range(of: Data(token.utf8)) == nil, "Private adapter metadata survives in sidecar/quarantine")
                    }
                    let retained = try JSONSerialization.jsonObject(with: data) as! [String: Any]
                    try require(retained[survivor] != nil && retained["wrongType"] as? Int == 42, "Unrelated recoverable metadata lost")
                }
                try require(!fm.fileExists(atPath: owned.path), "Deleted adapter remains")
                try require(entries.filter { $0.lastPathComponent.contains(".corrupt.") }.count == 1, "Deletion created a new private backup")
            } else {
                try JSONSerialization.data(withJSONObject: [name: trigger]).write(to: triggers)
                if action == "privateLoRAUnreadableBackup" {
                    try Data(("malformed { " + name + trigger).utf8).write(to: quarantine)
                } else {
                    // A sidecar-shaped symlink must never make deletion modify an outside file.
                    let outside = root.appendingPathComponent("outside-sidecar.json")
                    try Data(("protected " + trigger).utf8).write(to: outside)
                    try fm.createSymbolicLink(at: quarantine, withDestinationURL: outside)
                }
                var failed = false
                do { try await store.delete(item) } catch { failed = true }
                try require(failed, "Unsafe/unparseable backup cleanup falsely reported success")
                try require(fm.fileExists(atPath: owned.path), "Adapter disappeared before incomplete cleanup could be retried")
                try require(try String(contentsOf: triggers, encoding: .utf8).contains(trigger), "Refused cleanup changed live metadata")
            }
        }
        print("PASS: \(action) — private asset erasure, survivor preservation and explicit cleanup refusal")
    }
}

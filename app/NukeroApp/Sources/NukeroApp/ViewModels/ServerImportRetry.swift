import Foundation

/// Scoped to one sheet. If activation fails, an unchanged submission retries the saved profile.
/// Nothing is persisted and closing the sheet releases the input.
@MainActor
final class ServerImportRetry {
    private var saved: (text: String, name: String?, id: String)?

    func connect(text: String, name: String?, controller: ServerFailoverController) async -> Bool {
        if let saved, saved.text == text, saved.name == name,
           controller.servers.contains(where: { $0.id == saved.id }) {
            return await controller.activateServer(id: saved.id)
        }
        return await controller.importServer(text: text, name: name, activateImmediately: true) { id in
            self.saved = (text, name, id)
        }
    }
}

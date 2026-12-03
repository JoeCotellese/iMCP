// ABOUTME: Decides whether a trusted client's connection should post a "Client Connected" notification.
// ABOUTME: Notifies once per client name per app run, so idle-expiry reconnects (#51) stay silent (#54).

struct TrustedConnectionNotices {
    private var notifiedClients: Set<String> = []

    /// Returns true the first time a client name is seen in this app run, false after.
    mutating func shouldNotify(clientName: String) -> Bool {
        notifiedClients.insert(clientName).inserted
    }

    /// Records a client the user already saw this run (approved in the dialog), so its reconnects stay silent.
    mutating func markSeen(clientName: String) {
        notifiedClients.insert(clientName)
    }
}

// AdoptClient.swift (this fork's overlay)

import RelayInterface

extension MatrixService {
    /// What the other ways to sign in do once they have a client.
    func adoptQrClient(_ newClient: ClientProxy, userId: String) async {
        client = newClient
        await newClient.loadProfile()
        authState = .loggedIn(userId: userId)
    }
}

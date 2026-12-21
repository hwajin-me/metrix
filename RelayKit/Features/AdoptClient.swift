// AdoptClient.swift

import RelayInterface

extension MatrixService {
    /// What the other ways to sign in do once they have a client.
    func adoptQrClient(_ newClient: ClientProxy, userId: String) async {
        client = newClient
        let generation = sessionGeneration
        await newClient.loadProfile()
        guard isCurrentSession(client: newClient, generation: generation) else { return }
        authState = .loggedIn(userId: userId)
    }
}

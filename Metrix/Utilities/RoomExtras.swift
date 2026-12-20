// RoomExtras.swift

import RelayInterface
import RelayKit

/// What the panels list of a room, from the account in use: a real one, or
/// the demo's.
extension MatrixServiceProtocol {
    func roomThreads(_ roomId: String) async throws -> [ThreadRow] {
        if let demo = self as? DemoMatrixService { return demo.threads(roomId: roomId) }
        guard let service = self as? MatrixService else { throw RoomToolError.unavailable }
        return try await service.threads(roomId: roomId)
    }

    func roomMedia(_ roomId: String) -> (any TimelineViewModelProtocol)? {
        if let demo = self as? DemoMatrixService { return demo.mediaTimeline(roomId: roomId) }
        return (self as? MatrixService)?.makeMediaTimeline(roomId: roomId)
    }
}

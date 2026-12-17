// MediaTimeline.swift (this fork's overlay)
//
// A timeline of a room's pictures, videos, files and recordings only
// (Overlay/Patches/0009-media-timeline.patch has the SDK filter it).

import Foundation
import RelayInterface

extension MatrixService {
    public func makeMediaTimeline(roomId: String) -> (any TimelineViewModelProtocol)? {
        // One of its own, as a thread has: the conversation keeps the other.
        guard let viewModel = makeThreadTimelineViewModel(roomId: roomId) as? TimelineViewModel else { return nil }
        viewModel.mediaOnly = true
        return viewModel
    }
}

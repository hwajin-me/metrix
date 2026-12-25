import Foundation
import RelayKit

/// What was there at `asked` is known here once the server has answered `mark`.
nonisolated struct SyncQuestion: Equatable {
    /// Read before the mark is taken, so never later than it.
    let asked: Date
    let mark: SyncMark
}

/// Asked when Metrix starts, comes to the front or loses the server: once the
/// new sync has its first answer it is too late, that answer no longer counts.
nonisolated struct SyncQuestions {
    private(set) var open: [SyncQuestion] = []

    /// Keeps the oldest too: asked again and again, one still gets its answer.
    mutating func ask(_ question: SyncQuestion) { open = Array(open.prefix(1)) + [question] }

    /// The latest that is answered, which answers those before it.
    func answered(_ hasAnswered: (SyncMark) -> Bool) -> SyncQuestion? { open.last { hasAnswered($0.mark) } }

    mutating func close(_ question: SyncQuestion) { open.removeAll { $0.asked <= question.asked } }
}

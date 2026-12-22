import Foundation
import MatrixRustSDK

@MainActor
public extension MatrixService {
    /// All at once: each may take its whole time limit.
    func cancelUploads() async {
        await withTaskGroup(of: Void.self) { group in
            for upload in UploadTracker.shared.running {
                group.addTask { await self.cancelUpload(upload.id) }
            }
        }
    }

    func cancelUpload(_ id: String) async {
        await UploadTracker.shared.cancel(id) { [weak self] in
            guard let self, let owner = self.client,
                  let split = id.firstIndex(of: "/"),
                  let room = self.room(id: String(id[..<split])) else {
                throw CancellationError()
            }
            let transaction = String(id[id.index(after: split)...])
            let stream = AsyncStream<Result<Bool, Error>>.makeStream()
            let operation = Task { @MainActor in
                do {
                    let timeline = try await room.timeline()
                    let events = AsyncStream<SendHandle>.makeStream()
                    let listener = SDKListener<[TimelineDiff]> { diffs in
                        for diff in diffs {
                            let items: [TimelineItem]
                            switch diff {
                            case .reset(let values), .append(let values): items = values
                            case .pushBack(let value), .pushFront(let value), .insert(_, let value), .set(_, let value): items = [value]
                            default: items = []
                            }
                            for item in items {
                                guard let event = item.asEvent(),
                                      case .transactionId(let value) = event.eventOrTransactionId,
                                      value == transaction, let handle = event.lazyProvider.getSendHandle() else { continue }
                                events.continuation.yield(handle)
                            }
                        }
                    }
                    let subscription = await timeline.addListener(listener: listener)
                    defer { subscription.cancel(); events.continuation.finish() }
                    for await handle in events.stream {
                        try Task.checkCancellation()
                        guard self.client === owner else { throw CancellationError() }
                        let result = try await handle.abort()
                        stream.continuation.yield(.success(result))
                        break
                    }
                } catch { stream.continuation.yield(.failure(error)) }
                stream.continuation.finish()
            }
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                stream.continuation.yield(.failure(CancellationError()))
                stream.continuation.finish()
            }
            defer { operation.cancel(); timeout.cancel() }
            for await result in stream.stream { return try result.get() }
            throw CancellationError()
        }
    }
}

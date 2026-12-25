import AppKit
import LinkPresentation
import MatrixRustSDK
import RelayInterface
import Synchronization
import Testing
@testable import Metrix
@testable import RelayKit

/// docs/contracts/SYNC-CONNECTION-001.md: in Low Data Mode nothing is
/// downloaded that nobody tapped on, and what is here already still shows.
@MainActor
struct HeldLoadingTests {
    private func conditions(low: Bool) -> SystemConditions {
        let system = SystemConditions(center: NotificationCenter(), thermalState: { .nominal })
        system.network(isSatisfied: true, isConstrained: low)
        return system
    }

    /// Knows for each request whether it may go to the network.
    private final class Probe: PreviewMatrixService {
        var held: [Bool] = []
        override func mediaContent(mxcURL: String, mediaSourceJSON: String?) async -> Data? {
            held.append(MediaTransfer.localOnly)
            return nil
        }
        override func mediaThumbnail(mxcURL: String, mediaSourceJSON: String?, width: UInt64, height: UInt64) async -> Data? {
            held.append(MediaTransfer.localOnly)
            return nil
        }
    }

    @Test func aLinkIsNotFetchedWhileDataIsLow() async throws {
        let fetches = Mutex(0)
        let cache = LinkMetadataCache { _ in
            fetches.withLock { $0 += 1 }
            let metadata = LPLinkMetadata()
            metadata.title = "Page"
            return metadata
        }
        let url = try #require(URL(string: "https://example.org/page"))
        #expect(await cache.metadata(for: url, online: false) == nil)
        #expect(fetches.withLock(\.self) == 0)
        // Not remembered as a failure: it loads as soon as it may, and shows from then on.
        #expect(await cache.metadata(for: url)?.title == "Page")
        #expect(await cache.metadata(for: url, online: false)?.title == "Page")
        #expect(fetches.withLock(\.self) == 1)
    }

    @Test func aPictureNobodyTappedOnIsHeldBack() async {
        let service = Probe()
        let info = TimelineMessage.MediaInfo(mxcURL: "mxc://example.org/a", mediaSourceJSON: nil, filename: "a.png")
        _ = await info.previewImage(using: service, pixels: 96, allowOriginal: true, conditions: conditions(low: true))
        #expect(!service.held.isEmpty && service.held.allSatisfy(\.self))
        service.held = []
        _ = await info.previewImage(using: service, pixels: 96, allowOriginal: true, asked: true, conditions: conditions(low: true))
        _ = await info.previewImage(using: service, pixels: 96, allowOriginal: true, conditions: conditions(low: false))
        #expect(!service.held.isEmpty && !service.held.contains(true))
    }

    @Test func theViewerLoadsNoNeighbourAhead() async {
        var held: [Bool] = []
        let item = MediaNeighbours.Item(id: "a", kind: .image, filename: "a.png", sender: "A", date: .now, mimeType: nil, load: {
            held.append(MediaTransfer.localOnly)
            return nil
        })
        for low in [true, false] {
            for isSelected in [true, false] { _ = await item.load(isSelected: isSelected, conditions: conditions(low: low)) }
        }
        #expect(held == [false, true, false, false])
    }

    @Test func theLittlePictureOfAReplyIsHeldBack() async {
        let service = Probe()
        let reply = TimelineMessage.ReplyDetail(eventID: "$1", senderID: "@a:x", body: "a.png", imageURL: "mxc://example.org/a")
        for low in [true, false] {
            _ = await ReplyPreviewBubble.thumbnail(of: reply, side: 80, using: service, conditions: conditions(low: low))
        }
        #expect(service.held == [true, false])
    }

    @Test func thePhotoOfABannerIsHeldBack() async throws {
        let service = Probe()
        let photo = NotificationPhoto(ImageMessageContent(
            filename: "a.png", caption: nil, formattedCaption: nil,
            source: try MediaSource.fromUrl(url: "mxc://example.org/a"), info: nil))
        for low in [true, false] {
            _ = await MacNotificationBanner.photo(photo, service: service, conditions: conditions(low: low))
        }
        #expect(service.held == [true, false])
    }

    /// The real service, its SDK and a server on this Mac.
    @Test(.timeLimit(.minutes(2))) func whatIsHereShowsAndNothingIsFetched() async throws {
        let server = try FakeHomeserver()
        while server.address == nil {
            if let failure = server.failure { throw RelayError.messageSendFailed(failure) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let sdk = try await ClientBuilder().homeserverUrl(url: server.address!).inMemoryStore()
            .slidingSyncVersionBuilder(versionBuilder: .native).build()
        try await sdk.login(username: "tester", password: "test", initialDeviceName: nil, deviceId: "TESTDEVICE")
        let client = try ClientProxy(client: sdk), media = MediaService(), low = conditions(low: true)
        let file = "mxc://example.org/" + UUID().uuidString

        #expect(await low.load { await media.mediaContent(mxcURL: file, client: client) } == nil)
        #expect(await low.load { await media.mediaThumbnail(mxcURL: file, width: 96, height: 96, client: client) } == nil)
        #expect(server.mediaRequests == 0)
        // Tapped on, it comes, and is there from then on.
        #expect(await low.load(asked: true) { await media.mediaContent(mxcURL: file, client: client) } != nil)
        #expect(await low.load(asked: true) { await media.mediaThumbnail(mxcURL: file, width: 96, height: 96, client: client) } != nil)
        let asked = server.mediaRequests
        #expect(asked == 2)
        #expect(await low.load { await media.mediaContent(mxcURL: file, client: client) } != nil)
        #expect(await low.load { await media.mediaThumbnail(mxcURL: file, width: 96, height: 96, client: client) } != nil)
        #expect(server.mediaRequests == asked)
    }
}

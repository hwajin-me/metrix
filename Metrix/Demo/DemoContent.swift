// DemoContent.swift

import ImageIO
import RelayInterface
import SwiftUI
import UniformTypeIdentifiers

/// One sample conversation: who is in it and what was said.
final class DemoRoom {
    struct Person {
        let id: String
        let name: String
    }

    let summary: RoomSummary
    let people: [Person]
    let messages: [TimelineMessage]
    /// Replies by the ID of the message they hang from.
    var threads: [String: [TimelineMessage]]
    let answers: [String]

    init(
        _ summary: RoomSummary, people: [Person], messages: [TimelineMessage],
        threads: [String: [TimelineMessage]] = [:], answers: [String] = DemoRoom.answers
    ) {
        self.summary = summary
        self.people = people
        self.messages = messages
        self.threads = threads
        self.answers = answers
        summary.directUserId = summary.isDirect ? people.first?.id : nil
    }

    private static let answers = ["Sounds good! 👍", "Got it, thanks.", "Let me check and get back to you."]
}

/// The sample conversations and communities the demo opens on.
final class DemoContent {
    private(set) var rooms: [DemoRoom] = []
    private(set) var spaces: [RoomSummary] = []
    private let now: Date
    private var count = 0

    private static let mina = person("mina", "Mina Park")
    private static let alex = person("alex", "Alex Kim")
    private static let jiwoo = person("jiwoo", "지우")
    private static let hana = person("hana", "Hana Sato")
    private static let noah = person("noah", "Noah Weber")
    private static let sam = person("sam", "Sam Rivera")

    private static func person(_ id: String, _ name: String) -> DemoRoom.Person {
        .init(id: "@\(id):demo.metrix", name: name)
    }

    init(now: Date) {
        self.now = now
        let (club, studio, project) = ("!space-club:demo.metrix", "!space-studio:demo.metrix", "!space-project:demo.metrix")
        let releases = "!space-releases:demo.metrix"
        spaces = [
            RoomSummary(id: club, name: "Weekend Club", topic: "Trips, food and everything after Friday.",
                        avatarURL: "mxc://demo/club", isSpace: true),
            RoomSummary(id: studio, name: "Studio", topic: "Design work and reviews.",
                        avatarURL: "mxc://demo/studio", isSpace: true),
            RoomSummary(id: project, name: "Project Atlas", topic: "Engineering, releases and support.",
                        avatarURL: "mxc://demo/atlas", isSpace: true),
            RoomSummary(id: releases, name: "Releases", topic: "What ships next.", isSpace: true, parentSpaceIds: [project]),
        ]
        rooms = weekend(in: club) + design(in: studio) + atlas(in: project, releases: releases) + direct(in: club)
    }

    func members(of id: String) -> [RoomMemberDetails] {
        let people: [DemoRoom.Person]
        if let room = rooms.first(where: { $0.summary.id == id }) {
            people = room.people
        } else {
            var seen = Set<String>()
            people = rooms.filter { $0.summary.parentSpaceIds.contains(id) }.flatMap(\.people).filter { seen.insert($0.id).inserted }
        }
        return [RoomMemberDetails(userId: DemoMatrixService.accountId, displayName: "You", role: .moderator, powerLevel: 50)]
            + people.enumerated().map { index, person in
                RoomMemberDetails(
                    userId: person.id, displayName: person.name, role: index == 0 ? .administrator : .user,
                    powerLevel: index == 0 ? 100 : 0, isCreator: index == 0
                )
            }
    }

    // MARK: - Conversations

    private func weekend(in space: String) -> [DemoRoom] {
        let (mina, alex) = (Self.mina, Self.alex)
        let plan = line(48, nil, "Yes! I booked the morning train.", reactions: ["🎉": [mina.id, alex.id]])
        let trip = DemoRoom(
            RoomSummary(
                id: "!trip:demo.metrix", name: "Busan Trip", topic: "Saturday, platform 7", avatarURL: "mxc://demo/trip",
                notificationCount: 2, highlightCount: 1, canonicalAlias: "#busan:demo.metrix",
                pinnedEventIds: [plan.id], isFavourite: true, parentSpaceIds: [space]
            ),
            people: [alex, mina],
            messages: [
                line(55, mina, "Are we still meeting at the station on Saturday?"),
                plan,
                image(41, alex, "ticket", "Boarding pass.png", 990, 560),
                line(40, alex, "Here’s our boarding pass."),
                image(32, mina, "beach", "Gwangalli.png", 1200, 800),
                line(25, mina, "I’ll bring coffee. ☕️"),
                line(18, nil, "I’ll pick up the sandwiches.", replyTo: "I’ll bring coffee. ☕️", by: mina),
                poll(9, alex, "Where should we eat first?", [("Dwaeji-gukbap", [mina.id]), ("Milmyeon", [alex.id]), ("Fish market", [])]),
                line(2, alex, "@You see you by the clock at 8!"),
            ]
        )
        let cafe = DemoRoom(
            RoomSummary(id: "!cafe:demo.metrix", name: "Tokyo Café", topic: "コーヒー好きの部屋", avatarURL: "mxc://demo/cafe",
                        parentSpaceIds: [space]),
            people: [Self.hana, mina],
            messages: [
                line(140, Self.hana, "駅の近くにカフェができたよ。"),
                line(110, nil, "明日の午後はどう？"),
                image(64, Self.hana, "coffee", "Latte.png", 900, 900),
                line(62, Self.hana, "いいね！コーヒーを飲みに行こう。", reactions: ["☕️": [mina.id]]),
            ],
            answers: ["いいね！", "了解です 👍", "また明日！"]
        )
        let invite = RoomSummary(
            id: "!books:demo.metrix", name: "Book Club", topic: "One book a month, no homework.",
            membership: .invited, inviterName: mina.name
        )
        return [trip, cafe, DemoRoom(invite, people: [mina], messages: [])]
    }

    private func design(in space: String) -> [DemoRoom] {
        let (jiwoo, noah) = (Self.jiwoo, Self.noah)
        let poster = line(70, jiwoo, "새 포스터 시안이에요. 의견 주세요!", thread: ("Noah Weber", 2))
        return [
            DemoRoom(
                RoomSummary(id: "!seoul:demo.metrix", name: "서울 디자인 회의", topic: "매주 화요일, 성수동 스튜디오",
                            notificationCount: 1, parentSpaceIds: [space]),
                people: [jiwoo, noah],
                messages: [
                    line(95, jiwoo, "오늘 회의는 어디에서 하나요?"),
                    line(85, nil, "성수동 스튜디오에서 만나요."),
                    image(71, jiwoo, "poster", "포스터_시안.png", 900, 1200),
                    poster,
                    line(15, jiwoo, "준비물\n• 노트북\n• 충전기\n• 색상 샘플"),
                ],
                threads: [poster.id: [
                    line(60, noah, "The blue one reads better from a distance."),
                    line(52, noah, "Maybe a little more space around the title?"),
                ]],
                answers: ["네, 좋아요!", "확인했습니다 🙌", "조금 있다 다시 볼게요."]
            ),
            DemoRoom(
                RoomSummary(id: "!notes:demo.metrix", name: "Launch Notes", topic: "Copy and translations",
                            avatarURL: "mxc://demo/notes", parentSpaceIds: [space]),
                people: [noah],
                messages: [
                    line(1500, noah, "Draft is in. **Two** strings still need a translation."),
                    file(1490, noah, "Brief.txt", size: 214),
                    line(1470, nil, "I’ll take them this afternoon."),
                ]
            ),
        ]
    }

    private func atlas(in space: String, releases: String) -> [DemoRoom] {
        let (sam, noah) = (Self.sam, Self.noah)
        let bodies = ["Build completed ✅", "동기화가 완료되었습니다", "テストが完了しました", "Ready for review?",
                      "Review the checklist\n• Design\n• QA", "Merged, thanks!"]
        let history = (1...600).map { number -> TimelineMessage in
            let author = number.isMultiple(of: 3) ? nil : (number.isMultiple(of: 2) ? sam : noah)
            return line((601 - number) * 45, author, "Atlas #\(number) · \(bodies[number % bodies.count])")
        }
        var failed = line(118, nil, "The revised schedule is ready.")
        failed.sendState = .sendingFailed("The server could not be reached.")
        return [
            DemoRoom(
                RoomSummary(id: "!builds:demo.metrix", name: "Build Log", topic: "A long history, to scroll and search",
                            avatarURL: "mxc://demo/builds", notificationMode: .mute, parentSpaceIds: [space]),
                people: [sam, noah], messages: history
            ),
            DemoRoom(
                RoomSummary(id: "!release:demo.metrix", name: "Release Planning", topic: "Dates and owners",
                            parentSpaceIds: [space, releases]),
                people: [sam, Self.hana],
                messages: [
                    line(320, sam, "Can you share the new schedule?"),
                    line(298, sam, "We have until Thursday."),
                    failed,
                ]
            ),
        ]
    }

    private func direct(in space: String) -> [DemoRoom] {
        [
            DemoRoom(
                RoomSummary(id: "!mina:demo.metrix", name: Self.mina.name, isDirect: true, isFavourite: true, parentSpaceIds: [space]),
                people: [Self.mina],
                messages: [
                    line(97, Self.mina, "Look what came up this morning"),
                    image(96, Self.mina, "garden", "Seedlings.png", 1200, 900),
                    line(95, Self.mina, "🌱🪴🌷"),
                    line(92, nil, "So green! See you at the market."),
                ]
            ),
            DemoRoom(
                RoomSummary(id: "!noah:demo.metrix", name: Self.noah.name, isDirect: true),
                people: [Self.noah],
                messages: [
                    line(2900, Self.noah, "Thanks for the review yesterday."),
                    line(2890, nil, "Any time. The new version feels much faster."),
                ]
            ),
        ]
    }

    // MARK: - Messages

    private func nextId() -> String {
        count += 1
        return "$demo-\(count)"
    }

    /// A message sent some minutes ago; by the person trying the demo when it
    /// has no author.
    private func line(
        _ minutes: Int, _ author: DemoRoom.Person?, _ text: String, reactions: KeyValuePairs<String, [String]> = [:],
        replyTo quote: String? = nil, by quoted: DemoRoom.Person? = nil, thread: (String, Int)? = nil
    ) -> TimelineMessage {
        TimelineMessage(
            id: nextId(), senderID: author?.id ?? DemoMatrixService.accountId, senderDisplayName: author?.name ?? "You",
            body: text, timestamp: now.addingTimeInterval(-60 * Double(minutes)), isOutgoing: author == nil,
            reactions: reactions.map { .init(key: $0.key, count: $0.value.count, senderIDs: $0.value, highlightedByCurrentUser: false) },
            replyDetail: quote.map { .init(eventID: "", senderID: quoted?.id ?? "", senderDisplayName: quoted?.name, body: $0) },
            threadSummary: thread.map { .init(replyCount: $0.1, latestSenderName: $0.0) }
        )
    }

    private func image(
        _ minutes: Int, _ author: DemoRoom.Person, _ art: String, _ filename: String, _ width: UInt64, _ height: UInt64
    ) -> TimelineMessage {
        var message = line(minutes, author, filename)
        message.kind = .image
        message.mediaInfo = .init(
            mxcURL: "mxc://demo/\(art)", filename: filename, mimetype: "image/png", width: width, height: height
        )
        return message
    }

    private func file(_ minutes: Int, _ author: DemoRoom.Person, _ filename: String, size: UInt64) -> TimelineMessage {
        var message = line(minutes, author, filename)
        message.kind = .file
        message.mediaInfo = .init(mxcURL: "mxc://demo/brief", filename: filename, mimetype: "text/plain", size: size)
        return message
    }

    private func poll(
        _ minutes: Int, _ author: DemoRoom.Person, _ question: String, _ answers: [(String, [String])]
    ) -> TimelineMessage {
        var message = line(minutes, author, question)
        message.kind = .poll
        message.poll = .init(
            question: question, answers: answers.map { .init(id: $0.0, text: $0.0, voterIDs: $0.1) },
            maxSelections: 1, isDisclosed: true, endedAt: nil
        )
        return message
    }
}

// MARK: - Pictures

/// The demo's pictures, drawn when first asked for.
enum DemoArt {
    private static var drawn: [String: Data] = [:]

    static func data(for mxcURL: String) -> Data? {
        guard let name = mxcURL.split(separator: "/").last.map(String.init) else { return nil }
        if name == "brief" {
            return Data("Launch notes\n\nReview the poster, check contrast and confirm the translations.\n".utf8)
        }
        if let data = drawn[name] { return data }
        guard let picture = DemoPicture(name) else { return nil }
        let renderer = ImageRenderer(content: picture)
        renderer.scale = 3
        let data = NSMutableData()
        guard let image = renderer.cgImage,
              let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { return nil }
        drawn[name] = data as Data
        return data as Data
    }
}

private struct DemoPicture: View {
    private let symbol: String
    private let colors: [Color]
    private let size: CGSize
    private let name: String

    init?(_ name: String) {
        self.name = name
        let square = CGSize(width: 160, height: 160)
        (symbol, colors, size) = switch name {
        case "club": ("figure.walk", [.orange, .pink], square)
        case "studio": ("paintpalette.fill", [.purple, .indigo], square)
        case "atlas": ("shippingbox.fill", [.blue, .teal], square)
        case "trip": ("tram.fill", [.indigo, .blue], square)
        case "cafe": ("cup.and.saucer.fill", [.brown, .orange], square)
        case "notes": ("text.document.fill", [.teal, .green], square)
        case "builds": ("hammer.fill", [.gray, .black], square)
        case "ticket": ("tram.fill", [.white, .white], CGSize(width: 330, height: 187))
        case "beach": ("beach.umbrella.fill", [.cyan, .yellow], CGSize(width: 400, height: 267))
        case "coffee": ("mug.fill", [.brown, .black], CGSize(width: 300, height: 300))
        case "poster": ("sparkles", [.blue, .indigo], CGSize(width: 300, height: 400))
        case "garden": ("leaf.fill", [.mint, .green], CGSize(width: 400, height: 300))
        default: ("", [], .zero)
        }
        if symbol.isEmpty { return nil }
    }

    var body: some View {
        Group {
            if name == "ticket" {
                ticket
            } else {
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay {
                        VStack(spacing: 18) {
                            Image(systemName: symbol)
                                .font(.system(size: min(size.width, size.height) * 0.42))
                            if name == "poster" {
                                Text("서울 디자인\n페스티벌").font(.system(size: 34, weight: .heavy))
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .light)
        .environment(\.dynamicTypeSize, .medium)
    }

    /// Has text, for the search in pictures to find.
    private var ticket: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("WEEKEND RAIL", systemImage: symbol).font(.system(size: 14, weight: .semibold))
            Text("Seoul → Busan").font(.system(size: 28, weight: .bold))
            Divider()
            Text("PLATFORM 7").font(.system(size: 25, weight: .bold, design: .monospaced))
            Text("08:30     CAR 03     SEAT 12A").font(.system(size: 15, design: .monospaced))
        }
        .foregroundStyle(Color(red: 0.09, green: 0.13, blue: 0.35))
        .padding(18)
        .frame(width: size.width, height: size.height, alignment: .leading)
        .background(Color(red: 0.85, green: 0.91, blue: 1))
    }
}

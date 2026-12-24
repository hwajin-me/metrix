// AppearanceLayoutSections.swift
//
// Sizes and spacing of the conversation, its list and its header, each beside
// a preview made of the real thing.

import RelayInterface
import SwiftUI

// MARK: - Controls

/// One size: its name, its value, and the slider under them.
struct LayoutSlider: View {
    let title: LocalizedStringKey
    let setting: LayoutValue
    private var layout: AppearanceLayout { .shared }

    init(_ title: LocalizedStringKey, _ setting: LayoutValue) {
        self.title = title
        self.setting = setting
    }

    private var value: String {
        let number = Double(layout[setting])
        return switch setting {
        case .picture where number == 0: String(localized: "Hidden")
        case .previewLines where number == 0: String(localized: "None")
        case .previewLines: Int(number).formatted()
        case .width: number.formatted(.percent.precision(.fractionLength(0)))
        case _ where setting.isShare: number.formatted(.percent.precision(.fractionLength(0)))
        default: "\(Int(number)) pt"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(value).foregroundStyle(.secondary).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: Binding { Double(layout[setting]) } set: { layout.set($0, for: setting) },
                   in: setting.range, step: setting.step) { Text(title) }
                .labelsHidden()
                .accessibilityValue(value)
                .accessibilityIdentifier("layout." + setting.rawValue)
        }
        .padding(.vertical, 2)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }
}

struct LayoutToggle: View {
    let title: LocalizedStringKey
    let flag: LayoutFlag

    init(_ title: LocalizedStringKey, _ flag: LayoutFlag) {
        self.title = title
        self.flag = flag
    }

    var body: some View {
        Toggle(title, isOn: Binding { AppearanceLayout.shared[flag] } set: { AppearanceLayout.shared.set($0, for: flag) })
            .accessibilityIdentifier("layout." + flag.rawValue)
    }
}

/// Puts back what a page changed; there only once something was.
struct LayoutReset: View {
    let values: [LayoutValue]
    var title: LocalizedStringKey = "Reset Sizes and Spacing"
    var flags: [LayoutFlag] = []
    var resetTitle: LocalizedStringKey = "Reset Sizes and Spacing"
    private var layout: AppearanceLayout { .shared }

    var body: some View {
        if values.contains(where: { layout[$0] != CGFloat($0.standard) }) || flags.contains(where: { !layout[$0] }) {
            Section {
                Button(title) {
                    for value in values { layout.set(value.standard, for: value) }
                    for flag in flags { layout.set(true, for: flag) }
                }
                .accessibilityIdentifier("layout.reset")
            }
        }
    }
}

// MARK: - Messages

struct MessageLayoutSections: View {
    @AppStorage(TimeHeaderSpacing.key) private var timeHeaders = TimeHeaderSpacing.standard
    @AppStorage(MessageBubbleStyle.key) private var style = MessageBubbleStyle.standard
    @AppStorage(MessageFontStyle.key) private var font = MessageFontStyle.system
    @AppStorage(MessageTextScale.userDefaultsKey) private var textScale = Double(MessageTextScale.defaultScale)
    private var layout: AppearanceLayout { .shared }

    var body: some View {
        Section("Bubbles") {
            Picker("Style", selection: $style) {
                ForEach(MessageBubbleStyle.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
            }
            .accessibilityIdentifier("bubbles.style")
            LayoutToggle("Tighten the Sender Corner", .senderCorner)
            LayoutSlider("Bubble Outline", .outline)
            LayoutSlider("Padding at the Sides", .horizontal)
            LayoutSlider("Padding Above and Below", .vertical)
            LayoutSlider("Widest Bubble", .width)
        }
        Section("Spacing") {
            Picker("Show the Time", selection: $timeHeaders) {
                ForEach(TimeHeaderSpacing.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            LayoutSlider("Between Messages", .messageGap)
            LayoutSlider("Between People", .senderGap)
            LayoutSlider("Screen Margin", .margin)
        }
        Section("Sender’s Picture") {
            LayoutSlider("Size", .picture)
            if layout[.picture] > 0 { LayoutSlider("Gap to the Bubble", .pictureGap) }
        }
        #if os(macOS)
        RoundingLayoutSections()
        #endif
        Section("Text") {
            Picker("Font", selection: $font) {
                ForEach(MessageFontStyle.allCases, id: \.self) { option in
                    Text(LocalizedStringKey(option.rawValue)).font(.system(.body, design: option.design)).tag(option)
                }
            }
            .onChange(of: font) {
                MessageBubbleContent.invalidateParseCaches()
                NotificationCenter.default.post(name: MessageTextScale.didChangeNotification, object: nil)
            }
            Stepper {
                HStack {
                    Text("Size")
                    Spacer()
                    Text(textScale, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            } onIncrement: {
                MessageTextScale.increase()
            } onDecrement: {
                MessageTextScale.decrease()
            }
        }
        #if os(iOS)
        Section("Conversation Header") {
            LayoutToggle("Show Picture", .headerPicture)
            if layout[.headerPicture] { LayoutSlider("Picture Size", .headerPicture) }
        }
        LayoutReset(values: Self.values + [.headerPicture], flags: [.headerPicture, .senderCorner])
        #else
        LayoutReset(values: Self.values, flags: [.senderCorner])
        #endif
    }

    private static let values: [LayoutValue] = [
        .outline, .horizontal, .vertical, .width, .messageGap, .senderGap, .margin, .picture, .pictureGap,
    ]
}

struct RoomCornerPreview: View {
    private let size: CGFloat = 44

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(.indigo, in: ConversationIcon.shape(size))
                Text("Design Team")
                    .font(.headline)
                Spacer(minLength: 0)
            }
            Text("See you soon!")
                .padding(.vertical, 9).padding(.horizontal, 14)
                .foregroundStyle(.white)
                .background(Color.accentColor, in: .rect(cornerRadius: AppearanceLayout.shared[.radius]))
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text("Message")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 9).padding(.horizontal, 14)
                .background(.background, in: .rect(cornerRadius: AppearanceLayout.shared[.fieldRadius]))
        }
        .padding(14)
        .background(.quaternary, in: .rect(cornerRadius: Radius.large))
        .padding(12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Room icon rounding preview")
    }
}

struct RoundingLayoutSections: View {
    private static let values: [LayoutValue] = [.corners, .radius, .fieldRadius, .roomCorners]

    var body: some View {
        Section {
            LayoutSlider("Overall UI Corners", .corners)
            LayoutSlider("Message Bubbles", .radius)
            LayoutSlider("Message Field", .fieldRadius)
            LayoutSlider("Room Icons", .roomCorners)
            #if os(macOS)
            RoomCornerPreview()
            #endif
        } header: {
            Text("Rounding")
        } footer: {
            Text("Adjust the corners of cards, message bubbles, the message field and room icons.")
        }
        LayoutReset(values: Self.values, title: "Reset Rounding")
    }
}

/// A short conversation, of the views the real one is made of.
struct MessageLayoutPreview: View {
    @AppStorage(MessageBubbleStyle.key) private var style = MessageBubbleStyle.standard
    @AppStorage(MessageFontStyle.key) private var font = MessageFontStyle.system
    @AppStorage(MessageTextScale.userDefaultsKey) private var textScale = Double(MessageTextScale.defaultScale)
    @AppStorage(ConversationGround.Depth.key) private var groundDepth = ConversationGround.Depth.standard
    private var layout: AppearanceLayout { .shared }

    var body: some View {
        VStack(spacing: Self.rowGap) {
            MessageView(message: Self.first, isLastInGroup: false, showSenderName: true)
            MessageView(message: Self.second)
            Color.clear.frame(height: max(0, layout[.senderGap] - Self.rowGap))
            MessageView(message: Self.reply)
        }
        .padding(.horizontal, layout[.margin])
        .padding(.vertical, 10)
        // Text is laid out when made: made again for another font or size.
        .id("\(font.rawValue) \(textScale)")
        .frame(maxWidth: .infinity)
        .background {
            Rectangle().fill(.background).overlay { ConversationGround(depth: groundDepth) }
        }
        .clipShape(.rect(cornerRadius: 20))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// What the Mac's table puts between rows, and the bubble allows for.
    #if os(macOS)
    private static let rowGap = TimelineMetrics.messageSpacing
    #else
    private static let rowGap: CGFloat = 0
    #endif

    private static let first = TimelineMessage(
        id: "preview-1", senderID: "@mina:example.org", senderDisplayName: "Mina Park",
        body: "Coffee tomorrow?", timestamp: .now, isOutgoing: false)
    private static let second = TimelineMessage(
        id: "preview-2", senderID: "@mina:example.org", senderDisplayName: "Mina Park",
        body: "The place by the river opens at ten, and they have the good cake.", timestamp: .now, isOutgoing: false)
    private static let reply = TimelineMessage(
        id: "preview-3", senderID: "@me:example.org", body: "Sounds good!", timestamp: .now, isOutgoing: true,
        replyDetail: .init(eventID: "preview-1", senderID: "@mina:example.org", senderDisplayName: "Mina Park",
                           body: "Coffee tomorrow?"))
}

// MARK: - Conversation list

struct ListLayoutSections: View {
    @AppStorage(AppearanceColor.listFontKey) private var listFont = MessageFontStyle.system
    @AppStorage(PinnedStyle.storageKey) private var pins = PinnedStyle.messages
    @AppStorage(SpaceMark.key) private var mark = SpaceMark.standard
    @AppStorage(SpaceMarkCorner.key) private var corner = SpaceMarkCorner.standard

    var body: some View {
        ConversationListOptions()
        Section("Rows") {
            ListLayoutPresets()
            Picker("List Font", selection: $listFont) {
                ForEach(MessageFontStyle.allCases, id: \.self) { option in
                    Text(LocalizedStringKey(option.rawValue)).font(.system(.body, design: option.design)).tag(option)
                }
            }
            Picker("Pinned Conversations", selection: $pins) {
                ForEach(PinnedStyle.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            LayoutSlider("Picture Size", .listPicture)
            LayoutSlider("Gap After Picture", .rowSpacing)
            LayoutSlider("Space Above and Below", .listPadding)
            LayoutSlider("Lines of the Last Message", .previewLines)
            LayoutToggle("Show Sender in Preview", .listAuthor)
            LayoutToggle("Show Time", .listTime)
            LayoutToggle("Show Separators", .listSeparators)
        }
        Section {
            SpaceMarkPicker()
            if mark == .badge {
                Picker("Corner", selection: $corner) {
                    ForEach(SpaceMarkCorner.allCases) { Text($0.title).tag($0) }
                }
            }
            SpaceBadgePicker()
        } header: {
            Text("Spaces")
        } footer: {
            Text("A conversation’s Space is shown while the list has the conversations of every Space.")
        }
        LayoutReset(values: [.listPicture, .listPadding, .rowSpacing, .previewLines], flags: [.listTime, .listSeparators, .listAuthor])
    }
}

/// Two rows of the list as they are.
struct ListLayoutPreview: View {
    @AppStorage(SpaceMark.key) private var mark = SpaceMark.standard

    var body: some View {
        VStack(spacing: 0) {
            row(Self.plan)
            Divider()
                .padding(.leading, AppearanceLayout.shared[.listPicture] + 34)
                .opacity(AppearanceLayout.shared[.listSeparators] ? 1 : 0)
            row(Self.friend)
        }
        .padding(.trailing, 14)
        .padding(.vertical, 6)
        #if os(macOS)
        .padding(.leading, 14)
        #endif
        .background(.background, in: .rect(cornerRadius: 20))
        .clipShape(.rect(cornerRadius: 20))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func row(_ room: RoomSummary) -> some View {
        RoomListRow(room: room, space: mark == .off ? nil : Self.space)
    }

    private static let space = RoomSummary(id: "!preview-space", name: "Design Team", isSpace: true)
    private static let plan = RoomSummary(
        id: "!preview-room", name: "Weekly Plan", lastAuthor: "Zoe",
        lastMessage: AttributedString("See you at ten. I will bring the drawings and the notes from the last meeting."),
        lastMessageTimestamp: .now, notificationCount: 2, parentSpaceIds: ["!preview-space"])
    private static let friend = RoomSummary(
        id: "!preview-friend", name: "Mina Park", lastMessage: AttributedString("Coffee tomorrow?"),
        lastMessageTimestamp: .now.addingTimeInterval(-90_000), isDirect: true, parentSpaceIds: ["!preview-space"])
}

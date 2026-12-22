import SwiftUI

/// Shared by messages and the Appearance preview. Apply glass only to
/// the bubble itself so scrolling doesn't blend entire rows together.
/// The padding and fill of a bubble. The fill is opaque, so that nothing
/// behind a bubble, another bubble included, shows through it; only the Glass
/// style lets the conversation's ground through.
struct BubbleSurface: ViewModifier {
    let fill: AnyShapeStyle
    let outgoing: Bool
    let glass: Bool
    /// Whether the corner nearest the sender is tightened.
    var endsRun = false
    @AppStorage(BubbleSize.key) private var size = BubbleSize.regular
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = BubbleShape(radius: size.radius, isOutgoing: outgoing, pointsAtSender: endsRun)
        let padded = content.padding(.horizontal, size.horizontal).padding(.vertical, size.vertical)
        // Only what was sent is glass: a received bubble without a color of its
        // own would be lost on a see-through window.
        if glass && outgoing && !reduceTransparency {
            padded.glassEffect(.regular.tint(.accentColor), in: shape)
        } else {
            padded.background(fill, in: shape)
        }
    }
}

struct BubbleAppearanceControls: View {
    @AppStorage(MessageBubbleStyle.key) private var style = MessageBubbleStyle.standard
    @AppStorage(BubbleSize.key) private var size = BubbleSize.regular
    @AppStorage(BubbleSpacing.key) private var spacing = BubbleSpacing.regular
    @AppStorage(SenderPictureSize.key) private var picture = SenderPictureSize.regular
    @AppStorage(SenderPictureGap.key) private var pictureGap = SenderPictureGap.regular
    @AppStorage(SenderSpacing.key) private var senderSpacing = SenderSpacing.regular

    var body: some View {
        Section("Message Bubbles") {
            VStack(spacing: 0) {
                HStack(alignment: .bottom, spacing: pictureGap.points) {
                    if picture != .hidden {
                        AvatarView(name: "Mina Park", mxcURL: nil, size: picture.points, colorID: "@mina:example.org")
                    }
                    VStack(spacing: spacing.gap) {
                        sample("Coffee tomorrow?", outgoing: false)
                        sample("Around ten?", outgoing: false)
                    }
                }
                sample("Sounds good!", outgoing: true)
                    .padding(.top, spacing.gap + senderSpacing.points)
            }
            .animation(.snappy, value: [picture.points, pictureGap.points, senderSpacing.points, spacing.gap])
            .padding(16)
            .groupedCard()
            .accessibilityHidden(true)
            Picker("Style", selection: $style) {
                ForEach(MessageBubbleStyle.allCases) { option in
                    Text(LocalizedStringKey(option.title)).tag(option)
                }
            }.accessibilityIdentifier("bubbles.style")
            Picker("Bubble Size", selection: $size) {
                ForEach(BubbleSize.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }.accessibilityIdentifier("bubbles.size")
            Picker("Spacing", selection: $spacing) {
                ForEach(BubbleSpacing.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }.accessibilityIdentifier("bubbles.spacing")
            Picker("Profile Picture Size", selection: $picture) {
                ForEach(SenderPictureSize.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }.accessibilityIdentifier("bubbles.picture")
            Picker("Gap Beside Picture", selection: $pictureGap) {
                ForEach(SenderPictureGap.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }.accessibilityIdentifier("bubbles.pictureGap")
            Picker("Space Between People", selection: $senderSpacing) {
                ForEach(SenderSpacing.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
            }.accessibilityIdentifier("bubbles.senderSpacing")
            Button("Reset Bubble Style") {
                style = .grey
                size = .regular
                spacing = .regular
                picture = .regular
                pictureGap = .regular
                senderSpacing = .regular
            }
        }
        .onChange(of: size) { refreshLayout() }
        .onChange(of: spacing) { refreshLayout() }
        .onChange(of: picture) { refreshLayout() }
        .onChange(of: pictureGap) { refreshLayout() }
        .onChange(of: senderSpacing) { refreshLayout() }
    }

    private func refreshLayout() {
        NotificationCenter.default.post(name: MessageTextScale.didChangeNotification, object: nil)
    }

    private func sample(_ text: LocalizedStringKey, outgoing: Bool) -> some View {
        let colored = style == .colored
        let color: Color = !style.drawsBubble ? .clear :
            (outgoing ? .accentColor : (colored ? .indigo : Color(PlatformColor.unemphasizedSelection)))
        return Text(text)
            .foregroundStyle(style.drawsBubble && (outgoing || colored) ? Color.white : .primary)
            .modifier(BubbleSurface(fill: AnyShapeStyle(color), outgoing: outgoing, glass: style == .glass, endsRun: true))
            .frame(maxWidth: .infinity, alignment: outgoing ? .trailing : .leading)
    }
}

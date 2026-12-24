import SwiftUI

/// Numeric layout choices share one store so rows observe only the values they use.
enum LayoutValue: String, CaseIterable {
    case radius, horizontal, vertical, width, messageGap, senderGap, picture, pictureGap, margin
    case listPicture, listPadding, previewLines, headerPicture, rowSpacing, fieldRadius, outline
    /// Corners of cards, fields and panels, as a share of the usual.
    case corners, roomCorners, headerFade, fadeLength, titleWidth, profileSize, handleWidth
    static let navigation: [Self] = [.headerFade, .fadeLength, .titleWidth, .profileSize, .handleWidth]
    // Every other part of the app: its elements and the space between them, as
    // a share of the usual. See ``UIArea``.
    case listSize, listGap
    case pinsSize, pinsGap
    case searchSize, searchGap
    case headerSize, headerGap
    case composeSize, composeGap
    case sendMenuSize, sendMenuGap
    case messageDetailSize, messageDetailGap
    case reactionsSize, reactionsGap
    case mediaSize, mediaGap
    case infoSize, infoGap
    case spacesSize, spacesGap
    case callsSize, callsGap
    case bannersSize, bannersGap
    case pagesSize, pagesGap

    var key: String { "appearance.layout." + rawValue }
    var range: ClosedRange<Double> {
        switch self {
        case .radius: 0...24
        case .horizontal: 6...20
        case .vertical: 3...16
        case .width: 0.55...1
        case .messageGap: 0...16
        case .senderGap: 0...28
        case .picture: 0...56
        case .pictureGap: 2...20
        case .margin: 6...28
        case .listPicture: 28...72
        case .listPadding: 0...16
        case .previewLines: 0...3
        case .headerPicture: 28...64
        case .rowSpacing: 2...24
        case .fieldRadius: 0...24
        case .outline: 0...3
        case .headerFade: 0...1
        case .fadeLength: 8...64
        case .titleWidth: 140...320
        case .profileSize: 22...36
        case .handleWidth: 24...96
        case .corners: 0...1.6
        case .roomCorners: 0...1
        default: isGap ? 0.4...1.8 : 0.8...1.4
        }
    }
    var step: Double { self == .width || isShare ? 0.05 : 1 }
    private var isGap: Bool { UIArea.allCases.contains { $0.gapSetting == self } }
    /// A share of the usual size, where the others are points.
    var isShare: Bool { self == .headerFade || self == .corners || self == .roomCorners || UIArea.allCases.contains { $0.gapSetting == self || $0.sizeSetting == self } }
    var standard: Double {
        switch self {
        case .radius: 17
        case .horizontal: 12
        case .vertical: 7
        case .width: 1
        case .messageGap: 4
        case .senderGap: Double(TimelineMetrics.senderChangeSpacing)
        case .picture: 32
        case .pictureGap: 7
        case .margin: 16
        case .listPicture: 50
        case .listPadding: 6
        case .previewLines:
            #if os(iOS)
            2
            #else
            1
            #endif
        case .headerPicture: 46
        case .rowSpacing:
            #if os(iOS)
            12
            #else
            10
            #endif
        case .fieldRadius: 20
        case .roomCorners: 1
        case .outline: 0
        case .headerFade: 0.85
        case .fadeLength: 28
        case .titleWidth: 280
        case .profileSize: 30
        case .handleWidth: 36
        default: 1
        }
    }
    func read(_ defaults: UserDefaults) -> Double {
        guard defaults.object(forKey: key) != nil else { return standard }
        let value = defaults.double(forKey: key)
        return value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : standard
    }
}

/// What the list and the header show, all of it to begin with.
enum LayoutFlag: String, CaseIterable {
    case profileGlass, spaceBadges, titleGlass, titleChevron, showHandle, handleHaptics
    static let navigation: [Self] = [.profileGlass, .spaceBadges, .titleGlass, .titleChevron, .showHandle, .handleHaptics]
    case listSeparators, listTime, listAuthor, senderCorner, headerPicture = "headerVisible"
    var key: String { "appearance.layout." + rawValue }
    func read(_ defaults: UserDefaults) -> Bool { defaults.object(forKey: key) == nil || defaults.bool(forKey: key) }
}

@MainActor @Observable final class AppearanceLayout {
    static let shared = AppearanceLayout()
    static let didChange = Notification.Name("AppearanceLayout.didChange")
    private var values: [LayoutValue: Double] = [:]
    private var flags: [LayoutFlag: Bool] = [:]
    private let defaults: UserDefaults
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        Self.migrate(defaults)
        refresh()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }
    subscript(_ value: LayoutValue) -> CGFloat { CGFloat(values[value] ?? value.standard) }
    subscript(_ flag: LayoutFlag) -> Bool { flags[flag] ?? true }
    func set(_ value: Double, for setting: LayoutValue) { defaults.set(value, forKey: setting.key); refresh() }
    func set(_ value: Bool, for flag: LayoutFlag) { defaults.set(value, forKey: flag.key); refresh() }
    static func timelineChanged(from old: [LayoutValue: Double], to new: [LayoutValue: Double],
                                flags: [LayoutFlag: Bool], nextFlags: [LayoutFlag: Bool]) -> Bool {
        if flags[.senderCorner] != nextFlags[.senderCorner] { return true }
        return LayoutValue.allCases.contains { setting in
            switch setting {
            case .headerFade, .fadeLength, .titleWidth, .profileSize, .handleWidth, .listPicture, .listPadding, .previewLines, .headerPicture, .rowSpacing, .fieldRadius, .roomCorners,
                 .listSize, .listGap, .pinsSize, .pinsGap, .searchSize, .searchGap, .sendMenuSize, .sendMenuGap,
                 .infoSize, .infoGap, .spacesSize, .spacesGap, .pagesSize, .pagesGap:
                return false
            default:
                return old[setting] != new[setting]
            }
        }
    }

    private func refresh() {
        let next = Dictionary(uniqueKeysWithValues: LayoutValue.allCases.map { ($0, $0.read(defaults)) })
        let nextFlags = Dictionary(uniqueKeysWithValues: LayoutFlag.allCases.map { ($0, $0.read(defaults)) })
        guard next != values || nextFlags != flags else { return }
        let remeasure = !values.isEmpty && Self.timelineChanged(from: values, to: next,
                                                                flags: flags, nextFlags: nextFlags)
        values = next
        flags = nextFlags
        guard remeasure else { return }
        // The open conversation measures every row again: once a dragged
        // slider rests, not at each step of it.
        pending?.cancel()
        pending = Task {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }
    var pictureInset: CGFloat { self[.picture] == 0 ? 0 : self[.picture] + self[.pictureGap] }

    /// Only missing new keys are seeded; legacy cloud writes cannot override them.
    static func migrate(_ defaults: UserDefaults) {
        guard !defaults.bool(forKey: "appearance.layout.migrated") else { return }
        func copy(_ old: String, _ choices: [String: [LayoutValue: Double]]) {
            guard let choice = defaults.string(forKey: "appearance." + old), let values = choices[choice] else { return }
            // Today's look is left unset, so it is not taken for a choice.
            for (setting, value) in values where value != setting.standard && defaults.object(forKey: setting.key) == nil { defaults.set(value, forKey: setting.key) }
        }
        copy("bubbleSize", ["Compact": [.radius: 14, .horizontal: 10, .vertical: 5], "Regular": [.radius: 17, .horizontal: 12, .vertical: 7], "Large": [.radius: 21, .horizontal: 15, .vertical: 10]])
        copy("bubbleSpacing", ["Tight": [.messageGap: 2], "Regular": [.messageGap: 4], "Roomy": [.messageGap: 9]])
        copy("senderPictureSize", ["Hidden": [.picture: 0], "Small": [.picture: 24], "Regular": [.picture: 32], "Large": [.picture: 40], "Extra Large": [.picture: 48]])
        copy("senderPictureGap", ["Tight": [.pictureGap: 4], "Regular": [.pictureGap: 7], "Roomy": [.pictureGap: 12]])
        copy("senderSpacing", ["Tight": [.senderGap: 5], "Regular": [.senderGap: LayoutValue.senderGap.standard], "Roomy": [.senderGap: 18]])
        copy("listSize", Dictionary(uniqueKeysWithValues: ListLayoutPreset.allCases.map { ($0.rawValue.lowercased(), $0.values) }))
        defaults.set(true, forKey: "appearance.layout.migrated")
    }
}

/// A part of the app with a size and a spacing of its own in Settings. Views
/// pass their usual numbers through it, which come back as they are until
/// someone changes the setting.
enum UIArea: String, CaseIterable, Identifiable {
    case list, pins, search, header, compose, sendMenu, message, reactions, media, info, spaces, calls, banners, pages

    var id: Self { self }
    var sizeSetting: LayoutValue {
        switch self {
        case .list: .listSize
        case .pins: .pinsSize
        case .search: .searchSize
        case .header: .headerSize
        case .compose: .composeSize
        case .sendMenu: .sendMenuSize
        case .message: .messageDetailSize
        case .reactions: .reactionsSize
        case .media: .mediaSize
        case .info: .infoSize
        case .spaces: .spacesSize
        case .calls: .callsSize
        case .banners: .bannersSize
        case .pages: .pagesSize
        }
    }
    var gapSetting: LayoutValue {
        switch self {
        case .list: .listGap
        case .pins: .pinsGap
        case .search: .searchGap
        case .header: .headerGap
        case .compose: .composeGap
        case .sendMenu: .sendMenuGap
        case .message: .messageDetailGap
        case .reactions: .reactionsGap
        case .media: .mediaGap
        case .info: .infoGap
        case .spaces: .spacesGap
        case .calls: .callsGap
        case .banners: .bannersGap
        case .pages: .pagesGap
        }
    }

    /// The side of an icon, a picture or a control. What was large enough for
    /// a finger stays so.
    @MainActor func size(_ usual: CGFloat) -> CGFloat {
        let size = usual * AppearanceLayout.shared[sizeSetting]
        #if os(iOS)
        return usual >= 44 ? max(44, size) : size
        #else
        return size
        #endif
    }

    @MainActor func gap(_ usual: CGFloat) -> CGFloat { usual * AppearanceLayout.shared[gapSetting] }
}

nonisolated enum ConversationBackdrop: String, CaseIterable {
    case transparent, black, white, automatic
    static let key = "appearance.conversationBackdrop"
    static func effective(_ color: Self, strength: CGFloat) -> Self {
        // Earlier builds stored only the fade strength.
        strength == 0 ? .transparent : (color == .transparent ? .automatic : color)
    }
}

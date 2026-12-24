import SwiftUI

/// Profiles contain presentation choices only. Never restore arbitrary defaults from iCloud.
struct AppearanceProfile: Codable, Equatable {
    static let key = "appearance.profiles.v1"
    typealias Library = [String: AppearanceProfile]
    var name: String
    let values: [String: String]
    let icon: String

    private enum Field {
        case choice(String, Set<String>)
        case number(Double, ClosedRange<Double>)
        case flag

        static func options<T: RawRepresentable & CaseIterable>(_ standard: T) -> Field where T.RawValue == String {
            .choice(standard.rawValue, Set(T.allCases.map(\.rawValue)))
        }

        func read(_ key: String, from defaults: UserDefaults) -> String {
            switch self {
            case let .choice(standard, choices):
                guard let value = defaults.string(forKey: key), choices.contains(value) else { return standard }
                return value
            case let .number(standard, range):
                guard let value = defaults.object(forKey: key) as? NSNumber,
                      range.contains(value.doubleValue) else { return String(standard) }
                return String(value.doubleValue)
            case .flag:
                return String(defaults.object(forKey: key) == nil || defaults.bool(forKey: key))
            }
        }

        func decoded(_ value: String) -> Any? {
            switch self {
            case let .choice(_, choices): return choices.contains(value) ? value : nil
            case let .number(_, range):
                guard let number = Double(value), range.contains(number) else { return nil }
                return number
            case .flag: return Bool(value)
            }
        }
    }

    private static let fields: [String: Field] = {
        var result: [String: Field] = [
            "appearance.mode": .options(AppAppearance.system),
            InterfaceStyle.key: .options(InterfaceStyle.standard),
            InterfaceStyle.tintKey: .number(InterfaceStyle.standardTint, InterfaceStyle.tintRange),
            AvatarStyle.key: .options(AvatarStyle.standard),
            AvatarContent.key: .options(AvatarContent.standard),
            SpaceMark.key: .options(SpaceMark.standard),
            SpaceMarkCorner.key: .options(SpaceMarkCorner.standard),
            SpaceBadge.key: .options(SpaceBadge.standard),
            PinnedStyle.storageKey: .options(PinnedStyle.messages),
            "behavior.animateWebP": .options(GIFAnimationMode.always),
            ConversationBackdrop.key: .options(ConversationBackdrop.automatic),
            TimeHeaderSpacing.key: .options(TimeHeaderSpacing.standard),
            MessageBubbleStyle.key: .options(MessageBubbleStyle.standard),
            MessageFontStyle.key: .options(MessageFontStyle.system),
            MessageTextScale.userDefaultsKey: .number(1, Double(MessageTextScale.minScale)...Double(MessageTextScale.maxScale)),
            ConversationGround.Depth.key: .number(ConversationGround.Depth.standard, ConversationGround.Depth.range),
            ConversationGround.FieldDepth.key: .number(ConversationGround.FieldDepth.standard, ConversationGround.FieldDepth.range),
            ConversationGround.BarShadow.key: .number(ConversationGround.BarShadow.standard, ConversationGround.BarShadow.range),
            CreationAction.key: .options(CreationAction.message),
            MessageMenuPriority.key: .options(MessageMenuPriority.standard),
            SettingsIconStyle.key: .options(SettingsIconStyle.automatic),
            MenuAppearance.symbols: .flag,
            MenuAppearance.inlineFilters: .flag,
            MenuAppearance.reactionCount: .number(Double(MenuAppearance.maximumReactions), 0...Double(MenuAppearance.maximumReactions)),
            "roomSortOrder": .options(RoomSortOrder.lastMessage),
            "roomSortDirection": .options(RoomSortDirection.descending),
            ListTextSize.key: .options(ListTextSize.standard),
            ListNameWeight.key: .options(ListNameWeight.automatic),
            ListUnreadStyle.key: .options(ListUnreadStyle.automatic),
            ListTimeStyle.key: .options(ListTimeStyle.automatic),
            InAppBannerSize.key: .options(InAppBannerSize.standard),
            InAppBannerDuration.key: .options(InAppBannerDuration.standard),
            BannerPlacement.key: .options(BannerPlacement.automatic),
            BannerPlacement.pictureKey: .flag,
            BannerPlacement.timeKey: .flag,
            BannerPlacement.countKey: .flag,
            AppearanceColor.accentKey: .options(AppearanceColor.automatic),
            AppearanceColor.backgroundKey: .options(AppearanceColor.automatic),
            AppearanceColor.bubbleKey: .options(AppearanceColor.automatic),
            AppearanceColor.listFontKey: .options(MessageFontStyle.system)
        ]
        for value in LayoutValue.allCases { result[value.key] = .number(value.standard, value.range) }
        for flag in LayoutFlag.allCases { result[flag.key] = .flag }
        return result
    }()

    static let syncedKeys: [String] = fields.keys.sorted() + [key]

    enum Platform {
        case mac, mobile

        static var current: Self {
            #if os(macOS)
            .mac
            #else
            .mobile
            #endif
        }

        func supports(_ key: String) -> Bool {
            // Older clients hash unknown fields in the common profile entry.
            // Keep that wire format while limiting capture and restore to iOS.
            if Self.navigationKeys.contains(key) { return self == .mobile }
            return Self.owner(of: key).map { $0 == self } ?? true
        }

        private static let navigationKeys = Set(LayoutValue.navigation.map(\.key) + LayoutFlag.navigation.map(\.key))

        static func owner(of key: String) -> Self? {
            switch key {
            case InterfaceStyle.key, InterfaceStyle.tintKey: .mac
            case LayoutValue.headerPicture.key, LayoutFlag.headerPicture.key, ConversationBackdrop.key, MenuAppearance.reactionCount: .mobile
            default: nil
            }
        }
    }

    static func capture(_ name: String, icon: AppIconChoice, defaults: UserDefaults = .standard,
                        platform: Platform = .current, updating previous: Self? = nil) -> Self {
        // An update on another device keeps settings that only the original device can edit.
        var values = previous?.values ?? [:]
        for (key, field) in fields where platform.supports(key) {
            values[key] = field.read(key, from: defaults)
        }
        return Self(name: name, values: values, icon: icon.rawValue)
    }

    func matches(_ current: Self) -> Bool {
        icon == current.icon && values.allSatisfy { key, value in
            current.values[key].map { $0 == value } ?? true
        }
    }

    /// Offline devices can independently choose the same name. Resolve for display
    /// without renaming synced records or taking an existing numbered name.
    static func displayNames(_ library: Library) -> [String: String] {
        func folded(_ name: String) -> String {
            name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        var reserved = Set(library.values.map { folded($0.name) })
        var used = Set<String>()
        var result: [String: String] = [:]
        for id in library.keys.sorted() {
            guard let name = library[id]?.name else { continue }
            var label = name
            if !used.insert(folded(name)).inserted {
                var number = 2
                repeat {
                    label = "\(name) (\(number))"
                    number += 1
                } while !reserved.insert(folded(label)).inserted
            }
            result[id] = label
        }
        return result
    }

    @discardableResult
    func apply(to defaults: UserDefaults = .standard, platform: Platform = .current) -> Bool {
        var textChanged = false
        for (key, value) in values where platform.supports(key) {
            guard let field = Self.fields[key], let decoded = field.decoded(value) else { continue }
            if defaults.object(forKey: key) as? NSObject == decoded as? NSObject { continue }
            if key == MessageFontStyle.key || key == MessageTextScale.userDefaultsKey {
                let previous = field.read(key, from: defaults)
                textChanged = textChanged || field.decoded(previous) as? NSObject != decoded as? NSObject
            }
            defaults.set(decoded, forKey: key)
        }
        if textChanged && defaults === UserDefaults.standard { Self.refreshText() }
        return textChanged
    }

    static func refreshText() {
        MessageBubbleContent.invalidateParseCaches()
        NotificationCenter.default.post(name: MessageTextScale.didChangeNotification, object: nil)
    }

    static func library(_ data: Data) -> Library? {
        guard let profiles = try? JSONDecoder().decode(Library.self, from: data),
              profiles.allSatisfy({ UUID(uuidString: $0.key) != nil && !$0.value.name.isEmpty }) else { return nil }
        return profiles
    }
}

/// The device override stays in this installation. Only type defaults travel.
enum ProfileDevice: String, CaseIterable {
    case phone, pad, mac
    static var current: Self {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
        #else
        .mac
        #endif
    }

    /// An app-local identifier. No hardware, account or Matrix session ID is shared.
    static func installationID(in defaults: UserDefaults) -> String {
        let key = "appearance.installationID"
        if let value = defaults.string(forKey: key), UUID(uuidString: value) != nil { return value }
        let value = UUID().uuidString
        defaults.set(value, forKey: key)
        return value
    }

    static func overrideKey(in defaults: UserDefaults) -> String {
        "appearance.localProfile." + installationID(in: defaults)
    }

    var key: String { "appearance.defaultProfile." + rawValue }
    static let baselineKey = "appearance.beforeLocalProfile"
    static let appliedKey = "appearance.appliedProfile"
    static let manual = "manual"

    /// Save only explicitly stored values so leaving automatic mode does not
    /// publish a device's resolved defaults to the other devices.
    func activate(in defaults: UserDefaults, force: Bool = false) {
        let local = defaults.string(forKey: Self.overrideKey(in: defaults)) ?? ""
        let family = defaults.string(forKey: key) ?? ""
        let baseline = defaults.dictionary(forKey: Self.baselineKey)
        guard baseline != nil || !local.isEmpty || !family.isEmpty else { return }
        let data = defaults.data(forKey: AppearanceProfile.key) ?? Data("{}".utf8)
        guard let profiles = AppearanceProfile.library(data) else { return }
        let id = local == Self.manual ? "" : (profiles[local] == nil ? family : local)
        let platform: AppearanceProfile.Platform = self == .mac ? .mac : .mobile
        let keys = AppearanceProfile.syncedKeys.filter { $0 != AppearanceProfile.key && platform.supports($0) }
        let profile = profiles[id]
        if let profile {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let supported = Set(keys)
            let values = profile.values.filter { supported.contains($0.key) }
            guard let signature = try? encoder.encode([id: values]) else { return }
            if baseline != nil && !force && defaults.data(forKey: Self.appliedKey) == signature { return }
            if baseline == nil {
                var original: [String: Any] = [:]
                for key in keys { original[key] = defaults.object(forKey: key) }
                defaults.set(original, forKey: Self.baselineKey)
            }
            if let baseline { restore(baseline, keys: keys, defaults: defaults) }
            profile.apply(to: defaults, platform: platform)
            defaults.set(signature, forKey: Self.appliedKey)
        } else if let baseline {
            restore(baseline, keys: keys, defaults: defaults)
            defaults.removeObject(forKey: Self.appliedKey)
            defaults.removeObject(forKey: Self.baselineKey)
        }
    }

    private func restore(_ original: [String: Any], keys: [String], defaults: UserDefaults) {
        for key in keys { defaults.set(original[key], forKey: key) }
        if defaults === UserDefaults.standard { AppearanceProfile.refreshText() }
    }
}

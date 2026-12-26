import Contacts
import Foundation
import Observation

@Observable @MainActor
final class ContactsDirectory {
    static let shared = ContactsDirectory()

    private(set) var authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    private(set) var revision = 0
    private(set) var contactCount = 0
    private(set) var loadError: String?
    private(set) var readyForNotifications = false

    var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: ContactLinkFields.enabledKey)
            scheduleReload()
        }
    }
    var linkFields: ContactLinkFields {
        didSet {
            linkFields.save(to: defaults)
            scheduleReload()
        }
    }
    /// The label that marks a Matrix ID on a contact's card.
    var customLabel: String {
        didSet {
            guard customLabel != oldValue else { return }
            defaults.set(customLabel, forKey: ContactLinkFields.labelKey)
            scheduleReload()
        }
    }
    var isAuthorized: Bool {
        #if os(iOS)
        authorizationStatus == .authorized || authorizationStatus == .limited
        #else
        authorizationStatus == .authorized
        #endif
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var records: [ContactRecord.ID: ContactRecord] = [:]
    @ObservationIgnored private var matcher = ContactMatcher(records: [])
    @ObservationIgnored private let thumbnails = NSCache<NSString, NSData>()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var pendingReload: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: ContactLinkFields.enabledKey)
        linkFields = ContactLinkFields.load(from: defaults)
        customLabel = ContactLinkFields.label(in: defaults)
        thumbnails.countLimit = 64
        thumbnails.totalCostLimit = 8 * 1_024 * 1_024
        observers.append(NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.scheduleReload() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshSettings() }
        })
        scheduleReload()
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        pendingReload?.cancel()
    }

    func refreshAuthorization() {
        guard enabled, CNContactStore.authorizationStatus(for: .contacts) != authorizationStatus else { return }
        scheduleReload()
    }

    func requestAccess() async {
        do {
            _ = try await CNContactStore().requestAccess(for: .contacts)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        await reload()
    }

    func person(roomName: String?, directUserId: String?, directDisplayName: String?, allowed: ContactLinkFields = .all) -> ContactPerson? {
        _ = revision
        guard enabled, isAuthorized,
              let id = matcher.match(roomName: roomName, directUserId: directUserId, directDisplayName: directDisplayName, allowed: allowed),
              let record = records[id] else { return nil }
        return ContactPerson(id: id, name: record.displayName, hasImage: record.hasImage)
    }

    /// Full Matrix references for group notifications.
    var notificationMatrixLinks: [String: ContactRecord.ID] {
        guard enabled, isAuthorized, readyForNotifications else { return [:] }
        return matcher.uniqueMatrixLinks
    }

    func person(matrixID: String) -> ContactPerson? {
        _ = revision
        guard enabled, isAuthorized, let id = matcher.match(matrixID: matrixID), let record = records[id] else { return nil }
        return ContactPerson(id: id, name: record.displayName, hasImage: record.hasImage)
    }

    /// Everyone in Contacts, by name, for choosing one by hand.
    func people() -> [ContactPerson] {
        _ = revision
        guard enabled, isAuthorized else { return [] }
        return records.values
            .map { ContactPerson(id: $0.id, name: $0.displayName, hasImage: $0.hasImage) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Tells the views that which conversation shows which contact changed.
    func touch() {
        invalidateNotificationLinks()
        revision &+= 1
    }

    private func invalidateNotificationLinks() {
        #if os(iOS)
        if defaults === UserDefaults.standard { NotificationContactIndex.save(nil, in: NotificationIcon.defaults) }
        #endif
    }

    /// The contact with this identifier, for a link the user made.
    func person(id: ContactRecord.ID) -> ContactPerson? {
        _ = revision
        guard enabled, isAuthorized, let record = records[id] else { return nil }
        return ContactPerson(id: id, name: record.displayName, hasImage: record.hasImage)
    }

    func phoneNumbers(for id: ContactRecord.ID) -> [String] {
        _ = revision
        guard enabled, isAuthorized, linkFields.contains(.phoneNumbers) else { return [] }
        return records[id]?.phones ?? []
    }

    func thumbnail(for id: ContactRecord.ID) async -> Data? {
        guard enabled, isAuthorized, records[id]?.hasImage == true else { return nil }
        if let data = thumbnails.object(forKey: id as NSString) { return data as Data }
        let currentGeneration = generation
        let data = await Task.detached(priority: .utility) {
            Self.readThumbnail(id: id)
        }.value
        guard currentGeneration == generation, enabled, isAuthorized else { return nil }
        if let data { thumbnails.setObject(data as NSData, forKey: id as NSString, cost: data.count) }
        return data
    }

    func reload() async {
        readyForNotifications = false
        invalidateNotificationLinks()
        generation += 1
        let currentGeneration = generation
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        thumbnails.removeAllObjects()
        guard enabled, isAuthorized else {
            records = [:]
            matcher = ContactMatcher(records: [])
            contactCount = 0
            revision &+= 1
            return
        }
        let fields = linkFields
        let label = customLabel
        do {
            let result = try await Task.detached(priority: .utility) {
                let records = try Self.readContacts(fields: fields, label: label)
                return (records, ContactMatcher(records: records, fields: fields))
            }.value
            guard currentGeneration == generation, !Task.isCancelled else { return }
            records = Dictionary(result.0.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            matcher = result.1
            contactCount = records.count
            loadError = nil
            readyForNotifications = true
            revision &+= 1
        } catch {
            guard currentGeneration == generation else { return }
            records = [:]
            matcher = ContactMatcher(records: [])
            contactCount = 0
            loadError = error.localizedDescription
            revision &+= 1
        }
    }

    private func refreshSettings() {
        let newEnabled = defaults.bool(forKey: ContactLinkFields.enabledKey)
        let newFields = ContactLinkFields.load(from: defaults)
        if enabled != newEnabled { enabled = newEnabled }
        if linkFields != newFields { linkFields = newFields }
        let newLabel = ContactLinkFields.label(in: defaults)
        if customLabel != newLabel { customLabel = newLabel }
    }

    private func scheduleReload() {
        readyForNotifications = false
        invalidateNotificationLinks()
        pendingReload?.cancel()
        // Invalidate results from a load already in progress.
        generation += 1
        pendingReload = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await self?.reload()
        }
    }

    nonisolated private static func readContacts(fields: ContactLinkFields, label: String) throws -> [ContactRecord] {
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactInstantMessageAddressesKey as CNKeyDescriptor,
            CNContactSocialProfilesKey as CNKeyDescriptor,
            CNContactUrlAddressesKey as CNKeyDescriptor,
            CNContactRelationsKey as CNKeyDescriptor,
            CNContactImageDataAvailableKey as CNKeyDescriptor
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        var records: [ContactRecord] = []
        try CNContactStore().enumerateContacts(with: request) { contact, _ in
            let matrixFields = matrixFields(of: contact, fields: fields, label: label)
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
            records.append(ContactRecord(
                id: contact.identifier,
                displayName: name.isEmpty ? contact.organizationName : name,
                phones: fields.contains(.phoneNumbers) ? contact.phoneNumbers.map { $0.value.stringValue } : [],
                emails: fields.contains(.emailAddresses) ? contact.emailAddresses.map { $0.value as String } : [],
                matrixIDs: matrixFields.map(\.matrixID),
                matrixFields: matrixFields,
                hasImage: contact.imageDataAvailable
            ))
        }
        return records
    }

    /// The fields of a card that hold a Matrix ID, each ID once.
    ///
    /// A Matrix ID counts wherever it is written in full. The label, or the
    /// service's name, is asked for where a card says something else in the
    /// same form, as a related name or a social profile does.
    nonisolated static func matrixFields(of contact: CNContact, fields: ContactLinkFields, label: String) -> [ContactMatrixField] {
        func isMarked(_ value: String?) -> Bool {
            guard let value else { return false }
            return [label, ContactLinkFields.standardLabel].contains { $0.caseInsensitiveCompare(value) == .orderedSame }
        }
        let labelled = fields.contains(.labelled)
        var found: [ContactMatrixField] = []
        func add(_ id: String, _ kind: ContactMatrixField.Kind, _ value: String) {
            guard let matrixID = ContactMatcher.matrixID(value), !found.contains(where: { $0.matrixID == matrixID }) else { return }
            found.append(ContactMatrixField(id: id, kind: kind, matrixID: matrixID))
        }
        for field in contact.instantMessageAddresses
        where fields.contains(.instantMessage) || (labelled && (isMarked(field.label) || isMarked(field.value.service))) {
            add(field.identifier, .instantMessage, field.value.username)
        }
        for field in contact.socialProfiles
        where (fields.contains(.socialProfiles) && isMarked(field.value.service)) || (labelled && isMarked(field.label)) {
            add(field.identifier, .socialProfile, field.value.username)
        }
        for field in contact.urlAddresses where fields.contains(.urls) || (labelled && isMarked(field.label)) {
            add(field.identifier, .url, field.value as String)
        }
        for field in contact.contactRelations where labelled && isMarked(field.label) {
            add(field.identifier, .related, field.value.name)
        }
        return found
    }

    // MARK: - Matrix IDs on the cards

    /// Everyone whose card holds a Matrix ID, by name.
    func matrixCards(sorted: Bool = true) -> [(person: ContactPerson, fields: [ContactMatrixField])] {
        _ = revision
        guard enabled, isAuthorized else { return [] }
        let cards = records.values.filter { !$0.matrixFields.isEmpty }
            .map { (ContactPerson(id: $0.id, name: $0.displayName, hasImage: $0.hasImage), $0.matrixFields) }
        return sorted ? cards.sorted { $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending } : cards
    }

    /// Writes a Matrix ID on a contact's card, as an instant message address
    /// under the person's own label. Every device with these contacts then
    /// knows whose account it is.
    func addMatrixID(_ matrixID: String, to id: ContactRecord.ID) async throws {
        guard let matrixID = ContactMatcher.matrixID(matrixID) else { throw CardError.notAMatrixID }
        let label = customLabel
        let active: ContactLinkFields = linkFields.contains(.instantMessage) ? .instantMessage : .labelled
        try await edit(id) { card in
            guard !Self.matrixFields(of: card, fields: active, label: label)
                .contains(where: { $0.kind == .instantMessage && $0.matrixID == matrixID }) else { return }
            card.instantMessageAddresses.append(CNLabeledValue(
                label: label, value: CNInstantMessageAddress(username: matrixID, service: ContactLinkFields.standardLabel)))
        }
        // Written to be used: with both of its kinds off it would not show.
        if linkFields.isDisjoint(with: [.instantMessage, .labelled]) { linkFields.insert(.labelled) }
    }

    /// Takes a Matrix ID off a contact's card; the rest of the card stays.
    func removeMatrixField(_ field: ContactMatrixField, from id: ContactRecord.ID) async throws {
        try await edit(id) { card in
            switch field.kind {
            case .instantMessage: card.instantMessageAddresses.removeAll { $0.identifier == field.id }
            case .socialProfile: card.socialProfiles.removeAll { $0.identifier == field.id }
            case .url: card.urlAddresses.removeAll { $0.identifier == field.id }
            case .related: card.contactRelations.removeAll { $0.identifier == field.id }
            }
        }
    }

    enum CardError: LocalizedError {
        case notAMatrixID, missing
        var errorDescription: String? {
            switch self {
            case .notAMatrixID: "Enter a full Matrix ID, such as @name:example.org."
            case .missing: "This contact can no longer be found."
            }
        }
    }

    private func edit(_ id: ContactRecord.ID, _ change: @escaping @Sendable (CNMutableContact) -> Void) async throws {
        try await Task.detached(priority: .userInitiated) {
            let store = CNContactStore()
            let keys = [CNContactInstantMessageAddressesKey, CNContactSocialProfilesKey, CNContactUrlAddressesKey,
                        CNContactRelationsKey].map { $0 as CNKeyDescriptor }
            guard let card = try store.unifiedContact(withIdentifier: id, keysToFetch: keys).mutableCopy() as? CNMutableContact else {
                throw CardError.missing
            }
            change(card)
            let request = CNSaveRequest()
            request.update(card)
            try store.execute(request)
        }.value
        await reload()
    }

    nonisolated private static func readThumbnail(id: String) -> Data? {
        let contact = try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [
            CNContactThumbnailImageDataKey as CNKeyDescriptor
        ])
        return contact?.thumbnailImageData
    }
}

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

    func requestAccess() async {
        do {
            _ = try await CNContactStore().requestAccess(for: .contacts)
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
        await reload()
    }

    func person(roomName: String?, directUserId: String?, directDisplayName: String?) -> ContactPerson? {
        _ = revision
        guard enabled, isAuthorized,
              let id = matcher.match(roomName: roomName, directUserId: directUserId, directDisplayName: directDisplayName),
              let record = records[id] else { return nil }
        return ContactPerson(id: id, name: record.displayName, hasImage: record.hasImage)
    }

    /// The contact whose card holds this Matrix ID.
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
    func touch() { revision &+= 1 }

    /// The contact with this identifier, for a link the user made.
    func person(id: ContactRecord.ID) -> ContactPerson? {
        _ = revision
        guard enabled, isAuthorized, let record = records[id] else { return nil }
        return ContactPerson(id: id, name: record.displayName, hasImage: record.hasImage)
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
        do {
            let result = try await Task.detached(priority: .utility) {
                let records = try Self.readContacts(fields: fields)
                return (records, ContactMatcher(records: records, fields: fields))
            }.value
            guard currentGeneration == generation, !Task.isCancelled else { return }
            records = Dictionary(result.0.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            matcher = result.1
            contactCount = records.count
            loadError = nil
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
    }

    private func scheduleReload() {
        pendingReload?.cancel()
        // Invalidate results from a load already in progress.
        generation += 1
        pendingReload = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await self?.reload()
        }
    }

    nonisolated private static func readContacts(fields: ContactLinkFields) throws -> [ContactRecord] {
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactInstantMessageAddressesKey as CNKeyDescriptor,
            CNContactSocialProfilesKey as CNKeyDescriptor,
            CNContactUrlAddressesKey as CNKeyDescriptor,
            CNContactImageDataAvailableKey as CNKeyDescriptor
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        var records: [ContactRecord] = []
        try CNContactStore().enumerateContacts(with: request) { contact, _ in
            var matrixIDs: [String] = []
            if fields.contains(.instantMessage) {
                matrixIDs += contact.instantMessageAddresses.compactMap {
                    let address = $0.value
                    guard address.service.caseInsensitiveCompare("Matrix") == .orderedSame ||
                            ContactMatcher.matrixID(address.username) != nil else { return nil }
                    return ContactMatcher.matrixID(address.username)
                }
            }
            if fields.contains(.socialProfiles) {
                matrixIDs += contact.socialProfiles.compactMap {
                    guard $0.value.service.caseInsensitiveCompare("Matrix") == .orderedSame else { return nil }
                    return ContactMatcher.matrixID($0.value.username)
                }
            }
            if fields.contains(.urls) {
                matrixIDs += contact.urlAddresses.compactMap { ContactMatcher.matrixID($0.value as String) }
            }
            let name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
            records.append(ContactRecord(
                id: contact.identifier,
                displayName: name.isEmpty ? contact.organizationName : name,
                phones: fields.contains(.phoneNumbers) ? contact.phoneNumbers.map { $0.value.stringValue } : [],
                emails: fields.contains(.emailAddresses) ? contact.emailAddresses.map { $0.value as String } : [],
                matrixIDs: matrixIDs,
                hasImage: contact.imageDataAvailable
            ))
        }
        return records
    }

    nonisolated private static func readThumbnail(id: String) -> Data? {
        let contact = try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [
            CNContactThumbnailImageDataKey as CNKeyDescriptor
        ])
        return contact?.thumbnailImageData
    }
}

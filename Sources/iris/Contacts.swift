import ArgumentParser
import Contacts
import Foundation

struct ContactsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "contacts",
        abstract: "Apple Contacts, read only: find contacts and show one.",
        subcommands: [ContactSearch.self, ContactShow.self]
    )
}

private let accessNote = """
    The first run asks for Contacts access; a prompt not answered within \(accessPromptSeconds) seconds is an \
    error, and the call can be repeated once it is answered. A denial is changed under System Settings › \
    Privacy & Security › Contacts. With --never-ask, as iris mcp --http passes it, a Mac that was never asked is an \
    error instead of a prompt. A contact's note and image are never read.
    """

private let neverAskHelp: ArgumentHelp = "Never show the Contacts permission dialog: when Iris has not been given Contacts access yet, fail instead. iris mcp --http passes it, so a remote call never puts a dialog on a Mac nobody may be at."

struct ContactSearch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Find contacts by name, email address or phone number.",
        discussion: """
            A query with @ in it finds contacts with that whole email address, ignoring case; part of an \
            address, such as a domain, finds none. A query of digits, spaces and + - ( ) . with at least 3 \
            digits finds contacts with that phone number, as Contacts matches numbers: give it with + and its \
            country code, +1 713 555 0100, since numbers are usually kept that way and one without a country \
            code is often not found. Anything else finds contacts matching that name, which can hold several \
            words; a company card is found by its company name.

            Each contact has every one of these keys, always there, null when empty. id: for `iris contacts \
            show`. name: the full name as Contacts shows it; for a company card the company; else the first \
            email or phone; "" when the card has none of these. givenName, familyName, organization. emails \
            and phones: [] or [{label, value}]; label is home, work, mobile and so on, in this Mac's \
            language, lowercased, or null. Sorted by name ignoring case, then id; at most --limit.

            \(accessNote)
            """
    )

    @Argument(help: "A name, an email address or a phone number. Not empty.")
    var query: String

    @Option(help: "At most this many contacts, 1 to 200.")
    var limit = 25

    @Flag(help: neverAskHelp)
    var neverAsk = false

    func validate() throws {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("the query must not be empty")
        }
        guard (1...200).contains(limit) else { throw ValidationError("--limit must be 1 to 200") }
    }

    func run() async throws {
        let store = try await grantedContactStore(neverAsk: neverAsk)
        let predicate = switch contactQuery(query) {
        case .email(let address): CNContact.predicateForContacts(matchingEmailAddress: address)
        case .phone(let number): CNContact.predicateForContacts(matching: CNPhoneNumber(stringValue: number))
        case .name(let name): CNContact.predicateForContacts(matchingName: name)
        }
        let contacts = try store.unifiedContacts(matching: predicate, keysToFetch: contactSearchKeys)
        try emit(Array(try contacts.map(ContactSummary.init).sorted(by: contactPrecedes).prefix(limit)))
    }
}

struct ContactShow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one contact by its id, from `iris contacts search`.",
        discussion: """
            Every key always there, null when empty: the keys of `iris contacts search`, and jobTitle, nickname, \
            addresses: [] or [{label, street, city, state, postalCode, country}], and birthday: YYYY-MM-DD, \
            or --MM-DD when the year is not set.

            \(accessNote)
            """
    )

    @Argument(help: "Contact id, from `iris contacts search`.")
    var id: String

    @Flag(help: neverAskHelp)
    var neverAsk = false

    func run() async throws {
        let store = try await grantedContactStore(neverAsk: neverAsk)
        let contact: CNContact
        do {
            contact = try store.unifiedContact(withIdentifier: id, keysToFetch: contactShowKeys)
        } catch let error as CNError where error.code == .recordDoesNotExist || error.code == .recordIdentifierInvalid {
            throw IrisError("no contact with id \(id); see `iris contacts search`")
        }
        try emit(try ContactDetail(contact))
    }
}

/// What a search query is matched against.
enum ContactQuery: Equatable {
    case email(String)
    case phone(String)
    case name(String)
}

func contactQuery(_ text: String) -> ContactQuery {
    let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if query.contains("@") { return .email(query) }
    let digits = query.filter { ("0"..."9").contains($0) }.count
    if digits >= 3 && query.allSatisfy({ ("0"..."9").contains($0) || " +-().".contains($0) }) {
        return .phone(query)
    }
    return .name(query)
}

// Each list is both what is fetched and all the encoder reads: reading a key that was not fetched raises an
// Objective-C exception, which ends the process.
private let contactSearchKeys: [CNKeyDescriptor] = [
    CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
    CNContactGivenNameKey as CNKeyDescriptor,
    CNContactFamilyNameKey as CNKeyDescriptor,
    CNContactOrganizationNameKey as CNKeyDescriptor,
    CNContactEmailAddressesKey as CNKeyDescriptor,
    CNContactPhoneNumbersKey as CNKeyDescriptor,
]

private let contactShowKeys: [CNKeyDescriptor] = contactSearchKeys + [
    CNContactJobTitleKey as CNKeyDescriptor,
    CNContactNicknameKey as CNKeyDescriptor,
    CNContactPostalAddressesKey as CNKeyDescriptor,
    CNContactBirthdayKey as CNKeyDescriptor,
]

struct LabeledText: Encodable, Equatable {
    let label: String?
    let value: String

    enum CodingKeys: CodingKey { case label, value }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(value, forKey: .value)
    }
}

struct ContactAddress: Encodable {
    let label: String?
    let street, city, state, postalCode, country: String?

    enum CodingKeys: CodingKey { case label, street, city, state, postalCode, country }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encode(street, forKey: .street)
        try container.encode(city, forKey: .city)
        try container.encode(state, forKey: .state)
        try container.encode(postalCode, forKey: .postalCode)
        try container.encode(country, forKey: .country)
    }
}

/// A contact as search lists it, copied out of Contacts.
struct ContactSummary: Encodable {
    let id: String
    let name: String
    let givenName: String?
    let familyName: String?
    let organization: String?
    let emails: [LabeledText]
    let phones: [LabeledText]

    enum CodingKeys: CodingKey { case id, name, givenName, familyName, organization, emails, phones }

    // Written out so a missing value reads null instead of dropping the key.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(givenName, forKey: .givenName)
        try container.encode(familyName, forKey: .familyName)
        try container.encode(organization, forKey: .organization)
        try container.encode(emails, forKey: .emails)
        try container.encode(phones, forKey: .phones)
    }
}

extension ContactSummary {
    init(_ contact: CNContact) throws {
        guard contact.areKeysAvailable(contactSearchKeys) else {
            throw IrisError("Contacts did not return the fields asked for; try again")
        }
        let emails = contact.emailAddresses.map { LabeledText(label: labelWord($0.label), value: $0.value as String) }
        let phones = contact.phoneNumbers.map { LabeledText(label: labelWord($0.label), value: $0.value.stringValue) }
        self.init(id: contact.identifier,
                  name: contactName(formatted: CNContactFormatter.string(from: contact, style: .fullName),
                                    organization: contact.organizationName, emails: emails, phones: phones),
                  givenName: nonEmpty(contact.givenName), familyName: nonEmpty(contact.familyName),
                  organization: nonEmpty(contact.organizationName), emails: emails, phones: phones)
    }
}

/// A contact as show prints it: the search keys and more.
struct ContactDetail: Encodable {
    let summary: ContactSummary
    let jobTitle: String?
    let nickname: String?
    let addresses: [ContactAddress]
    let birthday: String?

    enum CodingKeys: CodingKey { case jobTitle, nickname, addresses, birthday }

    func encode(to encoder: Encoder) throws {
        try summary.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jobTitle, forKey: .jobTitle)
        try container.encode(nickname, forKey: .nickname)
        try container.encode(addresses, forKey: .addresses)
        try container.encode(birthday, forKey: .birthday)
    }
}

extension ContactDetail {
    init(_ contact: CNContact) throws {
        guard contact.areKeysAvailable(contactShowKeys) else {
            throw IrisError("Contacts did not return the fields asked for; try again")
        }
        let addresses = contact.postalAddresses.map { item in
            let address = item.value
            return ContactAddress(label: labelWord(item.label), street: nonEmpty(address.street),
                                  city: nonEmpty(address.city), state: nonEmpty(address.state),
                                  postalCode: nonEmpty(address.postalCode), country: nonEmpty(address.country))
        }
        self.init(summary: try ContactSummary(contact), jobTitle: nonEmpty(contact.jobTitle),
                  nickname: nonEmpty(contact.nickname), addresses: addresses,
                  birthday: contact.birthday.flatMap(birthdayText))
    }
}

/// The name a contact is listed by, never empty while the card holds anything to tell it by.
func contactName(formatted: String?, organization: String, emails: [LabeledText], phones: [LabeledText]) -> String {
    nonEmpty(formatted ?? "") ?? nonEmpty(organization) ?? emails.first?.value ?? phones.first?.value ?? ""
}

/// The label in this Mac's language, lowercased: home, work, mobile. A label of the user's own is kept, lowercased.
func labelWord(_ label: String?) -> String? {
    guard let label, !label.isEmpty else { return nil }
    return nonEmpty(CNLabeledValue<NSString>.localizedString(forLabel: label).lowercased())
}

/// YYYY-MM-DD, or --MM-DD, ISO 8601's form for a date without a year.
func birthdayText(_ birthday: DateComponents) -> String? {
    guard let month = birthday.month, let day = birthday.day,
          (1...12).contains(month), (1...31).contains(day) else { return nil }
    if let year = birthday.year, year != NSDateComponentUndefined {
        return String(format: "%04ld-%02ld-%02ld", year, month, day)
    }
    return String(format: "--%02ld-%02ld", month, day)
}

func contactPrecedes(_ a: ContactSummary, _ b: ContactSummary) -> Bool {
    let order = a.name.caseInsensitiveCompare(b.name)
    return order == .orderedSame ? bytesPrecede(a.id, b.id) : order == .orderedAscending
}

private func nonEmpty(_ text: String) -> String? {
    text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
}

/// The Contacts permission in the words `describe` uses for Calendar and Reminders. Never asks.
func contactsPermission() -> String {
    let status = CNContactStore.authorizationStatus(for: .contacts)
    switch status {
    case .notDetermined: return "not determined"
    case .restricted: return "restricted"
    case .denied: return "denied"
    case .authorized: return "full access"
    default: return "unknown (\(status.rawValue))"
    }
}

let contactsNotAsked = "Iris has not been given Contacts access yet; open the Iris menu on the Mac and, under Contacts, choose Read Only or Allow Contacts Access…"
private let contactsDenied = "contacts access denied; allow Iris under System Settings › Privacy & Security › Contacts"
private let contactsRestricted = "contacts access is restricted by this Mac's administrator, so Iris cannot read contacts"

/// Why a command cannot read contacts before it asks anything: denied, or never asked while it may not ask. nil
/// when it may go on: access given, or never asked and it may ask.
func contactsRefusal(_ status: CNAuthorizationStatus, neverAsk: Bool) -> String? {
    switch status {
    case .authorized: nil
    case .notDetermined: neverAsk ? contactsNotAsked : nil
    case .restricted: contactsRestricted
    default: contactsDenied
    }
}

func grantedContactStore(neverAsk: Bool = false) async throws -> CNContactStore {
    let store = CNContactStore()
    let status = CNContactStore.authorizationStatus(for: .contacts)
    if let refusal = contactsRefusal(status, neverAsk: neverAsk) { throw IrisError(refusal) }
    switch status {
    case .authorized:
        return store
    case .notDetermined:
        do {
            if try await promptAccess("Contacts", within: Double(accessPromptSeconds), { try await store.requestAccess(for: .contacts) }) {
                return store
            }
        } catch let error as CNError where error.code == .authorizationDenied {
            // A denial can arrive as an error instead of false.
        }
    default:
        break
    }
    throw IrisError(contactsDenied)
}

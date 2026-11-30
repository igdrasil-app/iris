import ArgumentParser
import Contacts
import Foundation

struct ContactsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "contacts",
        abstract: "Apple Contacts: find contacts, show one, add one, and add emails, phones and addresses to one. Never replaces or deletes.",
        subcommands: [ContactSearch.self, ContactShow.self, ContactAdd.self, ContactAppend.self]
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

private let writesNote = """
    Iris only adds: a new contact, or new values on one. It never replaces, removes or deletes anything in Contacts. \
    Emails, phones and addresses are saved with no label (label null). An address is one line of text, kept as the \
    street with the other parts empty: Iris does not split it into city, postal code and country.
    """

struct ContactAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Add a contact. Prints it as `iris contacts show` does.",
        discussion: """
            At least one of --given, --family and --organization, not blank, each one line. A value given twice is \
            refused (an email compared ignoring case, a phone number by its digits, with or without a country code of 1 to 3 digits or one trunk 0 or 8 (at least 8 digits matching), an address by its text). Saved in the default account, as \
            Contacts sets it (Settings › General › Default Account). A year-less birthday starts with --, so it is \
            given with =: --birthday=--03-04.

            \(writesNote)

            Once the contact is saved, an error says so and names it: check with `iris contacts search` before adding \
            it again, never add it again blindly.

            \(accessNote)
            """
    )

    @Option(help: "Given (first) name.")
    var given: String?

    @Option(help: "Family (last) name.")
    var family: String?

    @Option(help: "Company or organization; a card with only this is a company card.")
    var organization: String?

    @Option(help: "An email address. Repeat for more.")
    var email: [String] = []

    @Option(help: "A phone number, best with + and its country code. Repeat for more.")
    var phone: [String] = []

    @Option(help: "A postal address as one line of text, kept as the street. Repeat for more.")
    var address: [String] = []

    @Option(help: "YYYY-MM-DD, or --MM-DD without a year (written --birthday=--MM-DD).")
    var birthday: String?

    @Flag(help: neverAskHelp)
    var neverAsk = false

    func validate() throws {
        if [given, family, organization].allSatisfy({ nonEmpty($0 ?? "") == nil }) {
            throw ValidationError("give at least one of --given, --family and --organization, not blank")
        }
        for (option, value) in [("--given", given), ("--family", family), ("--organization", organization)] {
            if value?.contains(where: \.isNewline) == true { throw ValidationError("\(option) must be one line") }
        }
        try checkValues(email: email, phone: phone, address: address)
        if let birthday { _ = try birthdayComponents(birthday) }
    }

    func run() async throws {
        let store = try await grantedContactStore(neverAsk: neverAsk)
        let contact = CNMutableContact()
        contact.givenName = nonEmpty(given ?? "").map(trimmed) ?? ""
        contact.familyName = nonEmpty(family ?? "").map(trimmed) ?? ""
        contact.organizationName = nonEmpty(organization ?? "").map(trimmed) ?? ""
        // With only an organization it is a company card, listed and shown by the company's name.
        if contact.givenName.isEmpty && contact.familyName.isEmpty { contact.contactType = .organization }
        appendValues(to: contact, email: email, phone: phone, address: address)
        if let birthday { contact.birthday = try birthdayComponents(birthday) }
        let save = CNSaveRequest()
        save.add(contact, toContainerWithIdentifier: nil)
        do {
            try store.execute(save)
        } catch {
            throw saveFailure(error as NSError, name: nil, id: nil)
        }
        // From here on the contact exists: no error may invite adding it again.
        let id = contact.identifier
        try contactReadBack(id, added: true) { try emit(ContactDetail(store.unifiedContact(withIdentifier: $0, keysToFetch: contactShowKeys))) }
    }
}

struct ContactAppend: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "append",
        abstract: "Add emails, phone numbers or postal addresses to a contact. Prints it as `iris contacts show` does.",
        discussion: """
            At least one value. Refused, with nothing written: a value the contact already has, named in the error \
            (an email compared ignoring case, a phone number by its digits, with or without a country code of 1 to 3 digits or one trunk 0 or 8 (at least 8 digits matching), an address by its text, against the \
            street or all of its parts joined with ", "), or one given twice; a person whose cards in several \
            accounts are linked as one, since a change goes to every card. Contacts itself refuses a contact that has \
            a note (error 134092), with nothing written: the error says so; add the values in Contacts on the Mac.

            \(writesNote)

            Once the values are saved, an error says so: check with `iris contacts show` before adding them again, \
            never add them again blindly.

            \(accessNote)
            """
    )

    @Argument(help: "Contact id, from `iris contacts search`.")
    var id: String

    @Option(help: "An email address to add. Repeat for more.")
    var email: [String] = []

    @Option(help: "A phone number to add, best with + and its country code. Repeat for more.")
    var phone: [String] = []

    @Option(help: "A postal address to add, as one line of text, kept as the street. Repeat for more.")
    var address: [String] = []

    @Flag(help: neverAskHelp)
    var neverAsk = false

    func validate() throws {
        if email.isEmpty && phone.isEmpty && address.isEmpty {
            throw ValidationError("give at least one --email, --phone or --address")
        }
        try checkValues(email: email, phone: phone, address: address)
    }

    func run() async throws {
        let store = try await grantedContactStore(neverAsk: neverAsk)
        let contact: CNContact
        do {
            contact = try store.unifiedContact(withIdentifier: id, keysToFetch: contactAppendKeys)
        } catch let error as CNError where error.code == .recordDoesNotExist || error.code == .recordIdentifierInvalid {
            throw IrisError.refusal("no contact with id \(id); see `iris contacts search`")
        }
        guard contact.areKeysAvailable(contactAppendKeys) else {
            throw IrisError.refusal("Contacts did not return the fields asked for; nothing was written")
        }
        let cardName = nonEmpty(CNContactFormatter.string(from: contact, style: .fullName) ?? "")
            ?? nonEmpty(contact.organizationName)
        let name = cardName ?? "the contact \(id)"
        let containers = try store.containers(matching: CNContainer.predicateForContainerOfContact(withIdentifier: id)).count
        let cards = try separateCards(store, id)
        let shown = CardValues(contact)
        let namesakes = try namesakeCards(store, name: cardName)
        if isLinkedPerson(requested: id, unified: contact.identifier, containers: containers, cards: cards.count)
            || cards.contains(where: { showsMore(shown, than: CardValues($0)) })
            || linkedThroughCards(requested: id, person: contact.identifier, cards: namesakes) {
            throw IrisError.refusal("\(name) is one person across several accounts (linked cards); Iris does not change linked "
                + "contacts, so nothing was written — change it in Contacts on the Mac")
        }
        let existing = ExistingValues(
            emails: contact.emailAddresses.map { $0.value as String },
            phones: contact.phoneNumbers.map { $0.value.stringValue },
            addresses: contact.postalAddresses.map { address in
                let parts = [address.value.street, address.value.city, address.value.state,
                             address.value.postalCode, address.value.country]
                return [address.value.street, parts.compactMap { nonEmpty($0) }.joined(separator: ", ")]
            })
        if let refusal = duplicateRefusal(name, email: email, phone: phone, address: address, existing: existing) {
            throw IrisError.refusal(refusal)
        }
        guard let changed = contact.mutableCopy() as? CNMutableContact else {
            throw IrisError.refusal("Contacts could not copy \(name) to change it; nothing was written")
        }
        appendValues(to: changed, email: email, phone: phone, address: address)
        let save = CNSaveRequest()
        save.update(changed)
        do {
            try store.execute(save)
        } catch {
            throw saveFailure(error as NSError, name: name, id: id)
        }
        try contactReadBack(id, added: false) { try emit(ContactDetail(store.unifiedContact(withIdentifier: $0, keysToFetch: contactShowKeys))) }
    }
}

/// The cards Contacts keeps for this id, not unified, with the values append compares: one for a contact in one account.
private func separateCards(_ store: CNContactStore, _ id: String) throws -> [CNContact] {
    let request = CNContactFetchRequest(keysToFetch: [CNContactEmailAddressesKey as CNKeyDescriptor,
                                                      CNContactPhoneNumbersKey as CNKeyDescriptor,
                                                      CNContactPostalAddressesKey as CNKeyDescriptor])
    request.predicate = CNContact.predicateForContacts(withIdentifiers: [id])
    request.unifyResults = false
    var cards: [CNContact] = []
    try store.enumerateContacts(with: request) { card, _ in cards.append(card) }
    return cards
}

/// The cards, not unified, that Contacts finds by this name, each with the id of the person it unifies to: a card linked
/// to another is found this way, whatever values it holds. None for a contact without a name.
private func namesakeCards(_ store: CNContactStore, name: String?) throws -> [(id: String, person: String)] {
    guard let name else { return [] }
    let request = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor])
    request.predicate = CNContact.predicateForContacts(matchingName: name)
    request.unifyResults = false
    var ids: [String] = []
    try store.enumerateContacts(with: request) { card, _ in ids.append(card.identifier) }
    return try ids.map { id in
        (id, try store.unifiedContact(withIdentifier: id, keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor]).identifier)
    }
}

/// Whether another card unifies to the same person as the id given: then the person is linked.
func linkedThroughCards(requested: String, person: String, cards: [(id: String, person: String)]) -> Bool {
    cards.contains { $0.id != requested && $0.person == person }
}

/// A contact's emails, phone numbers and postal addresses (each as all its parts joined), as `showsMore` compares them.
struct CardValues {
    var emails: [String] = []
    var phones: [String] = []
    var addresses: [String] = []
}

extension CardValues {
    init(_ contact: CNContact) {
        self.init(emails: contact.emailAddresses.map { $0.value as String },
                  phones: contact.phoneNumbers.map { $0.value.stringValue },
                  addresses: contact.postalAddresses.map { item in
                      let address = item.value
                      return [address.street, address.city, address.state, address.postalCode, address.country]
                          .joined(separator: "\n")
                  })
    }
}

/// Whether the contact as Contacts shows it has a value its one card does not: values from another card linked to it,
/// whatever ids Contacts gives the person and its cards.
func showsMore(_ shown: CardValues, than card: CardValues) -> Bool {
    !Set(shown.emails.map { $0.lowercased() }).isSubset(of: card.emails.map { $0.lowercased() })
        || !Set(shown.phones).isSubset(of: card.phones)
        || !Set(shown.addresses).isSubset(of: card.addresses)
}

/// Whether a change through this id could reach more than one card: the id names one card of a linked person, the
/// card's account cannot be found (a linked person's own id has none), or the id stands for several cards. Fails
/// closed: only one card in one account, under the id given, may be changed.
func isLinkedPerson(requested: String, unified: String, containers: Int, cards: Int) -> Bool {
    unified != requested || containers != 1 || cards != 1
}

/// Every value a contact already has, as `duplicateRefusal` compares them: each address as its street and as all
/// its parts joined.
struct ExistingValues {
    var emails: [String] = []
    var phones: [String] = []
    var addresses: [[String]] = []
}

/// The refusal for the first new value the contact already has, or that is given twice, naming it; nil when none.
/// An email is compared ignoring case, a phone number by `samePhone`, an address by its text ignoring case.
func duplicateRefusal(_ name: String, email: [String], phone: [String], address: [String], existing: ExistingValues) -> String? {
    func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    func first(_ noun: String, _ values: [String], _ had: [String], _ same: (String, String) -> Bool) -> String? {
        var given: [String] = []
        for value in values {
            if had.contains(where: { same($0, value) }) { return "\(name) already has the \(noun) \(trimmed(value)); nothing was written" }
            if given.contains(where: { same($0, value) }) { return "the \(noun) \(trimmed(value)) is given twice; nothing was written" }
            given.append(value)
        }
        return nil
    }
    func sameText(_ a: String, _ b: String) -> Bool {
        let key = trimmed(a).lowercased()
        return !key.isEmpty && key == trimmed(b).lowercased()
    }
    return first("email", email, existing.emails, sameText)
        ?? first("phone number", phone, existing.phones, samePhone)
        ?? first("address", address, existing.addresses.flatMap { $0 }, sameText)
}

/// The same number by its digits, with or without a country code or a trunk prefix (020 7946 0958, +44 20 7946 0958).
func samePhone(_ a: String, _ b: String) -> Bool {
    let (x, y) = (phoneDigits(a), phoneDigits(b))
    if x.isEmpty || y.isEmpty { return false }
    if x == y { return true }
    // The longer may carry a country code (1 to 3 digits) the shorter leaves out, and the shorter may carry one
    // trunk prefix (0, or 8 as in Kazakhstan) instead; at least 8 digits must match, so a local 7-digit number
    // never matches a full one, and numbers that differ only in their area code never match.
    // Both ways round: with a trunk prefix the two can have the same number of digits (8 701 …, +7 701 …).
    for (long, short) in [(x, y), (y, x)] {
        for national in [short] + (short.first == "0" || short.first == "8" ? [String(short.dropFirst())] : []) {
            let extra = long.count - national.count
            if national.count >= 8, (1...3).contains(extra), long.hasSuffix(national) { return true }
        }
    }
    return false
}

private func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

func phoneDigits(_ text: String) -> String {
    String(text.filter { ("0"..."9").contains($0) })
}

/// Contacts' errors for a request it rejects as made: denied, unknown or read-only records, invalid values.
private let refusedBeforeWriting: Set<Int> = Set([
    CNError.Code.authorizationDenied, .noAccessableWritableContainers, .unauthorizedKeys, .recordDoesNotExist,
    .insertedRecordAlreadyExists, .containmentCycle, .containmentScope, .parentRecordDoesNotExist,
    .recordIdentifierInvalid, .recordNotWritable, .parentContainerNotWritable, .validationMultipleErrors,
    .validationTypeMismatch,
    .validationConfigurationError, .policyViolation,
].map(\.rawValue))

/// What an error from the save means, never Contacts' own text. One of `refusedBeforeWriting` wrote nothing. Error 134092
/// is the store failing to read a note Iris may not read, a card that has a note, measured to write nothing. Both are
/// marked unchanged. Any other error came once the save was sent, so whether it was saved is not known: its number,
/// and what to check before repeating it. `id` is nil for a new contact.
func saveFailure(_ error: NSError, name: String?, id: String?) -> IrisError {
    let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
    let noteFault = [error, underlying].contains { $0?.domain == NSCocoaErrorDomain && $0?.code == 134092 }
    if noteFault, let name {
        return IrisError.refusal("\(name) has a note, which Iris cannot read, so Contacts does not let Iris change it; nothing "
            + "was written — add it in Contacts on the Mac")
    }
    if error.domain == CNErrorDomain, refusedBeforeWriting.contains(error.code) {
        return IrisError.refusal("Contacts refused saving \(name.map { "the change to \($0)" } ?? "the new contact") (error \(error.code)); "
            + "nothing was written")
    }
    guard let name, let id else {
        return IrisError("Contacts answered error \(error.code) to saving the new contact; whether it was added is not known: "
            + "check with `iris contacts search` before adding it again")
    }
    return IrisError("Contacts answered error \(error.code) to saving the change to \(name); whether it was saved is not known: "
        + "check with `iris contacts show \(id)` before adding the values again")
}

/// Reads the contact back and prints it as show does, once saved. Any failure here, the printing too, comes after the
/// save: the error says it was saved and not to save it again, never to try again.
func contactReadBack(_ id: String, added: Bool, print: (String) throws -> Void) throws {
    do {
        try print(id)
    } catch {
        let what = added ? "the contact \(id) was added" : "the values were added to the contact \(id)"
        throw IrisError("\(what) but could not be read back; do not add \(added ? "it" : "them") again: check with "
            + "`iris contacts show \(id)` first")
    }
}

/// Values must not be blank or more than one line, none given twice, and a phone number needs a digit, or two numbers
/// without any would read as the same.
private func checkValues(email: [String], phone: [String], address: [String]) throws {
    for (option, values) in [("--email", email), ("--phone", phone), ("--address", address)] {
        if values.contains(where: { nonEmpty($0) == nil }) { throw ValidationError("\(option) must not be blank") }
    }
    for (option, values) in [("--email", email), ("--phone", phone), ("--address", address)] {
        if values.contains(where: { $0.contains(where: \.isNewline) }) { throw ValidationError("\(option) must be one line") }
    }
    if phone.contains(where: { phoneDigits($0).isEmpty }) { throw ValidationError("--phone needs at least one digit") }
    // Given twice: two of the same would be saved.
    if let refusal = duplicateRefusal("", email: email, phone: phone, address: address, existing: ExistingValues()) {
        throw ValidationError(refusal)
    }
}

/// The values as new entries without a label, after any the contact has.
private func appendValues(to contact: CNMutableContact, email: [String], phone: [String], address: [String]) {
    contact.emailAddresses += email.map { CNLabeledValue(label: nil, value: trimmed($0) as NSString) }
    contact.phoneNumbers += phone.map { CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: trimmed($0))) }
    contact.postalAddresses += address.map { text in
        let postal = CNMutablePostalAddress()
        postal.street = trimmed(text)
        return CNLabeledValue(label: nil, value: postal as CNPostalAddress)
    }
}

/// YYYY-MM-DD, or --MM-DD without a year, as a real day: 29 February only in a leap year, or without one.
func birthdayComponents(_ text: String) throws -> DateComponents {
    // ASCII digits only: \d also takes fullwidth and other scripts' digits.
    let match = text.wholeMatch(of: #/([0-9]{4}|-)-([0-9]{2})-([0-9]{2})/#)
    guard let match, let month = Int(match.2), let day = Int(match.3) else {
        throw ValidationError("--birthday must be YYYY-MM-DD, or --MM-DD without a year")
    }
    // No year only in the --MM-DD form; year 0 is no year Contacts keeps.
    let year = match.1 == "-" ? nil : Int(match.1)
    if year == 0 { throw ValidationError("--birthday \(text) is not a day") }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    // Without a year, a leap year stands in, so 29 February is a day.
    let date = calendar.date(from: DateComponents(year: year ?? 2000, month: month, day: day))
    guard (1...12).contains(month), (1...31).contains(day), let date,
          calendar.component(.month, from: date) == month, calendar.component(.day, from: date) == day else {
        throw ValidationError("--birthday \(text) is not a day")
    }
    return year.map { DateComponents(year: $0, month: month, day: day) } ?? DateComponents(month: month, day: day)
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

// What append reads (the name for its messages, the values it compares) and writes (the values it adds to).
private let contactAppendKeys: [CNKeyDescriptor] = [
    CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
    CNContactOrganizationNameKey as CNKeyDescriptor,
    CNContactEmailAddressesKey as CNKeyDescriptor,
    CNContactPhoneNumbersKey as CNKeyDescriptor,
    CNContactPostalAddressesKey as CNKeyDescriptor,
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

let contactsNotAsked = "Iris has not been given Contacts access yet; open the Iris menu on the Mac and, under Contacts, choose Read Only, Read & Write or Allow Contacts Access…"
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
    if let refusal = contactsRefusal(status, neverAsk: neverAsk) { throw IrisError.refusal(refusal) }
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
    throw IrisError.refusal(contactsDenied)
}

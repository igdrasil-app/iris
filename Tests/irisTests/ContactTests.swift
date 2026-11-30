import ArgumentParser
import Contacts
import XCTest
@testable import iris

final class ContactTests: XCTestCase {
    func testWhatAQueryMatches() {
        XCTAssertEqual(contactQuery("ann@example.com"), .email("ann@example.com"))
        XCTAssertEqual(contactQuery(" @x "), .email("@x"))
        XCTAssertEqual(contactQuery("+1 (555) 010-2030"), .phone("+1 (555) 010-2030"))
        XCTAssertEqual(contactQuery("555.0102"), .phone("555.0102"))
        XCTAssertEqual(contactQuery("123"), .phone("123"))
        XCTAssertEqual(contactQuery("12"), .name("12"))
        XCTAssertEqual(contactQuery("+-()"), .name("+-()"))
        XCTAssertEqual(contactQuery("Apt 12 3"), .name("Apt 12 3"))
        XCTAssertEqual(contactQuery("٣٤٥"), .name("٣٤٥"))
        XCTAssertEqual(contactQuery("  Ann Lee "), .name("Ann Lee"))
    }

    func testBirthday() {
        XCTAssertEqual(birthdayText(DateComponents(year: 1990, month: 3, day: 4)), "1990-03-04")
        XCTAssertEqual(birthdayText(DateComponents(month: 12, day: 25)), "--12-25")
        XCTAssertEqual(birthdayText(DateComponents(year: NSDateComponentUndefined, month: 2, day: 29)), "--02-29")
        XCTAssertNil(birthdayText(DateComponents(year: 1990, month: 3)))
        XCTAssertNil(birthdayText(DateComponents(year: 1990, day: 3)))
    }


    func testNameFallsBackButIsNeverMissing() {
        let email = [LabeledText(label: nil, value: "a@b.c")]
        let phone = [LabeledText(label: "mobile", value: "555")]
        XCTAssertEqual(contactName(formatted: "Ann Lee", organization: "Acme", emails: email, phones: phone), "Ann Lee")
        XCTAssertEqual(contactName(formatted: nil, organization: "Acme", emails: email, phones: phone), "Acme")
        XCTAssertEqual(contactName(formatted: "", organization: " ", emails: email, phones: phone), "a@b.c")
        XCTAssertEqual(contactName(formatted: nil, organization: "", emails: [], phones: phone), "555")
        XCTAssertEqual(contactName(formatted: nil, organization: "", emails: [], phones: []), "")
    }

    func testOrderIgnoresCaseThenGoesById() {
        func contact(_ id: String, _ name: String) -> ContactSummary {
            ContactSummary(id: id, name: name, givenName: nil, familyName: nil, organization: nil, emails: [], phones: [])
        }
        let sorted = [contact("2", "bob"), contact("3", "Ann"), contact("1", "Bob"), contact("0", "ann")]
            .sorted(by: contactPrecedes)
        XCTAssertEqual(sorted.map(\.id), ["0", "3", "1", "2"])
    }

    func testEveryKeyIsThereNullWhenEmpty() throws {
        let summary = ContactSummary(id: "x", name: "", givenName: nil, familyName: nil, organization: nil,
                                     emails: [LabeledText(label: nil, value: "a@b.c")], phones: [])
        let address = ContactAddress(label: nil, street: nil, city: "Oslo", state: nil, postalCode: nil, country: nil)
        let detail = ContactDetail(summary: summary, jobTitle: nil, nickname: nil, addresses: [address], birthday: nil)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(detail)) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["id", "name", "givenName", "familyName", "organization", "emails", "phones",
                                        "jobTitle", "nickname", "addresses", "birthday"])
        XCTAssertTrue(json["givenName"] is NSNull)
        XCTAssertTrue(json["birthday"] is NSNull)
        XCTAssertEqual((json["phones"] as! [Any]).count, 0)
        let email = (json["emails"] as! [[String: Any]])[0]
        XCTAssertTrue(email["label"] is NSNull)
        let place = (json["addresses"] as! [[String: Any]])[0]
        XCTAssertEqual(Set(place.keys), ["label", "street", "city", "state", "postalCode", "country"])
        XCTAssertTrue(place["street"] is NSNull)
    }

    func testDuplicates() {
        let had = ExistingValues(emails: ["Ann@Example.com"], phones: ["+1 (713) 555-0100"],
                                 addresses: [["1 Main St", "1 Main St, Springfield, US"]])
        func refusal(email: [String] = [], phone: [String] = [], address: [String] = []) -> String? {
            duplicateRefusal("Ann", email: email, phone: phone, address: address, existing: had)
        }
        // An email ignoring case, a phone by its digits, an address by its street or all its parts.
        XCTAssertEqual(refusal(email: [" ann@EXAMPLE.com "]), "Ann already has the email ann@EXAMPLE.com; nothing was written")
        XCTAssertEqual(refusal(phone: ["+1 713 555 0100"]), "Ann already has the phone number +1 713 555 0100; nothing was written")
        XCTAssertEqual(refusal(phone: ["713 555 0100"]), "Ann already has the phone number 713 555 0100; nothing was written")
        XCTAssertEqual(refusal(address: ["1 main st"])?.hasPrefix("Ann already has the address 1 main st"), true)
        XCTAssertNotNil(refusal(address: ["1 Main St, Springfield, US"]))
        // Given twice is refused too, as two of the same would be saved.
        XCTAssertEqual(refusal(email: ["b@c.d", "B@c.d"]), "the email B@c.d is given twice; nothing was written")
        XCTAssertNotNil(refusal(phone: ["555 0101", "5550101"]))
        // New values pass: other digits, a new address, and an email that only shares a part.
        XCTAssertNil(refusal(email: ["ann@example.org", "nn@example.com"], phone: ["713 555 0199"], address: ["2 Main St"]))
        XCTAssertNil(duplicateRefusal("x", email: ["a@b.c"], phone: ["1"], address: ["x"], existing: ExistingValues()))
    }

    /// Linked, whatever the ids: the contact as Contacts shows it has a value its one card does not.
    func testLinkedByValues() {
        let card = CardValues(emails: ["Ann@x.com"], phones: ["+1 555 0100"], addresses: ["1 Main St\n\n\n\n"])
        XCTAssertFalse(showsMore(card, than: card))
        XCTAssertFalse(showsMore(CardValues(emails: ["ann@X.com"]), than: card))
        XCTAssertFalse(showsMore(CardValues(), than: CardValues()))
        XCTAssertTrue(showsMore(CardValues(emails: ["Ann@x.com", "ann@work.com"]), than: card))
        XCTAssertTrue(showsMore(CardValues(phones: ["+1 555 0101"]), than: card))
        XCTAssertTrue(showsMore(CardValues(addresses: ["2 Main St\n\n\n\n"]), than: card))
    }

    func testSamePhone() {
        XCTAssertTrue(samePhone("+1 (713) 555-0100", "713 555 0100"))
        XCTAssertTrue(samePhone("713 555 0100", "+1 (713) 555-0100"))
        // A trunk prefix in place of the country code: the last 9 digits.
        XCTAssertTrue(samePhone("020 7946 0958", "+44 20 7946 0958"))
        XCTAssertTrue(samePhone("8 701 234 5678", "+7 701 234 5678"))
        // Fewer than 9 digits on either side: only equal digits match.
        XCTAssertFalse(samePhone("555-0100", "+1 713 555 0100"))
        XCTAssertFalse(samePhone("555 0139", "+1 555 0139"))
        XCTAssertTrue(samePhone("555 0139", "5550139"))
        XCTAssertTrue(samePhone("123", "1-2-3"))
        XCTAssertFalse(samePhone("+1 713 555 0100", "+1 713 555 0101"))
        // Codex: the same last 9 digits are not the same number.
        XCTAssertFalse(samePhone("+1 213 555 0100", "+1 713 555 0100"))
        XCTAssertFalse(samePhone("213 555 0100", "+1 713 555 0100"))
        XCTAssertFalse(samePhone("abc", "def"))
    }

    /// Linked, found directly: another card by the person's name unifies to the same person.
    func testLinkedThroughCards() {
        XCTAssertFalse(linkedThroughCards(requested: "p", person: "p", cards: []))
        XCTAssertFalse(linkedThroughCards(requested: "p", person: "p", cards: [("p", "p")]))
        XCTAssertFalse(linkedThroughCards(requested: "p", person: "p", cards: [("q", "q")]))  // a namesake, not linked
        XCTAssertTrue(linkedThroughCards(requested: "u", person: "u", cards: [("c1", "u"), ("c2", "u")]))
        XCTAssertTrue(linkedThroughCards(requested: "c1", person: "u", cards: [("c1", "u"), ("c2", "u")]))
    }

    func testLinkedPersonFailsClosed() {
        XCTAssertFalse(isLinkedPerson(requested: "a", unified: "a", containers: 1, cards: 1))
        // A linked person's own id: no container, two cards. One card's id: it unifies to another id.
        XCTAssertTrue(isLinkedPerson(requested: "a", unified: "a", containers: 0, cards: 2))
        XCTAssertTrue(isLinkedPerson(requested: "a", unified: "u", containers: 1, cards: 1))
        XCTAssertTrue(isLinkedPerson(requested: "a", unified: "a", containers: 1, cards: 2))
        XCTAssertTrue(isLinkedPerson(requested: "a", unified: "a", containers: 2, cards: 1))
        XCTAssertTrue(isLinkedPerson(requested: "a", unified: "a", containers: 1, cards: 0))
    }

    func testSaveFailure() {
        let note = NSError(domain: NSCocoaErrorDomain, code: 134092, userInfo: [NSLocalizedDescriptionKey: "faulting"])
        let noteMessage = "Ann has a note, which Iris cannot read, so Contacts does not let Iris change it; nothing "
            + "was written — add it in Contacts on the Mac"
        XCTAssertEqual(saveFailure(note, name: "Ann", id: "C1").description, noteMessage)
        // Wrapped by Contacts, the same.
        let wrapped = NSError(domain: CNErrorDomain, code: 500, userInfo: [NSUnderlyingErrorKey: note])
        XCTAssertEqual(saveFailure(wrapped, name: "Ann", id: "C1").description, noteMessage)
        // Anything else came once the save was sent: an outcome not known, the number only, never Contacts' own text,
        // and what to check before repeating; never that nothing was written.
        let other = NSError(domain: NSCocoaErrorDomain, code: 4097, userInfo: [NSLocalizedDescriptionKey: "try again later"])
        XCTAssertEqual(saveFailure(other, name: "Ann", id: "C1").description,
                       "Contacts answered error 4097 to saving the change to Ann; whether it was saved is not known: "
                       + "check with `iris contacts show C1` before adding the values again")
        XCTAssertEqual(saveFailure(other, name: nil, id: nil).description,
                       "Contacts answered error 4097 to saving the new contact; whether it was added is not known: "
                       + "check with `iris contacts search` before adding it again")
        // A request Contacts rejects as made wrote nothing; an error it may give once writing, such as a
        // communication or data access error, is not known.
        for code in [CNError.Code.recordNotWritable, .validationTypeMismatch, .policyViolation, .recordDoesNotExist] {
            XCTAssertEqual(saveFailure(NSError(domain: CNErrorDomain, code: code.rawValue), name: "Ann", id: "C1").description,
                           "Contacts refused saving the change to Ann (error \(code.rawValue)); nothing was written")
        }
        for code in [CNError.Code.communicationError, .dataAccessError] {
            XCTAssertTrue(saveFailure(NSError(domain: CNErrorDomain, code: code.rawValue), name: nil, id: nil).description.contains("not known"))
        }
        // The same number in another domain is no rejection.
        XCTAssertTrue(saveFailure(NSError(domain: NSCocoaErrorDomain, code: CNError.Code.policyViolation.rawValue), name: nil, id: nil).description
            .contains("not known"))
        for error in [other, NSError(domain: NSCocoaErrorDomain, code: 134091), note] {
            let message = saveFailure(error, name: nil, id: nil).description
            XCTAssertFalse(message.contains("nothing was written") || message.contains("try again"), message)
        }
    }

    /// Once saved, a failed read names the contact and never invites saving it again.
    func testReadBackAfterTheSave() throws {
        for added in [true, false] {
            XCTAssertThrowsError(try contactReadBack("C1", added: added) { _ in throw IrisError("Contacts did not return the fields asked for; try again") }) { error in
                let message = "\(error)"
                XCTAssertTrue(message.contains("C1"), message)
                XCTAssertTrue(message.contains("again: check with `iris contacts show C1` first"), message)
                XCTAssertFalse(message.contains("try again"), message)
            }
        }
        // Printing it is inside too: a failure there gets the same words.
        var printed: [String] = []
        XCTAssertNoThrow(try contactReadBack("C1", added: true) { printed.append($0) })
        XCTAssertEqual(printed, ["C1"])
    }

    func testBirthdayIn() throws {
        XCTAssertEqual(try birthdayComponents("1990-03-04"), DateComponents(year: 1990, month: 3, day: 4))
        XCTAssertEqual(try birthdayComponents("--12-25"), DateComponents(month: 12, day: 25))
        XCTAssertEqual(try birthdayComponents("--02-29"), DateComponents(month: 2, day: 29))
        XCTAssertEqual(try birthdayComponents("2024-02-29"), DateComponents(year: 2024, month: 2, day: 29))
        // ASCII digits only: fullwidth and Arabic-Indic digits are refused, and so is year 0.
        for text in ["2023-02-29", "--02-30", "1990-13-01", "1990-00-10", "1990-1-4", "03-04", "-03-04", "--3-4", "1990-03-04T00:00", "",
                     "１９９０-０３-０４", "--０３-０４", "١٩٩٠-٠٣-٠٤", "--٠٣-٠٤", "0000-03-04", "0000-02-29"] {
            XCTAssertThrowsError(try birthdayComponents(text), text)
        }
        // What show prints reads back the same.
        for text in ["1990-03-04", "--12-25"] {
            XCTAssertEqual(birthdayText(try birthdayComponents(text)), text)
        }
    }

    /// Blank, missing or digit-less values are usage errors (exit 64), before Contacts is asked anything.
    func testWriteUsage() throws {
        for arguments in [[], ["--given", " "], ["--family", ""], ["--organization", "\n"], ["--given", "A", "--email", " "],
                          ["--given", "A", "--phone", "abc"], ["--given", "A", "--birthday", "1990-02-30"],
                          // One line each, and no value given twice.
                          ["--given", "A\nB"], ["--given", "A", "--family", "B\r"], ["--organization", "Acme\u{2028}Inc"],
                          ["--given", "A", "--address", "1 Main St\nSpringfield"],
                          ["--given", "A", "--email", "a@b.c", "--email", "A@B.C"],
                          ["--given", "A", "--phone", "+1 713 555 0100", "--phone", "713-555-0100"],
                          ["--given", "A", "--email", "a@b\r.c"], ["--given", "A", "--phone", "1\n2"]] {
            XCTAssertThrowsError(try ContactAdd.parse(arguments), "\(arguments)") { error in
                XCTAssertEqual(ContactAdd.exitCode(for: error).rawValue, 64, "\(arguments)")
            }
        }
        XCTAssertEqual(try ContactAdd.parse(["--organization", "Acme", "--birthday=--03-04"]).birthday, "--03-04")
        for arguments in [["C1"], ["C1", "--address", " "], ["C1", "--phone", "-"], ["C1", "--email", "a@b.c\n"],
                          ["C1", "--phone", "555\n0100"], ["C1", "--email", "a@b.c", "--email", "A@b.c"],
                          ["C1", "--phone", "020 7946 0958", "--phone", "+44 20 7946 0958"], ["C1", "--address", "x", "--address", "X"]] {
            XCTAssertThrowsError(try ContactAppend.parse(arguments), "\(arguments)") { error in
                XCTAssertEqual(ContactAppend.exitCode(for: error).rawValue, 64, "\(arguments)")
            }
        }
        XCTAssertEqual(try ContactAppend.parse(["C1", "--email", "a@b.c", "--email", "d@e.f"]).email, ["a@b.c", "d@e.f"])
    }
}

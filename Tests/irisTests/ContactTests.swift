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

    func testAQueryMustSaySomethingAndTheLimitBeInRange() {
        for arguments in [[""], ["   "], ["\n"], ["ann", "--limit", "0"], ["ann", "--limit", "201"], []] {
            XCTAssertThrowsError(try ContactSearch.parse(arguments), "\(arguments)") { error in
                XCTAssertEqual(ContactSearch.exitCode(for: error), .validationFailure, "\(arguments)")
            }
        }
        XCTAssertEqual(try ContactSearch.parse(["ann"]).limit, 25)
        XCTAssertEqual(try ContactSearch.parse(["ann", "--limit", "200"]).limit, 200)
    }

    func testBirthday() {
        XCTAssertEqual(birthdayText(DateComponents(year: 1990, month: 3, day: 4)), "1990-03-04")
        XCTAssertEqual(birthdayText(DateComponents(month: 12, day: 25)), "--12-25")
        XCTAssertEqual(birthdayText(DateComponents(year: NSDateComponentUndefined, month: 2, day: 29)), "--02-29")
        XCTAssertNil(birthdayText(DateComponents(year: 1990, month: 3)))
        XCTAssertNil(birthdayText(DateComponents(year: 1990, day: 3)))
    }

    func testLabels() {
        XCTAssertNil(labelWord(nil))
        XCTAssertNil(labelWord(""))
        XCTAssertEqual(labelWord("Gym"), "gym")
        XCTAssertEqual(labelWord(CNLabelHome), CNLabeledValue<NSString>.localizedString(forLabel: CNLabelHome).lowercased())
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
}

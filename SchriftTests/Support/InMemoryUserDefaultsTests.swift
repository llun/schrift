import XCTest

final class InMemoryUserDefaultsTests: XCTestCase {
    /// Every accessor the app uses lands in memory, so nothing depends on cfprefsd.
    func testTypedAccessorsStayInMemory() throws {
        let defaults = InMemoryUserDefaults()
        let url = try XCTUnwrap(URL(string: "https://docs.example.org"))
        defaults.set(Data([1, 2]), forKey: "data")
        defaults.set("text", forKey: "string")
        defaults.set(true, forKey: "bool")
        defaults.set(7, forKey: "int")
        defaults.set(url, forKey: "url")
        defaults.set(["a"], forKey: "array")

        XCTAssertEqual(defaults.data(forKey: "data"), Data([1, 2]))
        XCTAssertEqual(defaults.string(forKey: "string"), "text")
        XCTAssertTrue(defaults.bool(forKey: "bool"))
        XCTAssertEqual(defaults.integer(forKey: "int"), 7)
        XCTAssertEqual(defaults.url(forKey: "url"), url)
        XCTAssertEqual(defaults.stringArray(forKey: "array"), ["a"])
        XCTAssertEqual(
            Set(defaults.dictionaryRepresentation().keys), ["data", "string", "bool", "int", "url", "array"])

        defaults.removeObject(forKey: "data")
        XCTAssertNil(defaults.data(forKey: "data"))
        defaults.removePersistentDomain(forName: "ignored")
        XCTAssertTrue(defaults.dictionaryRepresentation().isEmpty)
        XCTAssertNil(defaults.string(forKey: "string"))
    }
}

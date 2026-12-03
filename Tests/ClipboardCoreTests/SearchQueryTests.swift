import Testing
@testable import ClipboardCore

/// What the search field asks for: `app:` terms name the apps the items were copied from, the rest is the text.
struct SearchQueryTests {
    @Test func withoutAppTermsTheWholeQueryIsTheTextAsTyped() {
        // Two spaces in a row are part of what is looked for, as they were before app terms existed.
        let query = SearchQuery("  hello  world ")

        #expect(query.appNames.isEmpty)
        #expect(query.text == "hello  world")
    }

    @Test(arguments: [
        ("app:safari", ["safari"], ""),
        ("app:safari factura", ["safari"], "factura"),
        ("factura app:safari", ["safari"], "factura"),
        ("factura app:safari abril", ["safari"], "factura abril"),
        ("App:Safari", ["Safari"], ""),
        ("app:\"visual studio\" main", ["visual studio"], "main"),
        ("app:\"google chr", ["google chr"], ""),
        ("app:safari app:notes", ["safari", "notes"], ""),
    ])
    func appTermsAreTakenOutOfTheText(raw: String, appNames: [String], text: String) {
        let query = SearchQuery(raw)

        #expect(query.appNames == appNames)
        #expect(query.text == text)
    }

    @Test func aBareAppPrefixFiltersNothingYet() {
        // While the name is still to be typed, the cards stay as they were.
        let query = SearchQuery("app:")

        #expect(query.appNames.isEmpty)
        #expect(query.text.isEmpty)
    }

    @Test func appInsideAWordIsText() {
        let query = SearchQuery("whatsapp:hola")

        #expect(query.appNames.isEmpty)
        #expect(query.text == "whatsapp:hola")
    }
}

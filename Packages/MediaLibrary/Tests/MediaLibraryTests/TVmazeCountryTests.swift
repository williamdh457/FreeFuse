import Testing
@testable import MediaLibrary

@Suite struct TVmazeCountryTests {
    @Test func splitsCountryQualifiers() {
        #expect(TVmaze.splitCountry("Shameless (US)").title == "Shameless")
        #expect(TVmaze.splitCountry("Shameless (US)").country == "US")
        #expect(TVmaze.splitCountry("The Office UK").country == "GB")
        #expect(TVmaze.splitCountry("Black Mirror").country == nil)
        #expect(TVmaze.splitCountry("Black Mirror").title == "Black Mirror")
    }
}

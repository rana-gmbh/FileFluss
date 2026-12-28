import Testing
@testable import FileFluss
import FileFlussCore

@Suite("Services of the Add Cloud Account window")
struct ProviderCatalogTests {

    @Test("Every service is in exactly one section")
    func everyServiceIsListedOnce() {
        let listed = ProviderSection.allCases.flatMap(\.providers)
        #expect(listed.count == CloudProviderType.allCases.count)
        #expect(Set(listed) == Set(CloudProviderType.allCases))
    }

    /// The cards of these sections have room for a sentence, and would look
    /// empty without it.
    @Test("Every service on a card says what it is", arguments: [ProviderSection.nas, .protocols, .codeAndDevices])
    func cardsHaveSummaries(section: ProviderSection) {
        for provider in section.providers {
            #expect(provider.summary?.isEmpty == false, "\(provider.displayName)")
        }
    }

    @Test("The search looks at the names of all sections, whatever their case")
    func searchByName() {
        #expect(CloudProviderType.matching("  DROPBOX ") == [.dropbox])
        #expect(CloudProviderType.matching("synology") == [.synologyC2, .synologyDrive])
    }

    /// Names that are the same in every language's summary.
    @Test("The search finds a service by what it says about itself")
    func searchBySummary() {
        #expect(CloudProviderType.matching("wasabi") == [.s3Compatible])
        #expect(CloudProviderType.matching("QTS").contains(.qnap))
    }

    @Test("A search for nothing, or for something unknown, finds nothing", arguments: ["", "  ", "no such service"])
    func searchWithoutResult(text: String) {
        #expect(CloudProviderType.matching(text).isEmpty)
    }

    @Test("A label's remark is what it says in brackets", arguments: [
        ("Password", "Password", nil),
        ("Server URL (e.g. https://cloud.example.com)", "Server URL", "e.g. https://cloud.example.com"),
        ("服务器地址（例如 192.168.1.5）", "服务器地址", "例如 192.168.1.5"),
        ("(optional)", "(optional)", nil),
        ("Key ()", "Key ()", nil),
        ("Port (21) or none", "Port (21) or none", nil),
        ("", "", nil),
    ] as [(String, String, String?)])
    func remarkedLabel(text: String, name: String, remark: String?) {
        let label = RemarkedLabel(text)
        #expect(label.name == name)
        #expect(label.remark == remark)
    }
}

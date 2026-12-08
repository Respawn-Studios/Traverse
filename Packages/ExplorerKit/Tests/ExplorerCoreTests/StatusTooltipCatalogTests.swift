import ExplorerCore
import Testing

@Suite("StatusTooltipCatalogTests")
struct StatusTooltipCatalogTests {
    @Test func plainStatusReturnsNilWithoutExplicitTooltip() {
        #expect(StatusTooltipCatalog.tooltip(for: "12 items") == nil)
        #expect(StatusTooltipCatalog.tooltip(for: "3 mounted volumes") == nil)
        #expect(StatusTooltipCatalog.tooltip(for: "") == nil)
    }

    @Test func explainsPartialListingAndReadOnlyTerms() {
        let partial = StatusTooltipCatalog.tooltip(for: "5 items · Partial listing")
        #expect(partial?.contains("Partial listing:") == true)
        #expect(partial?.contains("Next Page or Refresh") == true)

        let archive = StatusTooltipCatalog.tooltip(for: "ZIP · Read-only")
        #expect(archive?.contains("Read-only:") == true)

        let echo = StatusTooltipCatalog.tooltip(for: "Page 2 · Partial search", explicit: "Page 2 · Partial search")
        #expect(echo?.contains("Partial search:") == true)
    }

    @Test func preservesDistinctExplicitTooltipVerbatim() {
        let custom = "Search: *.swift\nScope: This folder\nLimit reached"
        #expect(StatusTooltipCatalog.tooltip(for: "Stopped; partial results", explicit: custom) == custom)
    }
}

import ExplorerCore
import Testing

@Suite("CloudStorageQuota")
struct CloudStorageQuotaTests {
    @Test func computesFractionAndAvailableFromUsedAndTotal() {
        let quota = CloudStorageQuota(usedBytes: 250_000_000, totalBytes: 1_000_000_000)
        #expect(quota != nil)
        #expect(quota?.usedBytes == 250_000_000)
        #expect(quota?.totalBytes == 1_000_000_000)
        #expect(quota?.availableBytes == 750_000_000)
        #expect(quota?.usageFraction == 0.25)
        #expect(quota?.isLowSpace == false)
        #expect(quota?.formattedSummary.contains("of") == true)
        #expect(quota?.formattedSummary.contains("used") == true)
    }

    @Test func derivesTotalFromUsedAndAvailable() {
        let quota = CloudStorageQuota(usedBytes: 950, totalBytes: nil, availableBytes: 50)
        #expect(quota?.totalBytes == 1_000)
        #expect(quota?.usageFraction == 0.95)
        #expect(quota?.isLowSpace == true)
    }

    @Test func clampsNegativeInputsAndRejectsEmpty() {
        #expect(CloudStorageQuota(usedBytes: nil, totalBytes: nil, availableBytes: nil) == nil)
        #expect(CloudStorageQuota(usedBytes: nil, totalBytes: 0, availableBytes: 100) == nil)

        let usedOnly = CloudStorageQuota(usedBytes: -10, totalBytes: nil, availableBytes: nil)
        #expect(usedOnly?.usedBytes == 0)
        #expect(usedOnly?.totalBytes == nil)
        #expect(usedOnly?.usageFraction == nil)
        #expect(usedOnly?.isLowSpace == false)
        #expect(usedOnly?.formattedSummary.hasSuffix("used") == true)
    }

    @Test func derivesUsedFromTotalAndAvailable() {
        let quota = CloudStorageQuota(usedBytes: nil, totalBytes: 10_000, availableBytes: 1_000)
        #expect(quota?.usedBytes == 9_000)
        #expect(quota?.usageFraction == 0.90)
        #expect(quota?.isLowSpace == true)
    }

    @Test func handlesOverflowGracefully() {
        let quota = CloudStorageQuota(usedBytes: Int64.max - 10, totalBytes: nil, availableBytes: 100)
        #expect(quota != nil)
        #expect(quota?.totalBytes == nil)
        #expect(quota?.availableBytes == 100)
        #expect(quota?.formattedSummary.contains("free") == true)
    }
}

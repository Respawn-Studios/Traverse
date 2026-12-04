@_spi(ApplicationOwnership)
public enum CloudFileTrashOutcome: Sendable, Equatable {
    case moved(localRecordRetained: Bool)
    case changed
    case needsReview
    case stoppedWithLocalRecord
}

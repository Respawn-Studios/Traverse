/// Bounded follow-up for a selected file or a submitted download request.
enum CloudAvailabilityTiming {
    static let rechecks: [Duration] = [.zero, .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
}

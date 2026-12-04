import Foundation

@_spi(ApplicationOwnership)
public struct CloudUploadGroupReport: Sendable {
    public static let maximumFiles = 8
    public static let maximumFileBytes = 4 << 20

    public enum Stop: Sendable {
        case cancelled
        case refused(name: String, reason: String)
        case unconfirmed(name: String)
        case localRecord(name: String)
        case savedUnderDifferentName(requested: String, actual: String, localRecordRetained: Bool)
    }

    public let verified: Int
    public let total: Int
    public let stop: Stop?
}

enum CloudUploadGroup {
    struct File<Source: Sendable>: Sendable {
        let name: String
        let bytes: Int
        let source: Source
    }

    enum Outcome: Sendable {
        case verified, verifiedWithRecord, unconfirmed, stoppedWithRecord
        case verifiedUnderDifferentName(actual: String, localRecordRetained: Bool)
    }

    static func valid<Source>(_ files: [File<Source>], minimum: Int = 2, acceptsName: (String) -> Bool,
                              matches: (String, String) -> Bool) -> Bool {
        guard files.count >= minimum, files.count <= CloudUploadGroupReport.maximumFiles,
              files.allSatisfy({ (0...CloudUploadGroupReport.maximumFileBytes).contains($0.bytes) && acceptsName($0.name) }) else { return false }
        for index in files.indices where files[..<index].contains(where: { matches(files[index].name, $0.name) }) {
            return false
        }
        return true
    }

    static func perform<Source>(_ files: [File<Source>], checkingSlot: (File<Source>) async throws -> Void,
                                reporting: @MainActor @Sendable (Int, Int) -> Void,
                                writing: (File<Source>) async throws -> Outcome,
                                message: (Error) -> String) async -> CloudUploadGroupReport {
        var verified = 0
        func finish(_ stop: CloudUploadGroupReport.Stop? = nil) -> CloudUploadGroupReport {
            .init(verified: verified, total: files.count, stop: stop)
        }
        func refusal(_ error: Error, name: String) -> CloudUploadGroupReport {
            if Task.isCancelled || error is CancellationError { return finish(.cancelled) }
            return finish(.refused(name: name, reason: message(error)))
        }
        for file in files {
            do {
                try Task.checkCancellation()
                try await checkingSlot(file)
            } catch { return refusal(error, name: file.name) }
        }
        for file in files {
            do {
                try Task.checkCancellation()
                await reporting(verified, files.count)
                try Task.checkCancellation()
                let result = try await writing(file)
                switch result {
                case .verified: verified += 1
                case .verifiedWithRecord:
                    verified += 1
                    return finish(.localRecord(name: file.name))
                case .verifiedUnderDifferentName(let actual, let retained):
                    verified += 1
                    return finish(.savedUnderDifferentName(requested: file.name, actual: actual, localRecordRetained: retained))
                case .unconfirmed: return finish(.unconfirmed(name: file.name))
                case .stoppedWithRecord: return finish(.localRecord(name: file.name))
                }
            } catch { return refusal(error, name: file.name) }
        }
        return finish()
    }
}

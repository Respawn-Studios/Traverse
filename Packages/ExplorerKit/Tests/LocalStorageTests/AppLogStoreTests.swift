import Foundation
import LocalStorage
import Testing

@Suite("AppLogStore")
struct AppLogStoreTests {
    private func makeTempDir() throws -> URL {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let dir = package.appendingPathComponent(".build/app-log-tests/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Persists daily JSONL records and reloads across store restarts (post-crash recovery)")
    func persistsAndReloadsAcrossRestarts() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sessionA = UUID()
        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = t1.addingTimeInterval(2)

        let writer = AppLogStore(directory: dir, retentionDays: 3, enabled: true)
        await writer.record(AppLogRecord(
            timestamp: t1,
            sessionID: sessionA,
            level: .info,
            category: .navigation,
            event: "nav.open",
            sourceFunction: "navigate(to:)",
            sourceFile: "BrowserNavigation.swift",
            message: "Opened folder"
        ))
        await writer.record(AppLogRecord(
            timestamp: t2,
            sessionID: sessionA,
            level: .error,
            category: .splitPane,
            event: "split.resize",
            sourceFunction: "splitViewDidResizeSubviews",
            sourceFile: "BrowserWorkspaceController.swift",
            message: "Divider moved"
        ))
        await writer.flush()

        // Simulate a fresh launch after a crash.
        let reader = AppLogStore(directory: dir, retentionDays: 3, enabled: true)
        let entries = await reader.recentEntries(limit: 10)
        #expect(entries.count == 2)
        #expect(entries.first?.event == "split.resize")
        #expect(entries.last?.event == "nav.open")

        let breadcrumbs = await reader.recentBreadcrumbsForCrash(before: t2, limit: 10, maxBytes: 3_500, privacy: .strict)
        #expect(breadcrumbs.contains("nav.open"))
        #expect(breadcrumbs.contains("split.resize"))
        #expect(breadcrumbs.contains("splitViewDidResizeSubviews"))
    }

    @Test("Redacts username, home path, email, IP, URL host, secrets, and strict item names")
    func redactorModes() {
        let redactor = AppLogRedactor(
            username: "manvi",
            fullUserName: "Manvi Quadri",
            homeDirectoryPath: "/Users/manvi"
        )
        let record = AppLogRecord(
            sessionID: UUID(),
            level: .warning,
            category: .cloud,
            event: "cloud.transfer",
            sourceFunction: "upload()",
            sourceFile: "Cloud.swift",
            message: "Failed /Users/manvi/Documents/Taxes2026.pdf to https://api.secret-host.example/v1/upload from 192.168.1.42 for manvi@example.com by Manvi Quadri",
            metadata: [
                "path": "/Users/manvi/Desktop/PrivateReport.docx",
                "access_token": "ghp_super_secret_token"
            ]
        )

        let strict = redactor.redact(record, mode: .strict)
        #expect(!strict.message.contains("manvi"))
        #expect(!strict.message.contains("Manvi Quadri"))
        #expect(!strict.message.contains("Taxes2026.pdf"))
        #expect(!strict.message.contains("secret-host.example"))
        #expect(!strict.message.contains("192.168.1.42"))
        #expect(!strict.message.contains("manvi@example.com"))
        #expect(strict.metadata["access_token"] == "<redacted>")
        #expect(strict.metadata["path"] == "/Users/<user>/Desktop/<item>")

        let balanced = redactor.redact(record, mode: .balanced)
        #expect(!balanced.message.contains("manvi"))
        #expect(balanced.message.contains("Taxes2026.pdf"))
        #expect(balanced.metadata["access_token"] == "<redacted>")

        let off = redactor.redact(record, mode: .none)
        #expect(off.message == record.message)
    }

    @Test("Sweeps expired daily files and enforces rolling byte cap")
    func sweepsExpiredAndEnforcesSizeCap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let oldDate = now.addingTimeInterval(-5 * 86_400) // 5 days old
        let freshDate = now.addingTimeInterval(-1 * 86_400) // 1 day old

        let store = AppLogStore(directory: dir, retentionDays: 3, maxTotalBytes: 64 * 1024, enabled: true)
        await store.record(AppLogRecord(
            timestamp: oldDate,
            sessionID: UUID(),
            level: .warning,
            category: .lifecycle,
            event: "old.event",
            sourceFunction: "old()",
            sourceFile: "Old.swift",
            message: "Should expire"
        ))
        await store.record(AppLogRecord(
            timestamp: freshDate,
            sessionID: UUID(),
            level: .warning,
            category: .lifecycle,
            event: "fresh.event",
            sourceFunction: "fresh()",
            sourceFile: "Fresh.swift",
            message: "Should remain"
        ))
        await store.flush()

        let sweep = await store.sweepExpired(now: now)
        #expect(sweep.removedFiles == 1)
        #expect(sweep.reclaimedBytes > 0)

        let reloaded = AppLogStore(directory: dir, retentionDays: 3, enabled: true)
        let remaining = await reloaded.recentEntries(limit: 20)
        #expect(remaining.count == 1)
        #expect(remaining.first?.event == "fresh.event")
    }

    @Test("Opt-out suppresses recording and breadcrumbs respect timestamp and byte limits")
    func optOutAndBreadcrumbBounds() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let disabled = AppLogStore(directory: dir, enabled: false)
        await disabled.record(AppLogRecord(
            sessionID: UUID(),
            level: .error,
            category: .ui,
            event: "ignored.event",
            sourceFunction: "f()",
            sourceFile: "F.swift",
            message: "Should not record"
        ))
        await disabled.flush()
        #expect(await disabled.recentEntries(limit: 10).isEmpty)

        let active = AppLogStore(directory: dir, enabled: true)
        let base = Date(timeIntervalSince1970: 1_765_100_000)
        for i in 0..<50 {
            await active.record(AppLogRecord(
                timestamp: base.addingTimeInterval(Double(i)),
                sessionID: UUID(),
                level: .info,
                category: .ui,
                event: "step.\(i)",
                sourceFunction: "stepFunc()",
                sourceFile: "Step.swift",
                message: String(repeating: "x", count: 80)
            ))
        }
        await active.flush()

        let bounded = await active.recentBreadcrumbsForCrash(
            before: base.addingTimeInterval(20),
            limit: 40,
            maxBytes: 1_000,
            privacy: .strict
        )
        #expect(bounded.utf8.count <= 1_000)
        #expect(!bounded.contains("step.49"))
        #expect(bounded.contains("step.20"))
    }
}

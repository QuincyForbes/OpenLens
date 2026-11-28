import Foundation
import Testing
@testable import OpenLens

@MainActor
struct StabilityRegressionTests {
    @Test func deferredPermissionStaysDeferredButNewRequestCanOpen() {
        let chat = ChatClient(demoMode: true)
        chat.pendingPermission = OCPermissionRequest(id: "per_first", sessionID: "ses_1", action: "shell")
        chat.showPermissionAlert = true
        chat.showPermissionAlert = false
        #expect(!chat.shouldPresentPermission("per_first"))
        #expect(chat.shouldPresentPermission("per_second"))
    }

    @Test func samePartCountDoesNotHideToolCompletion() {
        let running = OCPart(id: "part", sessionID: "ses", messageID: "msg", type: .tool,
                             state: OCToolState(status: .running))
        let completed = OCPart(id: "part", sessionID: "ses", messageID: "msg", type: .tool,
                               state: OCToolState(status: .completed, output: "Finished"))
        #expect(!ChatClient.sameParts([running], [completed]))
        #expect(ChatClient.sameParts([completed], [completed]))
    }

    @Test func streamingTextProjectionTracksPipePresenceForFastPath() {
        let projection = ChatMessage.StreamingTextProjection(id: "part_1")
        #expect(!projection.mayContainTable)

        projection.append("Hello world without any pipe characters")
        #expect(!projection.mayContainTable)

        projection.append("\n| A | B |\n|---|---|\n| 1 | 2 |")
        #expect(projection.mayContainTable)

        projection.clear()
        #expect(!projection.mayContainTable)
    }

    @Test func tableAwareTextParserCachesPreparedTablesOffMainThread() async {
        let sample = """
        Summary
        | Column A | Column B |
        | --- | ---: |
        | alpha | 42 |
        """ + "\n" + String(repeating: "Trailing prose for cache testing. ", count: 40)

        let prepared: TableAwareTextParser.Prepared = await withCheckedContinuation { continuation in
            TableAwareTextParser.prepare(sample) { parsed in
                continuation.resume(returning: parsed)
            }
        }
        #expect(prepared.hasTables)
        let cached = TableAwareTextParser.cachedPrepared(for: sample)
        #expect(cached?.cacheKey == prepared.cacheKey)
        #expect(cached?.hasTables == true)
    }

    @Test func deferredMarkdownFastPathSkipsUncachedLinksTablesAndLargeTexts() async {
        let plainTiny = "Short plain sentence."
        #expect(MarkdownContentView.cachedOrTinyPlainPrepared(for: plainTiny) != nil)

        let linkText = "Check https://example.com/unique-\(UUID().uuidString) for details"
        #expect(MarkdownContentView.cachedOrTinyPlainPrepared(for: linkText) == nil)

        let tableText = "| A | B |\n|---|---|\n| 1 | \(UUID().uuidString) |"
        #expect(MarkdownContentView.cachedOrTinyPlainPrepared(for: tableText) == nil)

        let prepared: MarkdownContentView.Prepared = await withCheckedContinuation { continuation in
            MarkdownContentView.prepare(tableText) { result in
                continuation.resume(returning: result)
            }
        }
        #expect(MarkdownContentView.cachedOrTinyPlainPrepared(for: tableText)?.blocks.count == prepared.blocks.count)
    }

    @Test func sessionCacheStoreLoadsDiskTranscriptsAsynchronouslyWithoutBlockingMemoryLookup() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLensAsyncCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scope = "http://opencode.local:4096"
        let session = OCSession(
            id: "ses_async_1",
            directory: "/workspace/OpenLens",
            title: "Async cache test",
            time: OCSessionTime(created: 1_000, updated: 2_000)
        )
        let writer = SessionCacheStore(storageDirectory: tempDir, maximumInMemorySessions: 4)
        writer.saveTranscript(
            serverScope: scope,
            session: session,
            messages: [ChatMessage(id: "m1", role: .user, content: "Hello")],
            contextEntries: [],
            entryOrder: ["m1"],
            olderCursor: nil,
            todos: [],
            hiddenTodoCount: 0
        )
        await writer.flushPendingWrites()

        let coldReader = SessionCacheStore(storageDirectory: tempDir, maximumInMemorySessions: 4)
        #expect(coldReader.memoryTranscript(serverScope: scope, sessionID: "ses_async_1") == nil)

        let loaded = try #require(await coldReader.loadTranscriptFromDisk(serverScope: scope, sessionID: "ses_async_1"))
        #expect(loaded.messages.map(\.id) == ["m1"])
        #expect(coldReader.memoryTranscript(serverScope: scope, sessionID: "ses_async_1") != nil)
    }
}

import Foundation
import Observation

struct WorkspaceActivityDay: Hashable, Sendable {
    let date: Date
    let turnCount: Int
}

struct SessionExecutionSnapshot: Sendable {
    let sessions: [OCSession]
    let statuses: [String: OCSessionStatus]
    let failedOutcomeSessionIDs: Set<String>
    var statusRefreshFailed: Bool = false

    init(sessions: [OCSession], statuses: [String: OCSessionStatus], failedOutcomeSessionIDs: Set<String> = []) {
        self.sessions = sessions
        self.statuses = statuses
        self.failedOutcomeSessionIDs = failedOutcomeSessionIDs
    }
}

nonisolated struct SessionLiveActivitySnapshot: Equatable, Sendable {
    var phase: SessionLiveActivityPhase
    var stepCount: Int
    var startedAt: Date
    var lastUpdatedAt: Date

    var statusLabel: String { phase.primaryLabel }
    var iconName: String { phase.iconName }
}

/// Session CRUD and shared, server-confirmed attention markers.
/// No SwiftUI imports, no direct UI mutations.
/// Returns domain models and throws on failure.
@Observable
final class SessionsService {

    private let connection: ConnectionManager
    private let cacheStore: SessionCacheStore?
    private var viewedMarkers: [String: Double] = [:]
    private var viewedClientID: ObjectIdentifier?
    private weak var projectsClient: OpenCodeClient?
    private var catalogProjects: [OCProject] = []
    @ObservationIgnored private var catalogGeneration: UInt = 0
    @ObservationIgnored private var inFlightCatalogTask: Task<[OCSession], Error>?
    @ObservationIgnored private var inFlightCatalogTaskID: UUID?
    @ObservationIgnored private weak var inFlightCatalogClient: OpenCodeClient?
    private var liveStateClientID: ObjectIdentifier?
    private var storedCachedSessions: [OCSession] = []
    private var storedChildSessionsByID: [String: OCSession] = [:]
    private var storedServerStatuses: [String: OCSessionStatus] = [:]
    private var storedLiveActivitiesBySessionID: [String: SessionLiveActivitySnapshot] = [:]
    private var clientObservedActiveSessionIDs: Set<String> = []
    @ObservationIgnored private var hasLoadedCatalogInScope = false
    @ObservationIgnored private var hasHydratedInitialInactiveOutcomesInScope = false
    @ObservationIgnored private var pendingCanonicalRefreshIDs: Set<String> = []
    @ObservationIgnored private var inFlightSessionRefreshIDs: Set<String> = []
    private var pinsByServer: [String: [String]] = UserDefaults.standard.dictionary(forKey: "sessions.pinsByServer") as? [String: [String]] ?? [:]
    @ObservationIgnored private var cachedPinnedScope: String? = "__uninitialized__"
    @ObservationIgnored private var cachedPinnedSet: Set<String> = []

    var cachedSessions: [OCSession] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else { return [] }
        return storedCachedSessions
    }

    var cachedChildSessions: [OCSession] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else { return [] }
        return storedChildSessionsByID.values.sorted {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }
    }

    var liveActivitiesBySessionID: [String: SessionLiveActivitySnapshot] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else {
            return ScreenshotFixtures.isEnabled ? ScreenshotFixtures.liveActivities : [:]
        }
        return storedLiveActivitiesBySessionID
    }

    func liveActivity(for sessionID: String) -> SessionLiveActivitySnapshot? {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else {
            return ScreenshotFixtures.isEnabled ? ScreenshotFixtures.liveActivities[sessionID] : nil
        }
        return storedLiveActivitiesBySessionID[sessionID]
    }

    func activeStartDate(for session: OCSession) -> Date? {
        ElapsedDurationFormatter.activeStartDate(
            for: session,
            observedStart: liveActivity(for: session.id)?.startedAt
        )
    }

    func consumeInitialInactiveOutcomeRefreshNeeded() -> Bool {
        guard ensureLiveStateScope() != nil else { return false }
        if hasHydratedInitialInactiveOutcomesInScope {
            return false
        }
        hasHydratedInitialInactiveOutcomesInScope = true
        return true
    }

    func session(withID sessionID: String) -> OCSession? {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else { return nil }
        if let root = storedCachedSessions.first(where: { $0.id == sessionID }) {
            return root
        }
        return storedChildSessionsByID[sessionID]
    }

    func childSessions(forParentID parentID: String) -> [OCSession] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else { return [] }
        return storedChildSessionsByID.values
            .filter { $0.parentID == parentID }
            .sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
    }

    func activeChildCountsByParentID(statuses: [String: OCSessionStatus]? = nil) -> [String: Int] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else { return [:] }
        let resolvedStatuses = statuses ?? effectiveStatuses
        var counts: [String: Int] = [:]
        for (sessionID, status) in resolvedStatuses where SessionListOrganization.isWorking(status) {
            if let child = storedChildSessionsByID[sessionID],
               let parentID = child.parentID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !parentID.isEmpty {
                counts[parentID, default: 0] += 1
            }
        }
        return counts
    }

    func activeSubagentSessions(statuses: [String: OCSessionStatus]? = nil) -> [OCSession] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else { return [] }
        let resolvedStatuses = statuses ?? effectiveStatuses
        return storedChildSessionsByID.values
            .filter { SessionListOrganization.isWorking(resolvedStatuses[$0.id]) }
            .sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
    }

    func resolveSessionForOpening(id sessionID: String) async throws -> OCSession {
        if let cached = session(withID: sessionID) {
            return cached
        }
        let fetched = try await getSession(id: sessionID)
        upsertCachedSession(fetched)
        return fetched
    }

    var effectiveStatuses: [String: OCSessionStatus] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else {
            return ScreenshotFixtures.isEnabled ? ScreenshotFixtures.sessionStatuses : [:]
        }
        var merged = storedServerStatuses
        for activeID in clientObservedActiveSessionIDs {
            if merged[activeID] == nil || merged[activeID]?.type == .idle {
                merged[activeID] = OCSessionStatus(type: .busy, attempt: nil, message: nil, next: nil)
            }
        }
        return merged
    }

    func activeSessionCount(excluding excludedSessionID: String? = nil) -> Int {
        effectiveStatuses.reduce(into: 0) { count, entry in
            guard entry.key != excludedSessionID,
                  SessionListOrganization.isWorking(entry.value) else { return }
            if let excludedSessionID,
               storedChildSessionsByID[entry.key]?.parentID == excludedSessionID {
                return
            }
            count += 1
        }
    }

    /// Active root sessions (including idle roots that currently have running subagents).
    func activeRootSessions(excluding excludedSessionID: String? = nil) -> [OCSession] {
        guard let client = connection.client, liveStateClientID == ObjectIdentifier(client) else {
            if ScreenshotFixtures.isEnabled {
                let statuses = ScreenshotFixtures.sessionStatuses
                return ScreenshotFixtures.sessions.filter { session in
                    session.id != excludedSessionID && SessionListOrganization.isWorking(statuses[session.id])
                }
            }
            return []
        }
        let statuses = effectiveStatuses
        let childCounts = activeChildCountsByParentID(statuses: statuses)
        return storedCachedSessions.filter { session in
            guard session.id != excludedSessionID else { return false }
            return SessionListOrganization.isWorking(statuses[session.id]) || (childCounts[session.id] ?? 0) > 0
        }
    }

    var repositoryProjects: [OCProject] {
        let catalog = connection.client != nil && projectsClient === connection.client ? catalogProjects : []
        return catalog + (connection.currentProject.map { [$0] } ?? [])
    }

    private var pinScope: String? { connection.cacheScopeKey }

    var pinnedSessionIDs: Set<String> {
        let scope = pinScope
        let legacyURLScope = connection.serverURL?.absoluteString
        // Read `pinsByServer` so `@Observable` tracks pin toggles, while caching
        // the constructed `Set` so N rows don't re-hash it N times per render.
        let list = scope.flatMap { pinsByServer[$0] }
            ?? legacyURLScope.flatMap { pinsByServer[$0] }
            ?? []
        if cachedPinnedScope != scope {
            cachedPinnedScope = scope
            cachedPinnedSet = Set(list)
        }
        return cachedPinnedSet
    }

    func togglePin(_ sessionID: String) {
        guard let pinScope else { return }
        let legacyURLScope = connection.serverURL?.absoluteString
        let baseline = pinsByServer[pinScope]
            ?? legacyURLScope.flatMap { pinsByServer[$0] }
            ?? []
        var ids = Set(baseline)
        if !ids.insert(sessionID).inserted { ids.remove(sessionID) }
        cachedPinnedScope = pinScope
        cachedPinnedSet = ids
        pinsByServer[pinScope] = ids.sorted()
        UserDefaults.standard.set(pinsByServer, forKey: "sessions.pinsByServer")
    }

    var confirmedViewedMarkers: [String: Double] {
        guard let client = connection.client, viewedClientID == ObjectIdentifier(client) else { return [:] }
        return viewedMarkers
    }

    func applyingConfirmedViewedMarkers(to sessions: [OCSession]) -> [OCSession] {
        let markers = confirmedViewedMarkers
        return sessions.map { session in
            markers[session.id].map { session.withViewedMarker($0) } ?? session
        }
    }

    private func recordViewedMarker(_ session: OCSession, client: OpenCodeClient) {
        guard connection.client === client, let viewed = session.time.viewed,
              viewed.isFinite, viewed >= 0 else { return }
        let clientID = ObjectIdentifier(client)
        if viewedClientID != clientID {
            viewedMarkers = [:]
            viewedClientID = clientID
        }
        viewedMarkers[session.id] = max(viewedMarkers[session.id] ?? 0, viewed)
    }

    @ObservationIgnored private var diskCatalogHydrationTask: Task<Void, Never>?

    init(connection: ConnectionManager, cacheStore: SessionCacheStore? = nil) {
        self.connection = connection
        self.cacheStore = cacheStore
        connection.onGlobalSessionActivity = { [weak self] event in
            self?.handleGlobalSessionActivity(event)
        }
    }

    /// Hydrates session catalog, child subagents, projects, and viewed markers
    /// from the in-memory cache immediately on Frame 0, and kicks off an off-main-thread
    /// disk read on cache miss so MainActor is never blocked by file I/O.
    @discardableResult
    func hydrateFromLocalCache() -> [OCSession]? {
        let legacyURLScope = connection.serverURL?.absoluteString
        guard let client = ensureLiveStateScope(),
              let cacheStore,
              let scope = connection.cacheScopeKey else {
            return nil
        }

        if let cached = cacheStore.memoryCatalog(serverScope: scope)
            ?? legacyURLScope.flatMap({ cacheStore.memoryCatalog(serverScope: $0) }),
           !cached.rootSessions.isEmpty {
            return applyCachedCatalog(cached, client: client)
        }

        // Cache miss in memory: load from disk asynchronously off-main-thread.
        if diskCatalogHydrationTask == nil {
            let targetClientID = ObjectIdentifier(client)
            diskCatalogHydrationTask = Task { [weak self] in
                defer { self?.diskCatalogHydrationTask = nil }
                let diskCached = await cacheStore.loadCatalogFromDisk(serverScope: scope)
                let resolved: SessionCacheStore.CachedCatalogSnapshot?
                if let diskCached, !diskCached.rootSessions.isEmpty {
                    resolved = diskCached
                } else if let legacyURLScope {
                    resolved = await cacheStore.loadCatalogFromDisk(serverScope: legacyURLScope)
                } else {
                    resolved = nil
                }
                guard let self,
                      let resolved,
                      !resolved.rootSessions.isEmpty,
                      let liveClient = self.connection.client,
                      ObjectIdentifier(liveClient) == targetClientID,
                      self.storedCachedSessions.isEmpty else {
                    return
                }
                _ = self.applyCachedCatalog(resolved, client: liveClient)
            }
        }
        return nil
    }

    @discardableResult
    private func applyCachedCatalog(
        _ cached: SessionCacheStore.CachedCatalogSnapshot,
        client: OpenCodeClient
    ) -> [OCSession] {
        let clientID = ObjectIdentifier(client)
        if viewedClientID != clientID {
            viewedMarkers = [:]
            viewedClientID = clientID
        }
        for (sessionID, marker) in cached.viewedMarkers {
            viewedMarkers[sessionID] = max(viewedMarkers[sessionID] ?? 0, marker)
        }
        if !cached.projects.isEmpty {
            catalogProjects = cached.projects
            projectsClient = client
        }
        if storedCachedSessions.isEmpty {
            storedCachedSessions = applyingConfirmedViewedMarkers(to: visibleSessions(from: cached.rootSessions))
        }
        if storedChildSessionsByID.isEmpty {
            var nextChildren: [String: OCSession] = [:]
            for child in cached.childSessions {
                nextChildren[child.id] = child
            }
            storedChildSessionsByID = nextChildren
        }
        hasLoadedCatalogInScope = true
        return storedCachedSessions
    }

    private func persistCatalogToLocalCache() {
        guard let cacheStore,
              let scope = connection.cacheScopeKey,
              !ScreenshotFixtures.isEnabled else {
            return
        }
        cacheStore.saveCatalog(
            serverScope: scope,
            rootSessions: storedCachedSessions,
            childSessions: Array(storedChildSessionsByID.values),
            projects: catalogProjects,
            viewedMarkers: viewedMarkers
        )
    }

    private func ensureLiveStateScope() -> OpenCodeClient? {
        guard let client = connection.client else { return nil }
        let id = ObjectIdentifier(client)
        if liveStateClientID != id {
            diskCatalogHydrationTask?.cancel()
            diskCatalogHydrationTask = nil
            liveStateClientID = id
            storedCachedSessions = []
            storedChildSessionsByID = [:]
            storedServerStatuses = [:]
            storedLiveActivitiesBySessionID = [:]
            clientObservedActiveSessionIDs = []
            hasLoadedCatalogInScope = false
            hasHydratedInitialInactiveOutcomesInScope = false
            pendingCanonicalRefreshIDs = []
            inFlightSessionRefreshIDs = []
            _ = hydrateFromLocalCache()
        }
        return client
    }

    func consumePendingCanonicalRefreshIDs() -> Set<String> {
        guard ensureLiveStateScope() != nil else { return [] }
        let ids = pendingCanonicalRefreshIDs
        pendingCanonicalRefreshIDs.removeAll()
        return ids
    }

    /// Keeps a session marked busy in the shared server status map when the user
    /// navigates away from an actively running chat before the server finishes.
    func promoteToBackgroundRunning(sessionID: String?, sessionSnapshot: OCSession? = nil) {
        guard let sessionID, !sessionID.isEmpty, ensureLiveStateScope() != nil else { return }
        if let sessionSnapshot, sessionSnapshot.id == sessionID {
            upsertCachedSession(sessionSnapshot)
        }
        clientObservedActiveSessionIDs.remove(sessionID)
        if storedServerStatuses[sessionID] == nil || storedServerStatuses[sessionID]?.type == .idle {
            storedServerStatuses[sessionID] = OCSessionStatus(type: .busy, attempt: nil, message: nil, next: nil)
        }
        if storedLiveActivitiesBySessionID[sessionID] == nil {
            let now = Date()
            storedLiveActivitiesBySessionID[sessionID] = SessionLiveActivitySnapshot(
                phase: .thinking(),
                stepCount: 0,
                startedAt: now,
                lastUpdatedAt: now
            )
        }
    }

    /// Keeps shared session activity accurate from direct `ChatClient` observation
    /// (such as sending a prompt, streaming, active subagents, or background shells).
    func setClientObservedActive(_ isActive: Bool, for sessionID: String?, sessionSnapshot: OCSession? = nil) {
        guard let sessionID, !sessionID.isEmpty, ensureLiveStateScope() != nil else { return }
        if let sessionSnapshot, sessionSnapshot.id == sessionID {
            upsertCachedSession(sessionSnapshot)
        }
        if isActive {
            clientObservedActiveSessionIDs.insert(sessionID)
            if storedLiveActivitiesBySessionID[sessionID] == nil {
                let now = Date()
                storedLiveActivitiesBySessionID[sessionID] = SessionLiveActivitySnapshot(
                    phase: .thinking(),
                    stepCount: 0,
                    startedAt: now,
                    lastUpdatedAt: now
                )
            }
        } else {
            let wasObservedActive = clientObservedActiveSessionIDs.remove(sessionID) != nil
            if wasObservedActive {
                if !SessionListOrganization.isWorking(storedServerStatuses[sessionID]) {
                    storedLiveActivitiesBySessionID.removeValue(forKey: sessionID)
                }
                // Queue for canonical outcome refresh on SessionsListView without
                // spawning an untracked duplicate GET /api/session/:id while
                // ChatClient is already reconciling the open session.
                pendingCanonicalRefreshIDs.insert(sessionID)
            }
        }
    }

    /// Updates the live step/tool description observed directly by `ChatClient` on the open session.
    func reportClientActivity(
        sessionID: String?,
        phase: SessionLiveActivityPhase,
        incrementsStep: Bool = false
    ) {
        guard let sessionID, !sessionID.isEmpty, ensureLiveStateScope() != nil else { return }
        recordLiveActivity(sessionID: sessionID, phase: phase, incrementsStep: incrementsStep)
    }

    private func recordLiveActivity(
        sessionID: String,
        phase: SessionLiveActivityPhase,
        incrementsStep: Bool
    ) {
        let now = Date()
        if var existing = storedLiveActivitiesBySessionID[sessionID] {
            if incrementsStep {
                existing.stepCount += 1
            }
            existing.phase = phase
            existing.lastUpdatedAt = now
            if storedLiveActivitiesBySessionID[sessionID] != existing {
                storedLiveActivitiesBySessionID[sessionID] = existing
            }
        } else {
            storedLiveActivitiesBySessionID[sessionID] = SessionLiveActivitySnapshot(
                phase: phase,
                stepCount: incrementsStep ? 1 : 0,
                startedAt: now,
                lastUpdatedAt: now
            )
        }
    }

    func handleGlobalSessionActivity(_ event: GlobalSessionActivityEvent) {
        guard ensureLiveStateScope() != nil else { return }
        switch event {
        case let .busy(sessionID, isRetry, message):
            let nextStatus = OCSessionStatus(
                type: isRetry ? .retry : .busy,
                attempt: nil,
                message: message,
                next: nil
            )
            if storedServerStatuses[sessionID] != nextStatus {
                storedServerStatuses[sessionID] = nextStatus
            }
            if isRetry {
                recordLiveActivity(sessionID: sessionID, phase: .retrying(message: message), incrementsStep: false)
            } else if storedLiveActivitiesBySessionID[sessionID] == nil {
                recordLiveActivity(sessionID: sessionID, phase: .thinking(), incrementsStep: false)
            }
            if !storedCachedSessions.contains(where: { $0.id == sessionID }),
               storedChildSessionsByID[sessionID] == nil {
                refreshSingleCanonicalSessionInBackground(id: sessionID)
            }
        case let .progress(sessionID, phase, incrementsStep):
            if storedServerStatuses[sessionID] == nil || storedServerStatuses[sessionID]?.type == .idle {
                storedServerStatuses[sessionID] = OCSessionStatus(type: .busy, attempt: nil, message: nil, next: nil)
            }
            recordLiveActivity(sessionID: sessionID, phase: phase, incrementsStep: incrementsStep)
            if !storedCachedSessions.contains(where: { $0.id == sessionID }),
               storedChildSessionsByID[sessionID] == nil {
                refreshSingleCanonicalSessionInBackground(id: sessionID)
            }
        case let .ended(sessionID):
            if storedServerStatuses[sessionID] != nil {
                storedServerStatuses.removeValue(forKey: sessionID)
            }
            clientObservedActiveSessionIDs.remove(sessionID)
            storedLiveActivitiesBySessionID.removeValue(forKey: sessionID)
            pendingCanonicalRefreshIDs.insert(sessionID)
            refreshSingleCanonicalSessionInBackground(id: sessionID)
        case let .updated(sessionID):
            refreshSingleCanonicalSessionInBackground(id: sessionID)
        case let .deleted(sessionID):
            if storedServerStatuses[sessionID] != nil {
                storedServerStatuses.removeValue(forKey: sessionID)
            }
            clientObservedActiveSessionIDs.remove(sessionID)
            storedLiveActivitiesBySessionID.removeValue(forKey: sessionID)
            pendingCanonicalRefreshIDs.remove(sessionID)
            storedCachedSessions.removeAll { $0.id == sessionID }
            storedChildSessionsByID.removeValue(forKey: sessionID)
            cacheStore?.removeSession(serverScope: connection.cacheScopeKey, sessionID: sessionID)
            persistCatalogToLocalCache()
        }
    }

    private func upsertCachedSession(_ session: OCSession) {
        guard ensureLiveStateScope() != nil else { return }
        let resolved = applyingConfirmedViewedMarkers(to: [resolvingProjectDirectory(for: session)]).first ?? session
        if let parentID = resolved.parentID?.trimmingCharacters(in: .whitespacesAndNewlines), !parentID.isEmpty {
            storedChildSessionsByID[resolved.id] = resolved
            persistCatalogToLocalCache()
            return
        }
        if let index = storedCachedSessions.firstIndex(where: { $0.id == resolved.id }) {
            storedCachedSessions[index] = resolved
        } else {
            storedCachedSessions.insert(resolved, at: 0)
        }
        storedCachedSessions = visibleSessions(from: storedCachedSessions)
        persistCatalogToLocalCache()
    }

    private func refreshSingleCanonicalSessionInBackground(id sessionID: String) {
        guard let client = ensureLiveStateScope(),
              inFlightSessionRefreshIDs.insert(sessionID).inserted else { return }
        Task { [weak self] in
            defer { self?.inFlightSessionRefreshIDs.remove(sessionID) }
            guard let self,
                  let fresh = try? await self.getSession(id: sessionID),
                  !Task.isCancelled,
                  self.connection.client === client else {
                return
            }
            self.recordViewedMarker(fresh, client: client)
            self.upsertCachedSession(fresh)
        }
    }

    // MARK: - List

    /// Fetch all sessions sorted by most recently updated first.
    func listSessions() async throws -> [OCSession] {
        if ScreenshotFixtures.isEnabled {
            return ScreenshotFixtures.sessions
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        let sessions = try await client.listSessions()
        return visibleSessions(
            from: resolvingProjectDirectories(in: sessions)
        )
    }

    /// Fetch one page of root sessions for the current directory, newest first.
    ///
    /// Child sessions are hidden, so a server page can become empty after
    /// filtering. Such pages are skipped until at least one visible session is
    /// found or the list ends, so callers never receive an empty page while
    /// more sessions remain.
    func listSessionsPage(cursor: String? = nil, pageSize: Int = 30) async throws -> OCSessionPage {
        if ScreenshotFixtures.isEnabled {
            guard cursor == nil else { return OCSessionPage(sessions: [], nextCursor: nil) }
            return OCSessionPage(sessions: ScreenshotFixtures.sessions, nextCursor: nil)
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        var cursor = cursor
        var seenCursors = Set(cursor.map { [$0] } ?? [])
        while true {
            let page = try await client.listSessionsPage(cursor: cursor, limit: pageSize)
            let sessions = Self.rootSessions(in: resolvingProjectDirectories(in: page.sessions))
            guard sessions.isEmpty, let next = page.nextCursor else {
                return OCSessionPage(sessions: sessions, nextCursor: page.nextCursor)
            }
            guard seenCursors.insert(next).inserted else {
                throw OpenCodeError.invalidPayload("The v2 response repeated a pagination cursor.")
            }
            cursor = next
        }
    }

    /// Fetch the session catalog for the Sessions screen, across directories.
    /// When `incremental` is true and a catalog is already cached for a v2 server,
    /// fetches only the newest delta page(s) instead of re-reading hundreds of older sessions.
    func listAllSessions(incremental: Bool = false) async throws -> [OCSession] {
        if ScreenshotFixtures.isEnabled {
            return ScreenshotFixtures.sessions
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        if let existingTask = inFlightCatalogTask, inFlightCatalogClient === client {
            let result = try await existingTask.value
            try Task.checkCancellation()
            guard connection.client === client else { throw CancellationError() }
            return result
        }

        let canRunIncrementally = incremental
            && connection.serverCapabilities?.protocolVersion == .v2
            && ensureLiveStateScope() === client
            && !storedCachedSessions.isEmpty

        let taskID = UUID()
        catalogGeneration &+= 1
        let generation = catalogGeneration
        let task = Task<[OCSession], Error> { @MainActor in
            if canRunIncrementally {
                return try await self.fetchIncrementalV2Catalog(client: client, generation: generation)
            }
            async let projectRead = try? client.listProjects()
            let sessions = try await client.listAllSessions()
            let projects = await projectRead
            guard self.connection.client === client else { throw CancellationError() }
            if generation == self.catalogGeneration, let projects {
                self.catalogProjects = projects
                self.projectsClient = client
            }
            let withDirectories = Self.applyingProjectDirectories(sessions, projects: projects ?? self.repositoryProjects)
            let resolved = self.visibleSessions(from: withDirectories)
            if generation == self.catalogGeneration, self.ensureLiveStateScope() === client {
                self.hasLoadedCatalogInScope = true
                let updated = self.applyingConfirmedViewedMarkers(to: resolved)
                if self.storedCachedSessions != updated {
                    self.storedCachedSessions = updated
                }
                var nextChildren: [String: OCSession] = [:]
                for item in SessionListOrganization.uniqueSessions(withDirectories) {
                    if let parentID = item.parentID?.trimmingCharacters(in: .whitespacesAndNewlines), !parentID.isEmpty {
                        nextChildren[item.id] = item
                    }
                }
                if self.storedChildSessionsByID != nextChildren {
                    self.storedChildSessionsByID = nextChildren
                }
                self.persistCatalogToLocalCache()
                self.resolveUnknownActiveSessions(statuses: self.storedServerStatuses)
            }
            return resolved
        }
        inFlightCatalogTask = task
        inFlightCatalogTaskID = taskID
        inFlightCatalogClient = client
        defer {
            if inFlightCatalogTaskID == taskID {
                inFlightCatalogTask = nil
                inFlightCatalogTaskID = nil
                inFlightCatalogClient = nil
            }
        }
        let result = try await task.value
        try Task.checkCancellation()
        guard connection.client === client else { throw CancellationError() }
        return result
    }

    private func fetchIncrementalV2Catalog(client: OpenCodeClient, generation: UInt) async throws -> [OCSession] {
        let existingUpdatedByID: [String: Double] = Dictionary(
            (storedCachedSessions + Array(storedChildSessionsByID.values)).map { ($0.id, $0.time.updated) },
            uniquingKeysWith: { first, _ in first }
        )
        var fetched: [OCSession] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        let maxDeltaPages = 2

        for _ in 0..<maxDeltaPages {
            let page = try await client.listAllSessionsPage(cursor: cursor, limit: 50)
            guard connection.client === client else { throw CancellationError() }
            fetched.append(contentsOf: page.sessions)

            let reachedUnchangedBoundary = page.sessions.contains { item in
                guard let previousUpdated = existingUpdatedByID[item.id] else { return false }
                return item.time.updated <= previousUpdated
            }
            guard !reachedUnchangedBoundary,
                  let next = page.nextCursor,
                  seenCursors.insert(next).inserted else {
                break
            }
            cursor = next
        }

        let withDirectories = Self.applyingProjectDirectories(fetched, projects: repositoryProjects)
        guard generation == catalogGeneration, ensureLiveStateScope() === client else {
            return storedCachedSessions
        }
        hasLoadedCatalogInScope = true

        var mergedChildren = storedChildSessionsByID
        var fetchedRoots: [OCSession] = []
        for item in SessionListOrganization.uniqueSessions(withDirectories) {
            if let parentID = item.parentID?.trimmingCharacters(in: .whitespacesAndNewlines), !parentID.isEmpty {
                mergedChildren[item.id] = item
            } else {
                fetchedRoots.append(item)
            }
        }
        if storedChildSessionsByID != mergedChildren {
            storedChildSessionsByID = mergedChildren
        }
        let combinedRoots = visibleSessions(from: fetchedRoots + storedCachedSessions)
        let updatedRoots = applyingConfirmedViewedMarkers(to: combinedRoots)
        if storedCachedSessions != updatedRoots {
            storedCachedSessions = updatedRoots
        }
        persistCatalogToLocalCache()
        resolveUnknownActiveSessions(statuses: storedServerStatuses)
        return updatedRoots
    }

    func getSession(id: String) async throws -> OCSession {
        if ScreenshotFixtures.isEnabled, ScreenshotFixtures.outcomeRefreshHasCompleted,
           ScreenshotFixtures.failsOutcomeRefresh, id == "session-screenshot-2" {
            throw URLError(.networkConnectionLost)
        }
        if ScreenshotFixtures.isEnabled, let session = ScreenshotFixtures.session(withID: id) {
            return session
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        let session = try await client.getSession(id: id)
        return resolvingProjectDirectory(for: session)
    }

    // MARK: - Create

    /// Create a new session, optionally with a title and workspace context.
    /// `model` is the new-session preference; nil lets a v2 server choose its
    /// default. It never alters an existing session.
    func createSession(
        title: String? = nil,
        workspaceDirectory: String? = nil,
        clearsWorkspaceContext: Bool = false,
        model: OCV2ModelRef? = nil
    ) async throws -> OCSession {
        if ScreenshotFixtures.isEnabled {
            let now = Date().timeIntervalSince1970 * 1000
            return OCSession(
                id: UUID().uuidString,
                projectID: ScreenshotFixtures.projectID,
                directory: workspaceDirectory?.nilIfBlank ?? ScreenshotFixtures.projectPath,
                title: title?.nilIfBlank ?? "Screenshot ideation",
                version: "v1",
                time: OCSessionTime(created: now, updated: now)
            )
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        if workspaceDirectory?.nilIfBlank != nil || clearsWorkspaceContext {
            await connection.setProjectContext(directory: workspaceDirectory)
        }

        let session = try await client.createSession(title: title, model: model)
        let resolved = resolvingProjectDirectory(for: session)
        upsertCachedSession(resolved)
        return resolved
    }

    // MARK: - Delete

    /// Delete a session by its model.
    func deleteSession(_ session: OCSession) async throws {
        if ScreenshotFixtures.isEnabled {
            return
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        let _ = try await client.deleteSession(id: session.id)
        if connection.client === client {
            if pinnedSessionIDs.contains(session.id) { togglePin(session.id) }
            if ensureLiveStateScope() === client {
                storedCachedSessions.removeAll { $0.id == session.id }
                storedChildSessionsByID.removeValue(forKey: session.id)
                storedServerStatuses.removeValue(forKey: session.id)
                storedLiveActivitiesBySessionID.removeValue(forKey: session.id)
                clientObservedActiveSessionIDs.remove(session.id)
                cacheStore?.removeSession(serverScope: connection.cacheScopeKey, sessionID: session.id)
                persistCatalogToLocalCache()
            }
        }
    }

    // MARK: - Update Title

    /// Rename a session.
    func updateTitle(session: OCSession, newTitle: String) async throws -> OCSession {
        if ScreenshotFixtures.isEnabled {
            return OCSession(
                id: session.id,
                projectID: session.projectID,
                directory: session.directory,
                parentID: session.parentID,
                title: newTitle,
                version: session.version,
                time: session.time,
                share: session.share,
                revert: session.revert,
                agent: session.agent,
                model: session.model,
                outcome: session.outcome
            )
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        let updatedSession = try await client.updateSession(id: session.id, title: newTitle)
        let resolved = resolvingProjectDirectory(for: updatedSession)
        if connection.client === client {
            upsertCachedSession(resolved)
        }
        return resolved
    }

    // MARK: - Ensure Session

    /// Returns the most recent session, or creates a new one if none exist.
    func ensureSession(model: OCV2ModelRef? = nil) async throws -> OCSession {
        if ScreenshotFixtures.isEnabled {
            return ScreenshotFixtures.defaultSession
        }

        guard connection.client != nil else {
            throw OpenCodeError.notConnected
        }

        let sorted = try await listSessions()
        if let latest = sorted.first {
            return latest
        }
        return try await createSession(model: model)
    }

    // MARK: - V2 Session Settings

    /// Explicitly switches an existing v2 session's model and variant.
    func switchModel(sessionID: String, model: OCV2ModelRef) async throws {
        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }
        try await client.switchSessionModel(sessionID: sessionID, model: model)
    }

    /// Explicitly switches an existing v2 session's agent.
    func switchAgent(sessionID: String, agent: String) async throws {
        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }
        try await client.switchSessionAgent(sessionID: sessionID, agent: agent)
    }

    static func rootSessions(in sessions: [OCSession]) -> [OCSession] {
        sessions.filter { session in
            session.parentID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        }
    }

    private func visibleSessions(from sessions: [OCSession]) -> [OCSession] {
        let sessions = SessionListOrganization.uniqueSessions(sessions)
        let rootSessions = sessions.filter { session in
            session.parentID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        }

        let source = rootSessions.isEmpty ? sessions : rootSessions
        return source.sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
    }

    static func applyingProjectDirectories(
        _ sessions: [OCSession],
        projects: [OCProject]
    ) -> [OCSession] {
        var directoriesByProjectID: [String: String] = [:]
        for project in projects {
            guard SessionRepositoryIndex.projectID(project.id) != nil,
                  let directory = project.worktree?.nilIfBlank,
                  directoriesByProjectID[project.id] == nil else {
                continue
            }
            directoriesByProjectID[project.id] = directory
        }

        return sessions.map { session in
            guard session.directory?.nilIfBlank == nil,
                  let projectID = session.projectID?.nilIfBlank,
                  let directory = directoriesByProjectID[projectID] else {
                return session
            }

            return OCSession(
                id: session.id,
                projectID: session.projectID,
                directory: directory,
                parentID: session.parentID,
                title: session.title,
                version: session.version,
                time: session.time,
                share: session.share,
                revert: session.revert,
                agent: session.agent,
                model: session.model,
                outcome: session.outcome
            )
        }
    }

    private func resolvingProjectDirectories(in sessions: [OCSession]) -> [OCSession] {
        Self.applyingProjectDirectories(
            sessions,
            projects: repositoryProjects
        )
    }

    private func resolvingProjectDirectory(for session: OCSession) -> OCSession {
        resolvingProjectDirectories(in: [session])[0]
    }

    /// The response can be lost after the server commits. Always reconcile the
    /// canonical watermark; never persist a locally guessed acknowledgement.
    func viewResult(_ observed: OCSession) async throws -> OCSession {
        guard connection.serverCapabilities?.protocolVersion == .v2,
              observed.hasUnreadResult, let idle = observed.completedResultMarker else { return observed }
        guard let client = connection.client else { throw OpenCodeError.notConnected }
        try Task.checkCancellation()
        var acknowledgementError: Error?
        do {
            try await client.viewSessionResult(id: observed.id, idle: idle)
        } catch {
            acknowledgementError = error
        }
        try Task.checkCancellation()
        let recovered = try await getSession(id: observed.id)
        try Task.checkCancellation()
        guard recovered.id == observed.id,
              recovered.hasViewedResult(at: idle) else {
            throw acknowledgementError ?? OpenCodeError.invalidPayload("The server has not confirmed viewing this result.")
        }
        recordViewedMarker(recovered, client: client)
        return recovered
    }

    /// Read-marker events need session info only, without recovering history.
    func refreshViewedMarker(id: String) async throws -> OCSession {
        guard let client = connection.client else { throw OpenCodeError.notConnected }
        let recovered = try await getSession(id: id)
        try Task.checkCancellation()
        guard connection.client === client else { throw CancellationError() }
        guard recovered.id == id else { throw OpenCodeError.invalidPayload("Mismatched viewed session.") }
        recordViewedMarker(recovered, client: client)
        return recovered
    }

    /// Acknowledges all unread, non-working sessions in `sessions` with bounded concurrency.
    func markAllRead(
        in sessions: [OCSession],
        statuses: [String: OCSessionStatus]
    ) async -> (sessions: [OCSession], failedCount: Int) {
        let candidates = sessions.filter { session in
            !SessionListOrganization.isWorking(statuses[session.id]) && session.hasUnreadResult
        }
        guard !candidates.isEmpty else {
            return (applyingConfirmedViewedMarkers(to: sessions), 0)
        }

        if ScreenshotFixtures.isEnabled {
            let updated = sessions.map { session -> OCSession in
                guard !SessionListOrganization.isWorking(statuses[session.id]),
                      let idle = session.completedResultMarker else {
                    return session
                }
                return session.withViewedMarker(idle)
            }
            return (updated, 0)
        }

        guard connection.serverCapabilities?.protocolVersion == .v2 else {
            return (sessions, 0)
        }

        let results = await withTaskGroup(of: (String, OCSession?, Bool).self) { group in
            var iterator = candidates.makeIterator()
            for _ in 0..<min(6, candidates.count) {
                if let next = iterator.next() {
                    group.addTask {
                        do {
                            let viewed = try await self.viewResult(next)
                            return (next.id, viewed, true)
                        } catch {
                            return (next.id, nil, false)
                        }
                    }
                }
            }

            var recoveredByID: [String: OCSession] = [:]
            var failures = 0
            for await (id, recovered, succeeded) in group {
                if let recovered {
                    recoveredByID[id] = recovered
                } else if !succeeded {
                    failures += 1
                }
                if !Task.isCancelled, let next = iterator.next() {
                    group.addTask {
                        do {
                            let viewed = try await self.viewResult(next)
                            return (next.id, viewed, true)
                        } catch {
                            return (next.id, nil, false)
                        }
                    }
                }
            }
            return (recoveredByID, failures)
        }

        let merged = sessions.map { results.0[$0.id] ?? $0 }
        return (applyingConfirmedViewedMarkers(to: merged), results.1)
    }

    // MARK: - Abort

    /// Abort the active generation on a session.
    func abortSession(id: String) async throws {
        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }
        let _ = try await client.abortSession(id: id)
        if ensureLiveStateScope() === client {
            storedServerStatuses.removeValue(forKey: id)
            storedLiveActivitiesBySessionID.removeValue(forKey: id)
            clientObservedActiveSessionIDs.remove(id)
            pendingCanonicalRefreshIDs.insert(id)
        }
    }

    /// Concurrently aborts multiple sessions/subagents and updates shared live state.
    @discardableResult
    func abortSessions(ids: [String]) async -> (stopped: Int, failed: Int) {
        let uniqueIDs = Array(Set(ids.filter { !$0.isEmpty }))
        guard !uniqueIDs.isEmpty else { return (0, 0) }
        guard let client = connection.client else { return (0, uniqueIDs.count) }

        let outcomes = await withTaskGroup(of: (String, Bool).self) { group in
            for sessionID in uniqueIDs {
                group.addTask {
                    do {
                        _ = try await client.abortSession(id: sessionID)
                        return (sessionID, true)
                    } catch {
                        return (sessionID, false)
                    }
                }
            }
            var stoppedIDs: [String] = []
            var failed = 0
            for await (sessionID, ok) in group {
                if ok {
                    stoppedIDs.append(sessionID)
                } else {
                    failed += 1
                }
            }
            return (stoppedIDs, failed)
        }

        if connection.client === client, ensureLiveStateScope() === client {
            for sessionID in outcomes.0 {
                storedServerStatuses.removeValue(forKey: sessionID)
                storedLiveActivitiesBySessionID.removeValue(forKey: sessionID)
                clientObservedActiveSessionIDs.remove(sessionID)
                pendingCanonicalRefreshIDs.insert(sessionID)
                refreshSingleCanonicalSessionInBackground(id: sessionID)
            }
        }
        return (outcomes.0.count, outcomes.1)
    }

    /// Aborts either all active child subagents of `parentID` (plus `extraSessionIDs`),
    /// or every working session & subagent across the server when `parentID` is nil.
    @discardableResult
    func abortAllActiveSessions(
        forParentID parentID: String? = nil,
        extraSessionIDs: [String] = []
    ) async -> (stopped: Int, failed: Int) {
        let statuses = effectiveStatuses
        var targetIDs = Set(extraSessionIDs.filter { !$0.isEmpty })
        if let parentID, !parentID.isEmpty {
            for (sessionID, status) in statuses where SessionListOrganization.isWorking(status) {
                if storedChildSessionsByID[sessionID]?.parentID == parentID {
                    targetIDs.insert(sessionID)
                }
            }
        } else {
            for (sessionID, status) in statuses where SessionListOrganization.isWorking(status) {
                targetIDs.insert(sessionID)
            }
        }
        return await abortSessions(ids: Array(targetIDs))
    }

    // MARK: - Status

    /// Fetch the status (busy/idle) for all sessions.
    func getSessionStatuses() async throws -> [String: OCSessionStatus] {
        if ScreenshotFixtures.isEnabled {
            return ScreenshotFixtures.sessionStatuses
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }
        let statuses = try await client.getSessionStatus()
        if connection.client === client, ensureLiveStateScope() === client {
            if storedServerStatuses != statuses {
                storedServerStatuses = statuses
            }
            reconcileLiveActivities(withAuthoritativeStatuses: statuses)
            if hasLoadedCatalogInScope {
                resolveUnknownActiveSessions(statuses: statuses)
            }
        }
        return statuses
    }

    private func reconcileLiveActivities(withAuthoritativeStatuses statuses: [String: OCSessionStatus]) {
        for (sessionID, status) in statuses where SessionListOrganization.isWorking(status) {
            if storedLiveActivitiesBySessionID[sessionID] == nil {
                let phase: SessionLiveActivityPhase = status.type == .retry
                    ? .retrying(message: status.message)
                    : .thinking()
                let now = Date()
                storedLiveActivitiesBySessionID[sessionID] = SessionLiveActivitySnapshot(
                    phase: phase,
                    stepCount: 0,
                    startedAt: now,
                    lastUpdatedAt: now
                )
            }
        }
        let staleIDs = storedLiveActivitiesBySessionID.keys.filter { sessionID in
            !SessionListOrganization.isWorking(statuses[sessionID])
                && !clientObservedActiveSessionIDs.contains(sessionID)
        }
        for staleID in staleIDs {
            storedLiveActivitiesBySessionID.removeValue(forKey: staleID)
        }
    }

    private func resolveUnknownActiveSessions(
        statuses: [String: OCSessionStatus],
        knownIDs: Set<String> = []
    ) {
        guard hasLoadedCatalogInScope else { return }
        let cachedRootIDs = Set(storedCachedSessions.map(\.id))
        for (sessionID, status) in statuses where SessionListOrganization.isWorking(status) {
            guard !knownIDs.contains(sessionID),
                  !cachedRootIDs.contains(sessionID),
                  storedChildSessionsByID[sessionID] == nil else {
                continue
            }
            refreshSingleCanonicalSessionInBackground(id: sessionID)
        }
    }

    private static let maximumInitialInactiveOutcomeHydrationCount = 48

    /// Recover terminal and opened-session results independently of the catalog.
    /// Keep the last active snapshot if status recovery fails; invalidate a result
    /// if its canonical session cannot be read, and return IDs that need a retry.
    func refreshSessionOutcomes(
        in sessions: [OCSession],
        previousStatuses: [String: OCSessionStatus],
        openedSessionIDs: Set<String> = [],
        refreshInactive: Bool = false
    ) async -> SessionExecutionSnapshot {
        guard let statuses = try? await getSessionStatuses() else {
            let retryIDs = refreshInactive ? Set(sessions.prefix(Self.maximumInitialInactiveOutcomeHydrationCount).map(\.id)) : openedSessionIDs
            var snapshot = SessionExecutionSnapshot(sessions: sessions, statuses: previousStatuses, failedOutcomeSessionIDs: retryIDs)
            snapshot.statusRefreshFailed = true
            return snapshot
        }
        guard !Task.isCancelled else {
            return SessionExecutionSnapshot(sessions: sessions, statuses: previousStatuses)
        }
        let passedIDs = Set(sessions.map(\.id))
        resolveUnknownActiveSessions(statuses: statuses, knownIDs: passedIDs)

        guard connection.serverCapabilities?.protocolVersion == .v2
                || (ScreenshotFixtures.isEnabled && ScreenshotFixtures.showsExecutionOutcomes) else {
            if ensureLiveStateScope() != nil {
                if storedServerStatuses != statuses {
                    storedServerStatuses = statuses
                }
                let nextCached = visibleSessions(from: sessions)
                if storedCachedSessions != nextCached {
                    storedCachedSessions = nextCached
                    persistCatalogToLocalCache()
                }
            }
            return SessionExecutionSnapshot(sessions: sessions, statuses: statuses)
        }
        let activeIDs = Set(statuses.filter { $0.value.type != .idle }.map(\.key))
        let endedIDs = Set(previousStatuses.filter { $0.value.type != .idle }.map(\.key)).subtracting(activeIDs)
        var refreshIDs = openedSessionIDs.union(endedIDs)
        if refreshInactive {
            let inactiveIDs = sessions.lazy
                .map(\.id)
                .filter { !activeIDs.contains($0) }
                .prefix(Self.maximumInitialInactiveOutcomeHydrationCount)
            refreshIDs.formUnion(inactiveIDs)
        }
        let candidates = sessions.filter { refreshIDs.contains($0.id) }
        let freshSessions = await readCanonicalSessions(candidates)
        guard !Task.isCancelled else {
            return SessionExecutionSnapshot(sessions: sessions, statuses: previousStatuses)
        }
        var failures: Set<String> = []
        let refreshed = sessions.map { session in
            guard refreshIDs.contains(session.id) else { return session }
            if let fresh = freshSessions[session.id] { return fresh }
            failures.insert(session.id)
            return session.withoutExecutionOutcome()
        }
        if ensureLiveStateScope() != nil {
            if storedServerStatuses != statuses {
                storedServerStatuses = statuses
            }
            let nextCached = applyingConfirmedViewedMarkers(to: visibleSessions(from: refreshed))
            if storedCachedSessions != nextCached {
                storedCachedSessions = nextCached
                persistCatalogToLocalCache()
            }
        }
        return SessionExecutionSnapshot(sessions: refreshed, statuses: statuses, failedOutcomeSessionIDs: failures)
    }

    /// Periodic attention recovery reads only unread, inactive rows. Failure
    /// leaves their outcome and marker intact instead of entering outcome retries.
    func refreshUnreadResults(in sessions: [OCSession], statuses: [String: OCSessionStatus]) async -> [OCSession] {
        guard connection.serverCapabilities?.protocolVersion == .v2, let client = connection.client else { return sessions }
        let candidates = sessions.filter { $0.hasUnreadResult && (statuses[$0.id]?.type ?? .idle) == .idle }
        let fresh = await readCanonicalSessions(candidates)
        guard !Task.isCancelled, connection.client === client else { return sessions }
        let recovered = sessions.map { session in
            guard let canonical = fresh[session.id], canonical.hasUnreadResult,
                  let idle = canonical.completedResultMarker,
                  idle > (session.completedResultMarker ?? 0) else { return session }
            // A viewed watermark for an older completion must be compared
            // against the newly discovered result, not this row's stale idle.
            return canonical
        }
        for session in fresh.values { recordViewedMarker(session, client: client) }
        return applyingConfirmedViewedMarkers(to: recovered)
    }

    private func readCanonicalSessions(_ sessions: [OCSession]) async -> [String: OCSession] {
        return await withTaskGroup(of: (String, OCSession?).self) { group in
            var remaining = sessions.makeIterator()
            // Limit concurrent reads; callers choose the total candidate set.
            for _ in 0..<8 {
                guard let session = remaining.next() else { break }
                group.addTask { (session.id, try? await self.getSession(id: session.id)) }
            }
            var fresh: [String: OCSession] = [:]
            for await (id, session) in group {
                if Task.isCancelled { group.cancelAll(); continue }
                if let session, session.id == id { fresh[id] = session }
                if let next = remaining.next() {
                    group.addTask { (next.id, try? await self.getSession(id: next.id)) }
                }
            }
            return fresh
        }
    }

    // MARK: - Activity

    /// Returns per-day turn activity for the selected project/worktree.
    func loadActivityDays(
        projectID: String?,
        directory: String?,
        since startDate: Date,
        calendar: Calendar = .current
    ) async throws -> [WorkspaceActivityDay] {
        if ScreenshotFixtures.isEnabled {
            return ScreenshotFixtures.activityDays(since: startDate, calendar: calendar)
        }

        guard let client = connection.client else {
            throw OpenCodeError.notConnected
        }

        let sessions = visibleSessions(from: try await client.listSessions())
        let startOfDay = calendar.startOfDay(for: startDate)
        let matchingSessions = sessions.filter {
            matchesProjectScope($0, projectID: projectID, directory: directory)
                && mayContainActivitySince($0, startOfDay: startOfDay)
        }

        let messagesBySession = try await loadMessages(for: matchingSessions, since: startOfDay, client: client)
        return Self.turnActivityDays(from: messagesBySession, since: startOfDay, calendar: calendar)
    }

    static func turnActivityDays(
        from messagesBySession: [[OCMessageWithParts]],
        since startDate: Date,
        calendar: Calendar = .current
    ) -> [WorkspaceActivityDay] {
        var countsByDay: [Date: Int] = [:]

        let startOfDay = calendar.startOfDay(for: startDate)
        for message in messagesBySession.flatMap({ $0 }) {
            // A user message starts one conversational turn; assistant/tool messages are part of that turn.
            guard message.info.role == .user,
                  let createdTimestamp = message.info.createdTimestamp else {
                continue
            }

            let createdDate = Date(timeIntervalSince1970: createdTimestamp)
            let bucket = calendar.startOfDay(for: createdDate)
            guard bucket >= startOfDay else { continue }
            countsByDay[bucket, default: 0] += 1
        }

        return countsByDay
            .map { WorkspaceActivityDay(date: $0.key, turnCount: $0.value) }
            .sorted { $0.date < $1.date }
    }

    private func loadMessages(
        for sessions: [OCSession],
        since startOfDay: Date,
        client: OpenCodeClient
    ) async throws -> [[OCMessageWithParts]] {
        guard !sessions.isEmpty else { return [] }

        let indexedResults = try await withThrowingTaskGroup(of: (Int, [OCMessageWithParts]).self) { group in
            var nextIndex = 0
            let maxConcurrency = 6
            for _ in 0..<min(maxConcurrency, sessions.count) {
                let current = nextIndex
                let sessionID = sessions[current].id
                nextIndex += 1
                group.addTask {
                    (current, try await Self.loadRecentMessages(sessionID: sessionID, since: startOfDay, client: client))
                }
            }

            var collected: [(Int, [OCMessageWithParts])] = []
            collected.reserveCapacity(sessions.count)
            for try await item in group {
                collected.append(item)
                if nextIndex < sessions.count {
                    let current = nextIndex
                    let sessionID = sessions[current].id
                    nextIndex += 1
                    group.addTask {
                        (current, try await Self.loadRecentMessages(sessionID: sessionID, since: startOfDay, client: client))
                    }
                }
            }
            return collected.sorted { $0.0 < $1.0 }
        }

        return indexedResults.map(\.1)
    }

    /// Activity only counts turns inside the window, so a long session is read
    /// newest-first and stops at the first page that reaches before the window.
    nonisolated private static func loadRecentMessages(
        sessionID: String,
        since startOfDay: Date,
        client: OpenCodeClient
    ) async throws -> [OCMessageWithParts] {
        var messages: [OCMessageWithParts] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        repeat {
            let page = try await client.listRecentTranscriptPage(sessionID: sessionID, cursor: cursor, limit: 50)
            let pageMessages = page.entries.compactMap { entry -> OCMessageWithParts? in
                guard case .message(let message) = entry else { return nil }
                return message
            }
            messages.append(contentsOf: pageMessages)
            let reachedWindowStart = pageMessages.contains {
                guard let created = $0.info.createdTimestamp else { return false }
                return Date(timeIntervalSince1970: created) < startOfDay
            }
            guard !reachedWindowStart, let next = page.olderCursor, seenCursors.insert(next).inserted else { break }
            cursor = next
            try Task.checkCancellation()
        } while true
        return messages
    }

    private func mayContainActivitySince(_ session: OCSession, startOfDay: Date) -> Bool {
        guard session.updatedAt > 0 else { return true }
        return Date(timeIntervalSince1970: session.updatedAt) >= startOfDay
    }

    private func matchesProjectScope(_ session: OCSession, projectID: String?, directory: String?) -> Bool {
        let normalizedProjectID = normalizedIdentifier(projectID)
        let normalizedDirectory = normalizedPath(directory)

        if let normalizedProjectID,
           normalizedIdentifier(session.projectID) == normalizedProjectID {
            return true
        }

        if let normalizedDirectory,
              let sessionDirectory = normalizedPath(session.directory),
              pathsOverlap(sessionDirectory, normalizedDirectory) {
            return true
        }

        return normalizedProjectID == nil && normalizedDirectory == nil
    }

    private func normalizedIdentifier(_ value: String?) -> String? {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
    }

    private func normalizedPath(_ value: String?) -> String? {
        WorkspaceSelectionBuilder.normalizedDirectory(value)
    }

    private func pathsOverlap(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || lhs.hasPrefix(rhs + "/") || rhs.hasPrefix(lhs + "/")
    }
}

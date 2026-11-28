import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Main chat interface.
/// Keeps view-local UI state and delegates IO to shared services.
/// Side effects are driven by lifecycle hooks (.task, .onChange).
struct ChatView: View {
    fileprivate static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        formatter.usesGroupingSeparator = true
        return formatter
    }()

    @Bindable var chatClient: ChatClient
    let initialSession: OCSession?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppRouter.self) private var router: AppRouter?
    @Environment(\.connection) private var connection
    @Environment(\.sessionsService) private var sessionsService
    @Environment(\.workspaceService) private var workspaceService
    @Environment(\.chatEasterEgg) private var chatEasterEgg
    @AppStorage(FeatureFlags.debugFeaturesKey) private var debugFeaturesEnabled: Bool = FeatureFlags.debugFeaturesDefault

    @State private var showModelPicker = false
    @State private var showSessionSwitcher = false
    @State private var sessionToOpen: OCSession?
    @State private var jumpToLatestRequest: UInt = 0
    @State private var showContextStatus = false
    @State private var showSessionInsights = false
    @State private var showSessionReview = false
    @State private var showMeridianUsage = false
    @State private var showRenameSessionAlert = false
    @State private var renameSessionDraft = ""
    @State private var showSubagentThreadsSheet = false
    @State private var showActiveAgentsPopover = false
    @State private var availableSlashActions: [WorkspaceSlashActionItem] = []
    @State private var isLoadingCommands = false
    @State private var commandLoadToken = UUID()
    @State private var availableSkills: [WorkspaceSkillItem] = []
    @State private var availableSkillIDs: [String] = []
    @State private var isLoadingSkills = false
    @State private var skillLoadToken = UUID()
    @State private var displayedResponseState: ChatResponseState = .idle
    @State private var isComposerExpanded = false
    @State private var composerFocusRequestCount: UInt = 0
    @State private var isOnScreen = false
    @State private var backgroundedAt: Date?
    @State private var isDropTargeted = false

    private struct ResultViewingContext: Equatable {
        let sessionID: String?
        let idle: Double?
        let isSynchronized: Bool
        let isActive: Bool
        let isOnScreen: Bool
    }

    private var resultViewingContext: ResultViewingContext {
        .init(sessionID: chatClient.currentSession?.id, idle: chatClient.currentSession?.time.idle,
              isSynchronized: chatClient.isStreamSynchronized, isActive: scenePhase == .active,
              isOnScreen: isOnScreen)
    }

    init(chatClient: ChatClient, initialSession: OCSession? = nil) {
        self._chatClient = Bindable(wrappedValue: chatClient)
        self.initialSession = initialSession
    }

    private static let undoSlashAction = WorkspaceSlashActionItem(
        kind: .command,
        token: "undo",
        title: "Undo last message",
        description: "Revert the latest user message and its later work.",
        prompt: "/undo"
    )

    var body: some View {
        withCommandObservers(
            withStateObservers(
                withInteractionSheets(
                    withAuxiliarySheets(
                        withLifecycleHooks(
                            withChromeAndComposer(chatMainStack)
                        )
                    )
                )
            )
        )
    }

    private var chatMainStack: some View {
        VStack(spacing: 0) {
            ChatSubagentParentBannerHost(
                chatClient: chatClient,
                isRetroChat: isRetroChat,
                onOpenParent: { parentID in
                    openSessionByID(parentID)
                }
            )

            ChatMessagesListView(
                chatClient: chatClient,
                expectedSessionID: initialSession?.id,
                jumpToLatestRequest: jumpToLatestRequest
            )
            .environment(\.chatSkillIDs, availableSkillIDs)
            .environment(\.chatSessionDirectory, chatClient.sessionDirectory)
            .environment(
                \.onOpenSubagentSession,
                (!chatClient.isOfflinePreviewMode && router != nil) ? SubagentSessionAction(
                    chatClientID: ObjectIdentifier(chatClient),
                    routerID: router.map(ObjectIdentifier.init),
                    sessionsServiceID: ObjectIdentifier(sessionsService),
                    handler: { childID in
                        openSessionByID(childID)
                    }
                ) : nil
            )
            .environment(
                \.onStopSubagentSession,
                !chatClient.isOfflinePreviewMode ? SubagentSessionAction(
                    chatClientID: ObjectIdentifier(chatClient),
                    handler: { childID in
                        Task { await chatClient.stopSubagent(childSessionID: childID) }
                    }
                ) : nil
            )

            ChatStatusBannersHost(
                chatClient: chatClient,
                isRetroChat: isRetroChat
            )
        }
        .background {
            chatBackground
                .ignoresSafeArea()
        }
        .overlay(alignment: .top) {
            ChatResponseStatusOverlayView(
                chatClient: chatClient,
                displayedResponseState: displayedResponseState,
                isRetroChat: isRetroChat,
                onOpenThreadsSheet: { showSubagentThreadsSheet = true }
            )
            .padding(.top, 8)
        }
        .overlay {
            dropZoneOverlay
        }
    }

    @ViewBuilder
    private var dropZoneOverlay: some View {
        if isDropTargeted, !chatClient.isOfflinePreviewMode, chatClient.currentSession != nil {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.appBackground.opacity(0.84))
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        Color.appAccent,
                        style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                    )
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(Color.appAccent)
                    Text("Drop images or text files to attach")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.appPrimary)
                    Text("PNG, JPEG, GIF, WebP, HEIC, Markdown, JSON, and source code")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.appSecondary)
                }
                .padding(24)
            }
            .padding(16)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    private func withChromeAndComposer<Content: View>(
        _ content: Content
    ) -> some View {
        content
            .onDrop(of: ComposerItemImporter.supportedContentTypes, isTargeted: $isDropTargeted) { providers in
                guard !chatClient.isOfflinePreviewMode, chatClient.currentSession != nil else { return false }
                handleDroppedProviders(providers)
                return true
            }
            .safeAreaInset(edge: .bottom) {
                if chatClient.showsComposer {
                    chatComposerInset
                        .background {
                            composerInsetBackground
                                .ignoresSafeArea(edges: .bottom)
                        }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ChatToolbarPrincipalView(
                        chatClient: chatClient,
                        initialSession: initialSession,
                        visualMode: visualMode,
                        canSwitchSession: !chatClient.isOfflinePreviewMode && router != nil,
                        isShowingActiveAgentsPopover: $showActiveAgentsPopover,
                        onSwitchSession: { showSessionSwitcher = true },
                        onShowActiveAgents: { showActiveAgentsPopover = true },
                        onSelectSession: { target in
                            chatClient.prepareForOpeningSession(target)
                            router?.selectChatSession(target)
                        },
                        onSelectSessionID: { targetID in
                            openSessionByID(targetID)
                        }
                    )
                }

                if chatClient.isRecordingStream || (debugFeaturesEnabled && chatClient.supportsStreamRecording) {
                    ToolbarItem(placement: .topBarTrailing) {
                        ChatToolbarRecordingButtonView(
                            chatClient: chatClient,
                            visualMode: visualMode
                        )
                    }
                }

                if chatClient.currentSession != nil || chatClient.showsActiveContext {
                    ToolbarItem(placement: .topBarTrailing) {
                        ChatToolbarActionsMenuView(
                            chatClient: chatClient,
                            initialSession: initialSession,
                            visualMode: visualMode,
                            canSwitchSession: !chatClient.isOfflinePreviewMode && router != nil,
                            onShowInsights: { showSessionInsights = true },
                            onShowSessionReview: { showSessionReview = true },
                            onShowMeridianUsage: { showMeridianUsage = true },
                            onShowContext: { showContextStatus = true },
                            onRenameSession: {
                                renameSessionDraft = chatClient.currentSession?.title ?? ""
                                showRenameSessionAlert = true
                            },
                            onSyncSession: {
                                Task { await chatClient.refreshCurrentSessionFromServer() }
                            },
                            onScrollToBottom: { jumpToLatestRequest &+= 1 },
                            onSwitchSession: { showSessionSwitcher = true },
                            onShowSubagents: { showSubagentThreadsSheet = true },
                            onShowActiveAgents: { showActiveAgentsPopover = true }
                        )
                    }
                }
            }
    }

    private func withLifecycleHooks<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                isOnScreen = true
                displayedResponseState = chatClient.responseState
                if ScreenshotFixtures.opensActiveContext { showContextStatus = true }
                if ScreenshotFixtures.opensActiveAgentsPopover { showActiveAgentsPopover = true }
            }
            .onDisappear {
                isOnScreen = false
                chatClient.stopViewingResults()
            }
            .task {
                chatClient.setupSSEHandlers()
                if initialSession == nil {
                    await chatClient.ensureSession()
                    async let permissionLoad = chatClient.recoverPendingPermission()
                    async let questionLoad = chatClient.recoverPendingQuestions()
                    async let formLoad = chatClient.recoverPendingForms()
                    _ = await (permissionLoad, questionLoad, formLoad)
                }
            }
            .task(id: catalogContextID) {
                availableSlashActions = []
                availableSkills = []
                availableSkillIDs = []
                chatClient.updateSlashCatalog(commands: [], agents: [])
                chatClient.updateSkillCatalog([])
                guard chatClient.sessionLocationState == .ready else { return }
                async let commandsLoad: Void = loadCommands(force: false)
                async let skillsLoad: Void = loadSkills(force: false)
                _ = await (commandsLoad, skillsLoad)
            }
            .onChange(of: resultViewingContext, initial: true) { _, _ in
                chatClient.updateDisplayedResult(
                    chatClient.isStreamSynchronized ? chatClient.currentSession : nil,
                    isForeground: scenePhase == .active && isOnScreen
                )
            }
            .onChange(of: scenePhase) { _, newPhase in
                handleScenePhaseChange(newPhase)
            }
    }

    private func handleScenePhaseChange(_ newPhase: ScenePhase) {
        if newPhase != .active {
            if backgroundedAt == nil {
                backgroundedAt = .now
                chatClient.saveCurrentTranscriptToCache()
            }
            return
        }
        let awayInterval = backgroundedAt.map { Date.now.timeIntervalSince($0) } ?? .infinity
        backgroundedAt = nil
        connection.reconnectIfNeeded()
        chatClient.setupSSEHandlers()
        if ChatClient.shouldReconcileOnForeground(
            awayInterval: awayInterval,
            isConnected: connection.isConnected,
            isStreamSynchronized: chatClient.isStreamSynchronized
        ) {
            chatClient.synchronizeCurrentSessionFromServer()
        } else if chatClient.isLoading {
            Task {
                await chatClient.refreshCurrentSessionStatus()
            }
        }
        let shouldForceCatalogRefresh = awayInterval >= ChatClient.foregroundReconcileGrace
        Task {
            async let commandsLoad: Void = loadCommands(force: shouldForceCatalogRefresh)
            async let skillsLoad: Void = loadSkills(force: shouldForceCatalogRefresh)
            if chatClient.currentSession == nil {
                async let permissionLoad = chatClient.recoverPendingPermission()
                async let questionLoad = chatClient.recoverPendingQuestions()
                async let formLoad = chatClient.recoverPendingForms()
                _ = await (permissionLoad, questionLoad, formLoad)
            }
            _ = await (commandsLoad, skillsLoad)
        }
    }

    private func withAuxiliarySheets<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $showSessionSwitcher, onDismiss: {
                guard let session = sessionToOpen else { return }
                sessionToOpen = nil
                chatClient.prepareForOpeningSession(session)
                router?.selectChatSession(session)
            }) {
                SessionSwitcherSheet(
                    selectedSessionID: chatClient.currentSession?.id,
                    onSelect: { session in
                        sessionToOpen = session
                        showSessionSwitcher = false
                    },
                    onDelete: { session in
                        router?.clearChatSession(ifMatching: session.id)
                        chatClient.unloadSession(ifMatching: session.id)
                    },
                    newSessionModel: { await chatClient.newSessionModelPreference() }
                )
            }
            .sheet(isPresented: $chatClient.showActivityCard) {
                activityCardSheet
            }
            .sheet(isPresented: $showModelPicker) {
                modelPickerSheet
            }
            .sheet(isPresented: $showSessionInsights) {
                NavigationStack {
                    InsightsRootView(chatClient: chatClient, sessionID: chatClient.currentSession?.id)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button(AppText.done) { showSessionInsights = false }
                            }
                        }
                }
                .presentationDetents([.medium, .large])
                .adaptiveSheetDragIndicator()
                .presentationBackground(Color.appBackground)
            }
            .sheet(isPresented: $showSessionReview) {
                NavigationStack {
                    ReviewRootView(chatClient: chatClient)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button(AppText.done) { showSessionReview = false }
                            }
                        }
                }
                .presentationDetents([.medium, .large])
                .adaptiveSheetDragIndicator()
                .presentationBackground(Color.appBackground)
            }
            .sheet(isPresented: $showMeridianUsage) {
                NavigationStack {
                    MeridianUsageView()
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button(AppText.done) { showMeridianUsage = false }
                            }
                        }
                }
                .presentationDetents([.medium, .large])
                .adaptiveSheetDragIndicator()
                .presentationBackground(Color.appBackground)
            }
            .sheet(isPresented: $showSubagentThreadsSheet) {
                SubagentThreadsSheet(
                    subagents: chatClient.currentSessionSubagents(),
                    shellWatchers: chatClient.activeBackgroundWatchers.filter { $0.kind == .shell },
                    isParentRunning: chatClient.isLoading,
                    isStopping: chatClient.isStoppingSubagents || chatClient.isStoppingResponse,
                    onOpenThread: { childID in
                        openSessionByID(childID)
                    },
                    onStopSubagent: { childID in
                        Task { await chatClient.stopSubagent(childSessionID: childID) }
                    },
                    onStopAll: {
                        Task { await chatClient.stopAllCurrentSessionAgents() }
                    }
                )
                .presentationDetents([.medium, .large])
                .adaptiveSheetDragIndicator()
                .presentationBackground(Color.appBackground)
            }
    }

    private func openSessionByID(_ sessionID: String) {
        guard !sessionID.isEmpty, router != nil else { return }
        if let cached = sessionsService.session(withID: sessionID) {
            chatClient.prepareForOpeningSession(cached)
            router?.selectChatSession(cached)
            return
        }
        Task {
            do {
                let resolved = try await sessionsService.resolveSessionForOpening(id: sessionID)
                chatClient.prepareForOpeningSession(resolved)
                router?.selectChatSession(resolved)
            } catch {
                chatClient.errorMessage = "Failed to open thread: \(error.localizedDescription)"
            }
        }
    }

    private func withInteractionSheets<Content: View>(_ content: Content) -> some View {
        content
            .alert("Rename Session", isPresented: $showRenameSessionAlert) {
                TextField("Session title", text: $renameSessionDraft)
                Button("Save") {
                    let trimmed = renameSessionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, let session = chatClient.currentSession, trimmed != session.title else { return }
                    Task {
                        if let updated = try? await sessionsService.updateTitle(session: session, newTitle: trimmed),
                           chatClient.currentSession?.id == session.id {
                            chatClient.currentSession = updated
                        }
                    }
                }
                Button(AppText.cancel, role: .cancel) {}
            }
            .sheet(isPresented: $showContextStatus) {
                if chatClient.showsActiveContext || ScreenshotFixtures.showsActiveContextButton {
                    SessionActiveContextView(chatClient: chatClient)
                } else if let contextUsage = chatClient.contextUsageSummary {
                    ChatContextStatusSheet(summary: contextUsage, visualMode: visualMode)
                        #if targetEnvironment(macCatalyst)
                        .frame(minWidth: 420, minHeight: 240)
                        #else
                        .presentationDetents([.fraction(0.34), .medium])
                        #endif
                        .adaptiveSheetDragIndicator()
                }
            }
            .sheet(isPresented: $chatClient.showQuestionSheet) {
                if let question = chatClient.pendingQuestion {
                    QuestionView(
                        request: question,
                        onSubmit: { answers in chatClient.respondToQuestion(answers: answers) },
                        onDismiss: { chatClient.rejectQuestion() },
                        onDefer: { chatClient.showQuestionSheet = false }
                    )
                    .presentationDetents([.medium, .large])
                    .id(question.id)
                }
            }
            .sheet(isPresented: $chatClient.showFormSheet) {
                if let form = chatClient.pendingForm {
                    FormView(
                        form: form,
                        onSubmit: { answer in chatClient.respondToForm(answer: answer) },
                        onCancel: { chatClient.cancelForm() },
                        isSubmitting: chatClient.isResolvingForm,
                        onDefer: { chatClient.showFormSheet = false }
                    )
                    .presentationDetents(ScreenshotFixtures.showsConditionalForm ? [.large] : [.medium, .large])
                    .interactiveDismissDisabled(chatClient.isResolvingForm)
                    .id(form.identity)
                }
            }
    }

    private func withStateObservers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: chatClient.responseState) { _, newState in
                updateDisplayedResponseState(newState)
            }
    }

    private func withCommandObservers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: router?.switchSessionCommandCount) { oldValue, newValue in
                guard oldValue != nil, newValue != nil, isOnScreen, !chatClient.isOfflinePreviewMode else { return }
                showSessionSwitcher = true
            }
            .onChange(of: router?.chooseModelCommandCount) { oldValue, newValue in
                guard oldValue != nil, newValue != nil, isOnScreen, chatClient.currentSession != nil else { return }
                showModelPicker = true
            }
            .onChange(of: router?.jumpToLatestCommandCount) { oldValue, newValue in
                guard oldValue != nil, newValue != nil, isOnScreen, chatClient.hasDisplayedMessages else { return }
                jumpToLatestRequest &+= 1
            }
    }

    private var visualMode: ChatVisualMode {
        chatEasterEgg.visualMode
    }

    private var catalogContextID: String {
        "\(connection.projectContextRevision):\(chatClient.sessionLocationState == .ready)"
    }

    private var isRetroChat: Bool {
        visualMode.isRetro
    }

    @ViewBuilder
    private var chatBackground: some View {
        if isRetroChat {
            RetroChatScreenBackground()
        } else {
            Color.appBackground
        }
    }

    @ViewBuilder
    private var composerInsetBackground: some View {
        if isRetroChat {
            LinearGradient(
                gradient: Gradient(
                    colors: [
                        .clear,
                        RetroChatStyle.screenBottom.opacity(0.7)
                    ],
                ),
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            LinearGradient(
                gradient: Gradient(
                    colors: [
                        .clear,
                        Color.appBackground.opacity(0.7)
                    ]
                ),
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private var primaryTextColor: Color {
        isRetroChat ? RetroChatStyle.ink : Color.appPrimary
    }

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    private func updateDisplayedResponseState(_ state: ChatResponseState) {
        let animation: Animation = state == .idle
            ? .easeInOut(duration: 0.24)
            : .spring(response: 0.32, dampingFraction: 0.78)

        withAnimation(animation) {
            displayedResponseState = state
        }
    }

    @ViewBuilder
    private var activityCardSheet: some View {
        if let activity = chatClient.currentActivity ?? chatClient.lastCompletedActivity {
            AgentActivityCard(activity: activity)
                .presentationDetents([.medium, .large])
        }
    }

    private var modelPickerSheet: some View {
        ModelPickerView(
            models: chatClient.availableModels,
            selectedProviderID: chatClient.selectedProviderID,
            selectedModelID: chatClient.selectedModelID,
            isLoading: chatClient.isLoadingProviders,
            defaultModelSelection: chatClient.defaultModelSelection,
            recentModelIDs: chatClient.recentModelIDs,
            quickModelAssignments: chatClient.quickModelAssignments,
            visualMode: visualMode,
            onSelect: { model in handleModelPickerSelection(model) },
            onToggleDefault: { model in handleModelPickerDefaultToggle(model) },
            onActivateQuickAction: { action in handleQuickActionActivation(action) },
            onAssignQuickModel: { action, model, variant in
                handleQuickModelAssignment(action, model: model, variant: variant)
            },
            onChangeQuickVariant: { action, variant in
                handleQuickVariantChange(action, variant: variant)
            },
            onClearQuickModel: { action in handleQuickModelClear(action) }
        )
        .presentationDetents([.medium])
    }

    private func handleModelPickerSelection(_ model: ChatClient.SelectableModel) {
        chatClient.selectModel(model)
        showModelPicker = false
    }

    private func handleModelPickerDefaultToggle(_ model: ChatClient.SelectableModel) {
        chatClient.toggleDefaultModel(model)
    }

    private func handleQuickActionActivation(_ action: ModelQuickAction) {
        if chatClient.selectQuickModelAction(action) {
            showModelPicker = false
        }
    }

    private func handleQuickModelAssignment(
        _ action: ModelQuickAction,
        model: ChatClient.SelectableModel,
        variant: String?
    ) {
        chatClient.assignQuickModel(model, variant: variant, for: action)
        showModelPicker = false
    }

    private func handleQuickVariantChange(_ action: ModelQuickAction, variant: String?) {
        chatClient.updateQuickModelVariant(for: action, variantID: variant)
        showModelPicker = false
    }

    private func handleQuickModelClear(_ action: ModelQuickAction) {
        chatClient.clearQuickModelAssignment(for: action)
    }

    private var chatComposerInset: some View {
        VStack(spacing: 8) {
            if chatClient.currentSession != nil && chatClient.showsComposer {
                ChatModelSelectionRowView(
                    chatClient: chatClient,
                    visualMode: visualMode,
                    onShowModelPicker: { showModelPicker = true },
                    onShowContextStatus: { showContextStatus = true }
                )
            }
            ChatComposerInputView(
                chatClient: chatClient,
                visualMode: visualMode,
                hasInitialSession: initialSession != nil,
                catalogContextID: catalogContextID,
                isOnScreen: isOnScreen,
                focusRequestCount: composerFocusRequestCount,
                availableSlashActions: availableSlashActions,
                availableSkills: availableSkills,
                availableSkillIDs: availableSkillIDs,
                isLoadingCommands: isLoadingCommands,
                isLoadingSkills: isLoadingSkills,
                onLoadCommands: {
                    Task { await loadCommands(force: true) }
                },
                onLoadSkills: {
                    Task { await loadSkills() }
                },
                onSetComposerExpanded: setComposerExpanded
            )
        }
        #if targetEnvironment(macCatalyst)
        .frame(maxWidth: 920)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        #else
        .padding(.horizontal, isComposerExpanded ? 0 : 16)
        .padding(.bottom, isComposerExpanded ? 12 : 0)
        .animation(.easeOut(duration: 0.4), value: isComposerExpanded)
        #endif
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        Task {
            let items = await ComposerItemImporter.extractItems(
                from: providers,
                includePlainText: true
            )
            guard !items.isEmpty else { return }
            await chatClient.importComposerItems(items)
            #if targetEnvironment(macCatalyst)
            composerFocusRequestCount &+= 1
            #endif
        }
    }

    private func setComposerExpanded(_ isExpanded: Bool) {
        guard isComposerExpanded != isExpanded else { return }
        withAnimation(.easeOut(duration: 0.4)) {
            isComposerExpanded = isExpanded
        }
    }

    @MainActor
    private func loadCommands(force: Bool = false) async {
        guard force || availableSlashActions.isEmpty else { return }
        guard chatClient.sessionLocationState == .ready, force || !isLoadingCommands else { return }
        let context = catalogContextID
        let token = UUID()
        commandLoadToken = token

        isLoadingCommands = true
        defer { if commandLoadToken == token { isLoadingCommands = false } }
        let workspaceSlashActions = await workspaceService.loadSlashActions()
        guard !Task.isCancelled, context == catalogContextID, commandLoadToken == token else { return }
        let deduplicatedWorkspaceActions = workspaceSlashActions.filter {
            $0.token.caseInsensitiveCompare(Self.undoSlashAction.token) != .orderedSame
        }
        let slashActions = [Self.undoSlashAction] + deduplicatedWorkspaceActions
        availableSlashActions = slashActions
        chatClient.updateSlashCatalog(
            commands: slashActions.filter { $0.kind == .command }.map(\.token),
            agents: slashActions.filter { $0.kind == .agent }.map(\.token)
        )
    }

    /// Only v2 servers list skills here; older ones include them among the
    /// slash commands, so the list stays empty and `@` is plain text.
    @MainActor
    private func loadSkills(force: Bool = false) async {
        guard chatClient.sessionLocationState == .ready, force || !isLoadingSkills else { return }
        let context = catalogContextID
        let token = UUID()
        skillLoadToken = token

        isLoadingSkills = true
        defer { if skillLoadToken == token { isLoadingSkills = false } }
        let skills = await workspaceService.loadSkills()
        guard !Task.isCancelled, context == catalogContextID, skillLoadToken == token else { return }
        let skillIDs = skills.map(\.id)
        availableSkills = skills
        availableSkillIDs = skillIDs
        chatClient.updateSkillCatalog(skillIDs)
    }
}

/// Isolated observation subtree for the floating response status & live agents
/// overlay so `currentActivity`, `activeTurnStartDate`, and watcher updates
/// never invalidate `ChatView` or the composer while the user is typing.
private struct ChatResponseStatusOverlayView: View {
    let chatClient: ChatClient
    let displayedResponseState: ChatResponseState
    let isRetroChat: Bool
    let onOpenThreadsSheet: () -> Void

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    var body: some View {
        let subagents = chatClient.isOfflinePreviewMode ? [] : chatClient.currentSessionSubagents()
        let runningSubagents = subagents.filter(\.isRunning)
        let shellWatchers = chatClient.activeBackgroundWatchers.filter { $0.kind == .shell }

        VStack(spacing: 6) {
            if let label = responseStatusLabel(for: displayedResponseState) {
                Button {
                    if chatClient.currentActivity != nil {
                        chatClient.showActivityCard = true
                    }
                } label: {
                    ResponseStatusSiriIndicator(
                        state: displayedResponseState,
                        label: label,
                        activityDetail: chatClient.currentActivity?.currentLabel.nilIfBlank,
                        startDate: chatClient.activeTurnStartDate,
                        icon: responseStatusIcon(for: displayedResponseState),
                        color: responseStatusColor(for: displayedResponseState),
                        isRetroChat: isRetroChat
                    )
                }
                .buttonStyle(.plain)
                .disabled(chatClient.currentActivity == nil)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .transition(
                    .asymmetric(
                        insertion: .move(edge: .top)
                            .combined(with: .opacity)
                            .combined(with: .scale(scale: 0.92)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.86))
                    )
                )
            }

            if !runningSubagents.isEmpty || !shellWatchers.isEmpty {
                LiveAgentsControlBar(
                    runningSubagents: runningSubagents,
                    shellWatchers: shellWatchers,
                    isStoppingAll: chatClient.isStoppingSubagents,
                    isRemindArmed: chatClient.isCurrentSessionReminderArmed,
                    isRetroChat: isRetroChat,
                    onOpenThreadsSheet: onOpenThreadsSheet,
                    onStopAll: {
                        Task { await chatClient.stopAllCurrentSessionAgents() }
                    },
                    onToggleReminder: {
                        chatClient.toggleCurrentSessionReminder()
                    }
                )
                .transition(
                    .asymmetric(
                        insertion: .move(edge: .top)
                            .combined(with: .opacity)
                            .combined(with: .scale(scale: 0.92)),
                        removal: .opacity
                            .combined(with: .scale(scale: 0.86))
                    )
                )
            }
        }
    }

    private func responseStatusLabel(for state: ChatResponseState) -> String? {
        switch state {
        case .idle:
            nil
        case .generating:
            AppText.responseGenerating
        case .stopping:
            AppText.responseStopping
        case .stopped:
            AppText.responseStopped
        case .failed:
            AppText.responseFailed
        }
    }

    private func responseStatusIcon(for state: ChatResponseState) -> String {
        switch state {
        case .idle:
            "circle"
        case .generating:
            "sparkles"
        case .stopping:
            "stopwatch"
        case .stopped:
            "stop.circle"
        case .failed:
            "exclamationmark.triangle"
        }
    }

    private func responseStatusColor(for state: ChatResponseState) -> Color {
        switch state {
        case .idle:
            secondaryTextColor
        case .generating:
            isRetroChat ? RetroChatStyle.blueAccent : Color.appAccent
        case .stopping:
            isRetroChat ? RetroChatStyle.danger : Color.orange
        case .stopped:
            secondaryTextColor
        case .failed:
            isRetroChat ? RetroChatStyle.danger : Color.red
        }
    }
}

/// Isolated observation subtree for the model selector, thinking effort,
/// reminder, todo chip, and context usage ring above the composer.
private struct ChatModelSelectionRowView: View {
    let chatClient: ChatClient
    let visualMode: ChatVisualMode
    let onShowModelPicker: () -> Void
    let onShowContextStatus: () -> Void

    @State private var showTodoList = false

    private enum ModelControlAlignment: AlignmentID {
        nonisolated static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }

    private var isRetroChat: Bool {
        visualMode.isRetro
    }

    private var primaryTextColor: Color {
        isRetroChat ? RetroChatStyle.ink : Color.appPrimary
    }

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    var body: some View {
        let contextUsage = chatClient.contextUsageSummary

        HStack(alignment: VerticalAlignment(ModelControlAlignment.self), spacing: 8) {
            ViewThatFits {
                HStack(spacing: 6) {
                    modelSelectorButton

                    if chatClient.showsThinkingEffortPicker {
                        thinkingEffortMenu
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    modelSelectorButton

                    if chatClient.showsThinkingEffortPicker {
                        thinkingEffortMenu
                    }
                }
            }

            Spacer()
            HStack(spacing: 6) {
                reminderChip

                if !chatClient.todos.isEmpty {
                    todoChip
                }
                if let contextUsage {
                    Button {
                        onShowContextStatus()
                    } label: {
                        ChatContextUsageRing(summary: contextUsage)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .alignmentGuide(VerticalAlignment(ModelControlAlignment.self)) { $0[VerticalAlignment.center] }
                    .accessibilityIdentifier("context-usage")
                } else if chatClient.showsActiveContext || ScreenshotFixtures.showsActiveContextButton {
                    Button {
                        onShowContextStatus()
                    } label: {
                        HStack(alignment: .center, spacing: 4) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 11, weight: .medium))
                            Text("Context")
                                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .semibold, design: .rounded))
                                .lineLimit(1)
                        }
                        .foregroundStyle(secondaryTextColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .chatModeChipChrome(visualMode)
                    }
                    .buttonStyle(.plain)
                    .alignmentGuide(VerticalAlignment(ModelControlAlignment.self)) { $0[VerticalAlignment.center] }
                    .accessibilityLabel("Inspect active context")
                    .accessibilityIdentifier("inspect-active-context")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    private var reminderChip: some View {
        let isArmed = chatClient.isCurrentSessionReminderArmed
        return Button {
            chatClient.toggleCurrentSessionReminder()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isArmed ? "bell.fill" : "bell")
                    .font(.system(size: 11, weight: .semibold))
                if isArmed {
                    Text("Remind")
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isArmed ? Color.appAccent : secondaryTextColor)
            .padding(.horizontal, isArmed ? 9 : 8)
            .padding(.vertical, 5)
            .chatModeChipChrome(visualMode)
        }
        .buttonStyle(.plain)
        .alignmentGuide(VerticalAlignment(ModelControlAlignment.self)) { $0[VerticalAlignment.center] }
        .accessibilityLabel(isArmed ? "Reminder active for next completion" : "Notify when agent finishes")
        .accessibilityIdentifier("chat.reminderToggle")
    }

    private var modelSelectorButton: some View {
        Button {
            onShowModelPicker()
        } label: {
            HStack(alignment: .center, spacing: 5) {
                Circle()
                    .fill(isRetroChat ? RetroChatStyle.magentaAccent : Color.appSecondary.opacity(0.3))
                    .frame(width: 6, height: 6)
                Text(chatClient.selectedModelDisplayName)
                    .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(secondaryTextColor)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(secondaryTextColor.opacity(0.75))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .chatModeChipChrome(visualMode)
        }
        .alignmentGuide(VerticalAlignment(ModelControlAlignment.self)) { $0[VerticalAlignment.center] }
    }

    private var thinkingEffortMenu: some View {
        Menu {
            Button {
                chatClient.selectVariant(nil)
            } label: {
                if chatClient.selectedVariant == nil {
                    Label(AppText.thinkingDefault, systemImage: "checkmark")
                } else {
                    Text(AppText.thinkingDefault)
                }
            }

            ForEach(chatClient.availableReasoningVariants) { variant in
                Button {
                    chatClient.selectVariant(variant.id)
                } label: {
                    if chatClient.selectedVariant == variant.id {
                        Label(variant.displayName, systemImage: "checkmark")
                    } else {
                        Text(variant.displayName)
                    }
                }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "brain")
                    .font(.system(size: 11, weight: .medium))
                Text(chatClient.selectedVariantDisplayName)
                    .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(secondaryTextColor.opacity(0.75))
            }
            .foregroundStyle(secondaryTextColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .chatModeChipChrome(visualMode, usesGlassInStandardMode: false)
        }
    }

    private var todoChip: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                showTodoList.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: todoChipIcon)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(todoChipColor)
                Text(todoChipLabel)
                    .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(secondaryTextColor)
                Image(systemName: showTodoList ? "chevron.down" : "chevron.up")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(secondaryTextColor.opacity(0.7))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .chatModeChipChrome(visualMode)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showTodoList, arrowEdge: .bottom) {
            todoExpandedList
        }
    }

    private var todoChipLabel: String {
        let completed = chatClient.todos.filter { $0.status == "completed" }.count
        let visible = chatClient.todos.count
        guard chatClient.hiddenTodoCount > 0 else {
            return "\(completed)/\(visible)"
        }
        return "\(completed)/\(visible) +\(chatClient.hiddenTodoCount)"
    }

    private var todoChipIcon: String {
        let allDone = chatClient.hiddenTodoCount == 0
            && !chatClient.todos.isEmpty
            && chatClient.todos.allSatisfy { $0.status == "completed" }
        if allDone { return "checkmark.circle.fill" }
        let hasInProgress = chatClient.todos.contains { $0.status == "in_progress" }
        return hasInProgress ? "circle.dashed" : "checklist"
    }

    private var todoChipColor: Color {
        let allDone = chatClient.hiddenTodoCount == 0
            && !chatClient.todos.isEmpty
            && chatClient.todos.allSatisfy { $0.status == "completed" }
        if allDone { return isRetroChat ? RetroChatStyle.blueAccent : .green }
        let hasInProgress = chatClient.todos.contains { $0.status == "in_progress" }
        if hasInProgress { return isRetroChat ? RetroChatStyle.magentaAccent : .orange }
        return secondaryTextColor
    }

    private var todoExpandedList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(chatClient.todos) { todo in
                HStack(spacing: 6) {
                    Image(systemName: todoIcon(for: todo.status))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(todoColor(for: todo.status))
                    Text(todo.content)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(todo.status == "completed" || todo.status == "cancelled"
                            ? secondaryTextColor.opacity(0.6)
                            : primaryTextColor)
                        .strikethrough(todo.status == "cancelled")
                        .lineLimit(1)
                }
                .padding(.vertical, 4)
            }

            if chatClient.hiddenTodoCount > 0 {
                Text("Showing the first \(chatClient.todos.count) of \(chatClient.todos.count + chatClient.hiddenTodoCount) tasks")
                    .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .medium))
                    .foregroundStyle(secondaryTextColor)
                    .padding(.top, 4)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .presentationCompactAdaptation(.popover)
    }

    private func todoIcon(for status: String) -> String {
        switch status {
        case "completed": "checkmark.circle.fill"
        case "in_progress": "circle.dashed"
        case "cancelled": "xmark.circle"
        default: "circle"
        }
    }

    private func todoColor(for status: String) -> Color {
        switch status {
        case "completed": isRetroChat ? RetroChatStyle.blueAccent : .green
        case "in_progress": isRetroChat ? RetroChatStyle.magentaAccent : .orange
        case "cancelled": secondaryTextColor
        default: secondaryTextColor.opacity(0.7)
        }
    }
}

/// Isolated observation subtree for the chat composer input bar.
/// Owns all `@FocusState`, slash/skill chip state, and `chatClient.inputText`
/// observation so keystrokes never invalidate `ChatView`, `ChatHeaderToolbar`,
/// or `ChatMessagesListView`.
private struct ChatComposerInputView: View {
    private static let fileImporterContentTypes: [UTType] = [
        .image,
        .png,
        .jpeg,
        .gif,
        .webP,
        .heic,
        .tiff,
        .bmp,
        .plainText,
        .utf8PlainText,
        .text,
        .sourceCode,
        .json,
        .xml,
        .yaml,
        .shellScript,
        .propertyList,
        .commaSeparatedText,
        .data,
    ]

    let chatClient: ChatClient
    let visualMode: ChatVisualMode
    let hasInitialSession: Bool
    let catalogContextID: String
    let isOnScreen: Bool
    let focusRequestCount: UInt
    let availableSlashActions: [WorkspaceSlashActionItem]
    let availableSkills: [WorkspaceSkillItem]
    let availableSkillIDs: [String]
    let isLoadingCommands: Bool
    let isLoadingSkills: Bool
    let onLoadCommands: () -> Void
    let onLoadSkills: () -> Void
    let onSetComposerExpanded: (Bool) -> Void

    @Environment(AppRouter.self) private var router: AppRouter?
    @Environment(\.connection) private var connection

    @FocusState private var isInputFocused: Bool
    @State private var selectedSlashAction: WorkspaceSlashActionItem?
    @State private var attachedSkills: [WorkspaceSkillItem] = []
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var attachmentSource: ComposerAttachmentSource?
    @State private var previewedTextFile: PromptTextFileAttachment?
    @State private var editingPastedSnippet: ComposerPastedSnippet?
    @State private var highlightedPickerIndex = 0

    private var isRetroChat: Bool {
        visualMode.isRetro
    }

    private var primaryTextColor: Color {
        isRetroChat ? RetroChatStyle.ink : Color.appPrimary
    }

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    // MARK: - Body

    var body: some View {
        let sanitizedInput = ComposerPasteExtractor.sanitizedInput(chatClient.inputText)
        let hasText = hasComposerText(sanitizedInput: sanitizedInput)
        let activeSlashQuery = slashQuery(for: sanitizedInput)
        let showsCommands = selectedSlashAction == nil && activeSlashQuery != nil && chatClient.currentSession != nil
        let matchingSlashActions = showsCommands ? filteredSlashActions(for: activeSlashQuery) : []
        let activeSkillQuery = showsCommands ? nil : skillMentionQuery(for: sanitizedInput)
        let matchingSkills = activeSkillQuery.map { filteredSkills(for: $0) } ?? []
        let showsSkills = !showsCommands && chatClient.currentSession != nil && !matchingSkills.isEmpty

        withComposerObservers(
            VStack(alignment: .leading, spacing: 8) {
                if showsCommands {
                    slashCommandPicker(actions: matchingSlashActions)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showsSkills {
                    SkillMentionPicker(
                        skills: matchingSkills,
                        highlightedIndex: min(highlightedPickerIndex, max(matchingSkills.count - 1, 0)),
                        visualMode: visualMode,
                        onSelect: applySkillMention
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if !chatClient.composerPastedSnippets.isEmpty
                    || !chatClient.composerAttachments.isEmpty
                    || chatClient.isPreparingComposerImage {
                    ComposerAttachmentStrip(
                        pastedSnippets: chatClient.composerPastedSnippets,
                        attachments: chatClient.composerAttachments,
                        isPreparing: chatClient.isPreparingComposerImage,
                        onRemoveSnippet: chatClient.removeComposerPastedSnippet(id:),
                        onSelectSnippet: { editingPastedSnippet = $0 },
                        onRemove: chatClient.removeComposerAttachment(id:),
                        onPreview: { previewedTextFile = $0 }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                HStack(alignment: .center, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        if chatClient.canAttachFiles {
                            composerAttachMenu
                        }

                        ComposerTokenLayout(spacing: 6, minimumFieldWidth: 120, lineHeight: 32) {
                            if let selectedSlashAction {
                                selectedSlashActionChip(selectedSlashAction)
                            }

                            ForEach(attachedSkills) { skill in
                                attachedSkillChip(skill)
                                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                            }

                            TextField(composerPlaceholder, text: composerInputBinding, axis: .vertical)
                                .focused($isInputFocused)
                                .onSubmit {
                                    performComposerAction()
                                }
                                .onKeyPress(phases: .down) { keyPress in
                                    handleComposerKeyPress(keyPress)
                                }
                                .onTapGesture {
                                    onSetComposerExpanded(true)
                                }
                                .background(
                                    ComposerPasteInterceptor(
                                        isEnabled: !chatClient.isOfflinePreviewMode && chatClient.currentSession != nil,
                                        isFocused: isInputFocused,
                                        onPasteProviders: { providers in
                                            handleImportedProviders(providers, includePlainText: false)
                                        }
                                    )
                                    .frame(width: 0, height: 0)
                                )
                                .lineLimit(1 ... 5)
                                .font(isRetroChat ? RetroChatStyle.bodyFont : .system(size: 16))
                                .foregroundStyle(primaryTextColor)
                                .disabled(chatClient.currentSession == nil)
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        }

                        composerActionButton(hasText: hasText)
                            .padding(4)
                    }
                    .padding(.leading, chatClient.canAttachFiles ? 6 : 16)
                    .padding(.trailing, 4)
                    .padding(.vertical, 4)
                    .chatComposerFieldChrome(visualMode)
                }
            }
            .padding(.horizontal, 16)
        )
    }

    private func withComposerObservers<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                #if targetEnvironment(macCatalyst)
                if (hasInitialSession || chatClient.currentSession != nil), !chatClient.isOfflinePreviewMode {
                    isInputFocused = true
                }
                #endif
            }
            .onChange(of: focusRequestCount) { _, _ in
                #if targetEnvironment(macCatalyst)
                if !chatClient.isOfflinePreviewMode {
                    isInputFocused = true
                }
                #endif
            }
            .onChange(of: chatClient.inputText) { _, newValue in
                handleComposerTextChange(newValue)
            }
            .onChange(of: isInputFocused) { _, focused in
                onSetComposerExpanded(focused)
            }
            .onChange(of: chatClient.currentSession?.id) { _, _ in
                clearSelectedSlashAction()
                #if targetEnvironment(macCatalyst)
                if chatClient.currentSession != nil, !chatClient.isOfflinePreviewMode {
                    isInputFocused = true
                }
                #endif
            }
            .onChange(of: connection.selectedProjectDirectory) { _, _ in
                clearSelectedSlashAction()
            }
            .onChange(of: catalogContextID) { _, _ in
                clearSelectedSlashAction()
                attachedSkills = []
                attachmentSource = nil
            }
            .onChange(of: router?.attachFileCommandCount) { oldValue, newValue in
                guard oldValue != nil, newValue != nil, isOnScreen, chatClient.canAttachFiles else { return }
                attachmentSource = .files
            }
            .onChange(of: router?.pasteClipboardCommandCount) { oldValue, newValue in
                guard oldValue != nil, newValue != nil, isOnScreen, !chatClient.isOfflinePreviewMode else { return }
                pasteFromGeneralPasteboard()
            }
            .sheet(item: $editingPastedSnippet) { snippet in
                PastedSnippetEditorSheet(
                    snippet: snippet,
                    onSave: { updated in
                        chatClient.updateComposerPastedSnippet(id: snippet.id, text: updated)
                    },
                    onExpandIntoField: snippet.canExpandIntoTextField ? {
                        chatClient.expandComposerPastedSnippetIntoInput(id: snippet.id)
                    } : nil,
                    onRemove: {
                        chatClient.removeComposerPastedSnippet(id: snippet.id)
                    }
                )
            }
    }

    private var composerAttachMenu: some View {
        Menu {
            Button(AppText.attachFromFiles, systemImage: "folder") {
                attachmentSource = .files
            }
            Button(AppText.attachPhotos, systemImage: "photo.on.rectangle") {
                attachmentSource = .photos
            }
            Button(AppText.attachFromClipboard, systemImage: "doc.on.clipboard") {
                pasteFromGeneralPasteboard()
            }
            if chatClient.sessionDirectory != nil {
                Divider()
                Button(AppText.attachRepositoryFile, systemImage: "chevron.left.forwardslash.chevron.right") {
                    attachmentSource = .repository
                }
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(secondaryTextColor)
                .frame(width: 32, height: 32)
                .macHoverHighlight(cornerRadius: 8)
                .contentShape(Rectangle())
        }
        .disabled(chatClient.isPreparingComposerImage)
        .help("Attach files, images, or clipboard (⇧⌘A)")
        .accessibilityLabel(AppText.attachFiles)
        .photosPicker(
            isPresented: attachmentSourceBinding(.photos),
            selection: $pickedPhotos,
            maxSelectionCount: 4,
            matching: .images,
            preferredItemEncoding: .compatible
        )
        .fileImporter(
            isPresented: attachmentSourceBinding(.files),
            allowedContentTypes: Self.fileImporterContentTypes,
            allowsMultipleSelection: true
        ) { result in
            guard case let .success(urls) = result else { return }
            Task {
                for url in urls {
                    await chatClient.attachComposerFile(at: url)
                }
            }
        }
        .sheet(isPresented: attachmentSourceBinding(.repository)) {
            if let directory = chatClient.sessionDirectory {
                RepositoryFilePicker(directory: directory) { path, lines in
                    guard directory == chatClient.sessionDirectory else { return }
                    chatClient.attachComposerServerFile(relativePath: path, lines: lines)
                }
                .id(directory)
            }
        }
        .sheet(item: $previewedTextFile) { file in
            TextAttachmentPreview(file: file)
        }
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task {
                for item in items {
                    await chatClient.attachComposerImage(data: try? await item.loadTransferable(type: Data.self))
                }
            }
        }
    }

    private func attachmentSourceBinding(_ source: ComposerAttachmentSource) -> Binding<Bool> {
        Binding(
            get: { attachmentSource == source },
            set: { isPresented in
                if !isPresented, attachmentSource == source { attachmentSource = nil }
            }
        )
    }

    @ViewBuilder
    private func composerActionButton(hasText: Bool) -> some View {
        let isDisabled = isComposerActionDisabled(hasText: hasText)
        if chatClient.isLoading && hasText {
            Menu {
                Button(AppText.queuePrompt) {
                    if commitComposerChips() {
                        chatClient.queuePrompt()
                    }
                }
                if chatClient.canSteerPrompt {
                    Button(AppText.steerPrompt) {
                        if commitComposerChips() {
                            chatClient.steerPrompt()
                        }
                    }
                }
            } label: {
                animatedComposerActionButtonLabel(hasText: hasText)
            }
            .disabled(isDisabled)
            .accessibilityLabel("Choose prompt delivery")
        } else {
            Button {
                performComposerAction()
            } label: {
                animatedComposerActionButtonLabel(hasText: hasText)
            }
            .disabled(isDisabled)
            #if targetEnvironment(macCatalyst)
            .help(chatClient.isLoading && !hasText ? "Stop (⌘.)" : "Send (Return) · New line (⇧Return)")
            #endif
            .accessibilityLabel(composerActionAccessibilityLabel(hasText: hasText))
        }
    }

    private func animatedComposerActionButtonLabel(hasText: Bool) -> some View {
        composerActionButtonLabel(hasText: hasText)
            .animation(.spring(duration: 0.25), value: chatClient.isLoading)
            .animation(.spring(duration: 0.25), value: chatClient.isQueueingPrompt)
    }

    private var composerPlaceholder: String {
        guard selectedSlashAction == nil else { return "Add arguments..." }
        guard attachedSkills.isEmpty else { return AppText.messagePlaceholderWithAttachedSkills }
        if !chatClient.composerPastedSnippets.isEmpty {
            return "Add a prompt for pasted text, or send…"
        }
        if !chatClient.composerAttachments.isEmpty {
            return "Add a message for attached files, or send…"
        }
        return availableSkills.isEmpty ? AppText.messagePlaceholder : AppText.messagePlaceholderWithSkills
    }

    private var composerInputBinding: Binding<String> {
        Binding(
            get: { chatClient.inputText },
            set: { newValue in
                ingestComposerInput(newValue)
            }
        )
    }

    private func ingestComposerInput(_ newValue: String) {
        let previous = chatClient.inputText
        if let extraction = ComposerPasteExtractor.extractLargePaste(previous: previous, updated: newValue) {
            _ = chatClient.addComposerPastedSnippet(extraction.pastedText)
            let remaining = extraction.remainingInputText
            let previousClean = ComposerPasteExtractor.sanitizedInput(previous)
            if remaining == previousClean {
                let sentinelValue = remaining + ComposerPasteExtractor.focusResetSentinel
                chatClient.inputText = sentinelValue
                Task { @MainActor in
                    if chatClient.inputText == sentinelValue {
                        chatClient.inputText = remaining
                    }
                }
            } else {
                chatClient.inputText = remaining
            }
            return
        }
        chatClient.inputText = newValue
    }

    private var selectedSlashActionTint: Color {
        isRetroChat ? RetroChatStyle.magentaAccent : .purple
    }

    private func selectedSlashActionChip(_ action: WorkspaceSlashActionItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol(for: action))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(selectedSlashActionTint)

            Text(action.prompt)
                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(selectedSlashActionTint)
                .lineLimit(1)
                .minimumScaleFactor(0.82)

            Button {
                removeSelectedSlashAction()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(selectedSlashActionTint.opacity(0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove slash command")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            selectedSlashActionTint.opacity(isRetroChat ? 0.18 : 0.12),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .stroke(selectedSlashActionTint.opacity(isRetroChat ? 0.75 : 0.32), lineWidth: isRetroChat ? 1.5 : 1)
        }
        .frame(maxWidth: 180, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var attachedSkillTint: Color {
        isRetroChat ? RetroChatStyle.blueAccent : .blue
    }

    private func attachedSkillChip(_ skill: WorkspaceSkillItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "wand.and.sparkles")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(attachedSkillTint)

            Text(skill.id)
                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(attachedSkillTint)
                .lineLimit(1)
                .truncationMode(.middle)

            Button {
                removeAttachedSkill(skill)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(attachedSkillTint.opacity(0.75))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove skill \(skill.id)")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            attachedSkillTint.opacity(isRetroChat ? 0.18 : 0.12),
            in: Capsule()
        )
        .overlay {
            Capsule()
                .stroke(attachedSkillTint.opacity(isRetroChat ? 0.75 : 0.32), lineWidth: isRetroChat ? 1.5 : 1)
        }
        .frame(maxWidth: 180, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Skill \(skill.id)")
    }

    @ViewBuilder
    private func composerActionButtonLabel(hasText: Bool) -> some View {
        if chatClient.isQueueingPrompt {
            ZStack {
                Circle()
                    .fill(isRetroChat ? RetroChatStyle.ink : Color.appUserAccent)

                ProgressView()
                    .controlSize(.small)
                    .tint(isRetroChat ? RetroChatStyle.paper : Color.appUserOnAccent)
            }
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .transition(.scale(scale: 0.7).combined(with: .opacity))
        } else if chatClient.isLoading && !hasText {
            ZStack {
                Circle()
                    .fill(isRetroChat ? RetroChatStyle.danger : Color.red)

                if chatClient.isStoppingResponse {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isRetroChat ? RetroChatStyle.paper : .white)
                } else {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.paper : .white)
                }
            }
            .frame(width: 32, height: 32)
            .contentShape(Circle())
            .transition(.scale(scale: 0.7).combined(with: .opacity))
        } else {
            Image(systemName: chatClient.isLoading ? "arrow.uturn.up.circle.fill" : "arrow.up.circle.fill")
                .font(.system(size: isRetroChat ? 28 : 30, weight: isRetroChat ? .bold : .regular))
                .symbolRenderingMode(.palette)
                .foregroundStyle(
                    isRetroChat ? RetroChatStyle.paper : Color.appUserOnAccent,
                    isRetroChat ? RetroChatStyle.ink : Color.appUserAccent
                )
                .frame(width: 32, height: 32)
                .contentShape(Circle())
                .transition(.scale(scale: 0.7).combined(with: .opacity))
        }
    }

    private func isComposerActionDisabled(hasText: Bool) -> Bool {
        if chatClient.isQueueingPrompt {
            return true
        }

        if hasText {
            return chatClient.isLoading ? !canQueuePrompt(hasText: true) : !canSend(hasText: true)
        }

        return chatClient.isLoading ? chatClient.isStoppingResponse : true
    }

    private func composerActionAccessibilityLabel(hasText: Bool) -> String {
        if chatClient.isQueueingPrompt {
            return AppText.queuePromptSubmitting
        }

        if chatClient.isStoppingResponse {
            return AppText.responseStopping
        }

        if chatClient.isLoading {
            return hasText ? AppText.queuePrompt : "Stop"
        }

        return "Send"
    }

    private func performComposerAction(keepFocusOnDesktop: Bool = true) {
        if chatClient.isLoading && hasComposerText {
            sendComposerInput()
        } else if chatClient.isLoading {
            #if !targetEnvironment(macCatalyst)
            collapseComposerFocus()
            #endif
            chatClient.abort()
        } else {
            #if targetEnvironment(macCatalyst)
            sendComposerInput()
            if keepFocusOnDesktop {
                isInputFocused = true
            }
            #else
            collapseComposerFocus()
            sendComposerInput()
            #endif
        }
    }

    private func handleImportedProviders(_ providers: [NSItemProvider], includePlainText: Bool) {
        guard !providers.isEmpty else { return }
        Task {
            let items = await ComposerItemImporter.extractItems(
                from: providers,
                includePlainText: includePlainText
            )
            guard !items.isEmpty else { return }
            await chatClient.importComposerItems(items)
            #if targetEnvironment(macCatalyst)
            isInputFocused = true
            #endif
        }
    }

    private func pasteFromGeneralPasteboard() {
        Task {
            let items = await ComposerItemImporter.extractFromGeneralPasteboard()
            guard !items.isEmpty else {
                chatClient.errorMessage = AppText.clipboardNothingAttachable
                return
            }
            await chatClient.importComposerItems(items)
            #if targetEnvironment(macCatalyst)
            isInputFocused = true
            #endif
        }
    }

    private func handleComposerKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        // Fast path: normal character typing never needs slash/skill picker
        // filtering or composer action checks.
        switch keyPress.key {
        case .downArrow, .upArrow, .tab, .return, .escape:
            break
        default:
            return .ignored
        }

        let sanitized = ComposerPasteExtractor.sanitizedInput(chatClient.inputText)
        let activeSlashQuery = slashQuery(for: sanitized)
        let showsCommands = selectedSlashAction == nil && activeSlashQuery != nil && chatClient.currentSession != nil

        if showsCommands {
            let actions = filteredSlashActions(for: activeSlashQuery)
            if !actions.isEmpty {
                switch keyPress.key {
                case .downArrow:
                    highlightedPickerIndex = (highlightedPickerIndex + 1) % actions.count
                    return .handled
                case .upArrow:
                    highlightedPickerIndex = (highlightedPickerIndex - 1 + actions.count) % actions.count
                    return .handled
                case .tab:
                    let index = min(max(highlightedPickerIndex, 0), actions.count - 1)
                    applySlashAction(actions[index])
                    return .handled
                case .return where keyPress.modifiers.isEmpty:
                    let index = min(max(highlightedPickerIndex, 0), actions.count - 1)
                    applySlashAction(actions[index])
                    return .handled
                case .escape:
                    chatClient.inputText = ""
                    return .handled
                default:
                    break
                }
            }
        } else if let activeSkillQuery = skillMentionQuery(for: sanitized),
                  chatClient.currentSession != nil {
            let skills = filteredSkills(for: activeSkillQuery)
            if !skills.isEmpty {
                switch keyPress.key {
                case .downArrow:
                    highlightedPickerIndex = (highlightedPickerIndex + 1) % skills.count
                    return .handled
                case .upArrow:
                    highlightedPickerIndex = (highlightedPickerIndex - 1 + skills.count) % skills.count
                    return .handled
                case .tab:
                    let index = min(max(highlightedPickerIndex, 0), skills.count - 1)
                    applySkillMention(skills[index])
                    return .handled
                case .return where keyPress.modifiers.isEmpty:
                    let index = min(max(highlightedPickerIndex, 0), skills.count - 1)
                    applySkillMention(skills[index])
                    return .handled
                case .escape:
                    chatClient.inputText = SkillMention.removingActiveQuery(from: chatClient.inputText)
                    return .handled
                default:
                    break
                }
            }
        }

        if keyPress.key == .escape, chatClient.isLoading, !chatClient.isStoppingResponse {
            chatClient.abort()
            return .handled
        }

        if keyPress.key == .return {
            let hasText = hasComposerText(sanitizedInput: sanitized)
            let isDisabled = isComposerActionDisabled(hasText: hasText)
            if keyPress.modifiers.contains(.command) {
                if !isDisabled, hasText {
                    performComposerAction(keepFocusOnDesktop: true)
                }
                return .handled
            }
            #if targetEnvironment(macCatalyst)
            if keyPress.modifiers.contains(.shift) || keyPress.modifiers.contains(.option) {
                return .ignored
            }
            if !isDisabled, hasText {
                performComposerAction(keepFocusOnDesktop: true)
            }
            return .handled
            #endif
        }

        return .ignored
    }

    private func sendComposerInput() {
        guard commitComposerChips() else { return }
        sendCurrentComposerInput()
    }

    /// Folds the slash command and skill chips into the text the chat client
    /// sends, returning false when there is nothing to send. If the client
    /// leaves that text in place, the skill mentions turn back into chips.
    private func commitComposerChips() -> Bool {
        guard selectedSlashAction != nil || !attachedSkills.isEmpty else {
            return hasComposerText
        }

        let composedText = composerSendText
        guard !composedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !chatClient.composerPastedSnippets.isEmpty
            || !chatClient.composerAttachments.isEmpty else {
            return false
        }

        chatClient.inputText = composedText
        selectedSlashAction = nil
        attachedSkills = []
        return true
    }

    private func sendCurrentComposerInput() {
        if chatClient.isLoading {
            chatClient.queuePrompt()
        } else {
            chatClient.send()
        }
    }

    private func composedSlashActionText(for action: WorkspaceSlashActionItem) -> String {
        let prompt = action.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments = BoundedTextInspection.trimOuterWhitespaceAndNewlines(
            ComposerPasteExtractor.sanitizedInput(chatClient.inputText)
        )

        guard !arguments.isEmpty else { return prompt }
        guard !prompt.isEmpty else { return arguments }
        return "\(prompt) \(arguments)"
    }

    private func removeSelectedSlashAction() {
        clearSelectedSlashAction()
        isInputFocused = true
    }

    private func clearSelectedSlashAction() {
        selectedSlashAction = nil
    }

    private func attachSkills(_ skills: [WorkspaceSkillItem]) {
        let newSkills = skills.filter { skill in !attachedSkills.contains { $0.id == skill.id } }
        guard !newSkills.isEmpty else { return }
        withAnimation(.snappy(duration: 0.2)) {
            attachedSkills.append(contentsOf: newSkills)
        }
    }

    private func removeAttachedSkill(_ skill: WorkspaceSkillItem) {
        withAnimation(.snappy(duration: 0.2)) {
            attachedSkills.removeAll { $0.id == skill.id }
        }
        isInputFocused = true
    }

    private func collapseComposerFocus() {
        isInputFocused = false
        onSetComposerExpanded(false)
    }

    private func slashCommandPicker(actions: [WorkspaceSlashActionItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if isLoadingCommands {
                HStack(spacing: 10) {
                    ProgressView()
                        .tint(isRetroChat ? RetroChatStyle.ink : Color.appAccent)

                    Text("Loading slash commands...")
                        .font(isRetroChat ? RetroChatStyle.bodyFont : .system(size: 14))
                        .foregroundStyle(secondaryTextColor)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            } else if availableSlashActions.isEmpty {
                Text("No slash actions available for this server.")
                    .font(isRetroChat ? RetroChatStyle.bodyFont : .system(size: 14))
                    .foregroundStyle(secondaryTextColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
            } else if actions.isEmpty {
                Text("No matching slash commands.")
                    .font(isRetroChat ? RetroChatStyle.bodyFont : .system(size: 14))
                    .foregroundStyle(secondaryTextColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        let currentHighlight = min(highlightedPickerIndex, max(actions.count - 1, 0))
                        ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                            let isHighlighted = index == currentHighlight
                            Button {
                                applySlashAction(action)
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    Image(systemName: symbol(for: action))
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(primaryTextColor)
                                        .frame(width: 22)
                                        .padding(.top, 2)

                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 8) {
                                            Text(commandDisplayTitle(action.title))
                                                .font(isRetroChat ? RetroChatStyle.bodyFont : .system(size: 17, weight: .semibold, design: .rounded))
                                                .foregroundStyle(primaryTextColor)

                                            Text(action.kind == .command ? "Command" : "Agent")
                                                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded))
                                                .foregroundStyle(secondaryTextColor)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .chatModeChipChrome(visualMode, usesGlassInStandardMode: false)
                                        }
                                        if !action.description.isEmpty {
                                            Text(action.description)
                                                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 14))
                                                .foregroundStyle(secondaryTextColor)
                                                .lineLimit(2)
                                        }
                                    }

                                    Spacer(minLength: 12)

                                    Text(action.prompt)
                                        .font(.system(size: 15, weight: .medium, design: .monospaced))
                                        .foregroundStyle(secondaryTextColor.opacity(0.8))
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)
                                .background(isHighlighted ? Color.appAccent.opacity(0.10) : Color.clear)
                                .macHoverHighlight(cornerRadius: 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if index < actions.count - 1 {
                                Divider()
                                    .overlay(isRetroChat ? RetroChatStyle.ink.opacity(0.6) : Color.clear)
                                    .padding(.leading, 50)
                            }
                        }
                    }
                }
                .frame(maxHeight: 252)
            }
        }
        .chatPopoverChrome(visualMode)
    }

    private func canSend(hasText: Bool) -> Bool {
        hasText &&
            !chatClient.isLoading &&
            !chatClient.isQueueingPrompt &&
            chatClient.currentSession != nil &&
            chatClient.pendingQuestion == nil &&
            chatClient.canCompose
    }

    private func canQueuePrompt(hasText: Bool) -> Bool {
        hasText &&
            chatClient.isLoading &&
            !chatClient.isStoppingResponse &&
            !chatClient.isQueueingPrompt &&
            chatClient.currentSession != nil &&
            chatClient.pendingQuestion == nil &&
            chatClient.canCompose
    }

    private var hasComposerText: Bool {
        hasComposerText(sanitizedInput: ComposerPasteExtractor.sanitizedInput(chatClient.inputText))
    }

    private func hasComposerText(sanitizedInput: String) -> Bool {
        if !chatClient.composerPastedSnippets.isEmpty
            || !chatClient.composerAttachments.isEmpty
            || selectedSlashAction != nil
            || !attachedSkills.isEmpty {
            return true
        }
        return BoundedTextInspection.hasNonWhitespace(sanitizedInput)
    }

    private var composerSendText: String {
        let sanitizedInput = ComposerPasteExtractor.sanitizedInput(chatClient.inputText)
        let text = selectedSlashAction.map(composedSlashActionText(for:)) ?? sanitizedInput
        guard !attachedSkills.isEmpty else { return text }

        return SkillMention.composing(
            BoundedTextInspection.trimOuterWhitespaceAndNewlines(text),
            mentioning: attachedSkills.map(\.id)
        )
    }

    private func slashQuery(for sanitizedInput: String) -> String? {
        guard selectedSlashAction == nil else { return nil }
        guard sanitizedInput.utf8.count <= 256, sanitizedInput.hasPrefix("/") else { return nil }

        let raw = String(sanitizedInput.dropFirst())
        if raw.contains(where: { $0.isWhitespace || $0.isNewline }) {
            return nil
        }

        return raw
    }

    private func filteredSlashActions(for slashQuery: String?) -> [WorkspaceSlashActionItem] {
        guard let slashQuery else { return [] }
        let query = slashQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return availableSlashActions }

        return availableSlashActions.filter { action in
            action.token.localizedCaseInsensitiveContains(query) ||
                action.title.localizedCaseInsensitiveContains(query) ||
                action.description.localizedCaseInsensitiveContains(query)
        }
    }

    private func skillMentionQuery(for sanitizedInput: String) -> String? {
        guard sanitizedInput.utf8.count <= 2_048,
              sanitizedInput.utf8.contains(UInt8(ascii: "@")) else { return nil }
        return SkillMention.activeQuery(in: sanitizedInput)
    }

    private func filteredSkills(for skillMentionQuery: String) -> [WorkspaceSkillItem] {
        let unattachedSkills = availableSkills.filter { skill in
            !attachedSkills.contains { $0.id == skill.id }
        }
        guard !skillMentionQuery.isEmpty else { return unattachedSkills }

        return unattachedSkills.filter { skill in
            skill.id.localizedCaseInsensitiveContains(skillMentionQuery) ||
                skill.name.localizedCaseInsensitiveContains(skillMentionQuery)
        }
    }

    private func applySkillMention(_ skill: WorkspaceSkillItem) {
        attachSkills([skill])
        chatClient.inputText = SkillMention.removingActiveQuery(from: chatClient.inputText)
        isInputFocused = true
    }

    private func applySlashAction(_ action: WorkspaceSlashActionItem) {
        selectedSlashAction = action
        chatClient.inputText = ""
        isInputFocused = true
    }

    private func handleComposerTextChange(_ rawNewValue: String) {
        if highlightedPickerIndex != 0 {
            highlightedPickerIndex = 0
        }
        let newValue = ComposerPasteExtractor.sanitizedInput(rawNewValue)
        if shouldClearSelectedSlashAction(forComposerText: newValue) {
            clearSelectedSlashAction()
        }

        guard newValue.utf8.count <= 2_048 else { return }

        if newValue.utf8.contains(UInt8(ascii: "@")) {
            if availableSkills.isEmpty, !isLoadingSkills, SkillMention.activeQuery(in: newValue) == "" {
                onLoadSkills()
            }
            convertFinishedSkillMentionsToChips(in: newValue)
        }

        guard selectedSlashAction == nil,
              newValue.hasPrefix("/"),
              !newValue.dropFirst().contains(where: { $0.isWhitespace || $0.isNewline }),
              availableSlashActions.isEmpty,
              !isLoadingCommands
        else {
            return
        }

        onLoadCommands()
    }

    /// Covers mentions typed out in full or put back by the chat client, such
    /// as a prompt restored after a failed queue.
    private func convertFinishedSkillMentionsToChips(in text: String) {
        guard !availableSkillIDs.isEmpty, text.utf8.count <= 2_048 else { return }
        let extracted = SkillMention.extractingCompletedMentions(from: text, skillIDs: availableSkillIDs)
        guard !extracted.skillIDs.isEmpty else { return }

        attachSkills(extracted.skillIDs.compactMap { id in availableSkills.first { $0.id == id } })
        chatClient.inputText = extracted.text
    }

    private func shouldClearSelectedSlashAction(forComposerText newValue: String) -> Bool {
        selectedSlashAction != nil &&
            !isInputFocused &&
            BoundedTextInspection.hasNonWhitespace(newValue)
    }

    private func commandDisplayTitle(_ title: String) -> String {
        title.replacingOccurrences(of: "/", with: "").replacingOccurrences(of: "-", with: " ").capitalized
    }

    private func symbol(for action: WorkspaceSlashActionItem) -> String {
        if action.kind == .agent {
            return "person.crop.circle.badge.sparkles"
        }

        switch action.token.lowercased() {
        case "undo":
            return "arrow.uturn.backward"
        case let id where id.contains("review"):
            return "ladybug"
        case let id where id.contains("status"):
            return "gauge.with.dots.needle.50percent"
        case let id where id.contains("share"):
            return "square.and.arrow.up"
        case let id where id.contains("model"):
            return "sparkles.rectangle.stack"
        default:
            return "command"
        }
    }
}

struct PermissionRequestSheet: View {
    static let defaultPresentationDetent: PresentationDetent = .fraction(0.5)

    let permission: OCPermissionRequest
    @Binding var selectedDetent: PresentationDetent
    private let initiallyConfirmsAllowAll: Bool
    private let onDefer: (() -> Void)?
    let onRespond: (OCPermissionReply) async -> Bool

    @State private var pendingReply: OCPermissionReply?
    @State private var confirmsAllowAll: Bool

    init(
        permission: OCPermissionRequest,
        selectedDetent: Binding<PresentationDetent>,
        initiallyConfirmsAllowAll: Bool = false,
        onDefer: (() -> Void)? = nil,
        onRespond: @escaping (OCPermissionReply) async -> Bool
    ) {
        let safePermission = Self.safeDisplayPermission(permission)
        let canOfferAllowAll = !safePermission.displayScopeWasTruncated

        self.permission = safePermission
        self._selectedDetent = selectedDetent
        self.initiallyConfirmsAllowAll = initiallyConfirmsAllowAll && canOfferAllowAll
        self.onDefer = onDefer
        self.onRespond = onRespond
        self._confirmsAllowAll = State(initialValue: initiallyConfirmsAllowAll && canOfferAllowAll)
    }

    static func presentationDetents(for permission: OCPermissionRequest) -> Set<PresentationDetent> {
        let safePermission = safeDisplayPermission(permission)
        var detents: Set<PresentationDetent> = [
            defaultPresentationDetent,
            .medium
        ]

        if !safePermission.displayScopeWasTruncated {
            detents.insert(.height(allowAllPresentationHeight(for: safePermission)))
        }

        return detents
    }

    static func offersAlwaysApproval(for permission: OCPermissionRequest) -> Bool {
        !safeDisplayPermission(permission).displayScopeWasTruncated
    }

    private static func safeDisplayPermission(_ permission: OCPermissionRequest) -> OCPermissionRequest {
        PermissionRequestDisplaySafety.sanitize(permission)
            ?? OCPermissionRequest(
                id: "invalid-permission",
                displayScopeWasTruncated: true
            )
    }

    private static func allowAllPresentationHeight(for permission: OCPermissionRequest) -> CGFloat {
        let visiblePatternCount = min(allowAllPatterns(for: permission).count, 4)
        let usesWildcardScope = allowAllPatterns(for: permission).contains("*")
        let patternListHeight: CGFloat = visiblePatternCount == 0
            ? 0
            : CGFloat(visiblePatternCount) * 41 + 24

        let baseHeight: CGFloat = usesWildcardScope ? 492 : 360
        return min(max(baseHeight + patternListHeight, usesWildcardScope ? 540 : 430), 620)
    }

    private static func allowAllDetent(for permission: OCPermissionRequest) -> PresentationDetent {
        .height(allowAllPresentationHeight(for: permission))
    }

    private static func allowAllPatterns(for permission: OCPermissionRequest) -> [String] {
        let candidates = [
            permission.save,
            permission.always,
            permission.resources,
            permission.patterns
        ]

        return candidates
            .first(where: { !$0.cleanedForDisplay.isEmpty })?
            .cleanedForDisplay ?? []
    }

    private var isResponding: Bool {
        pendingReply != nil
    }

    private var title: String {
        permission.title?.nilIfBlank ?? AppText.permissionRequired
    }

    private var detail: String {
        permission.description?.nilIfBlank ?? AppText.permissionFallback
    }

    private var toolName: String? {
        guard let tool = permission.toolDisplayName?.nilIfBlank, tool != title else { return nil }
        return tool
    }

    private var resourceSummary: String? {
        compactList(permission.resources, fallback: permission.patterns)
    }

    private var allowAllPatterns: [String] {
        Self.allowAllPatterns(for: permission)
    }

    private var hasWildcardAllowAllScope: Bool {
        allowAllPatterns.contains("*")
    }

    private var canOfferAllowAll: Bool {
        !permission.displayScopeWasTruncated
    }

    private var rawAllowAllPermissionKind: String? {
        toolName ?? permission.permission?.nilIfBlank ?? permission.action?.nilIfBlank
    }

    private var allowAllPermissionKind: String? {
        rawAllowAllPermissionKind.map { rawKind in
            let keepsOriginalCasing = rawKind.contains(" ") || rawKind.rangeOfCharacter(from: .uppercaseLetters) != nil
            return keepsOriginalCasing ? rawKind : rawKind.capitalized
        }
    }

    private var allowAllScopeTitle: String {
        if hasWildcardAllowAllScope {
            if let allowAllPermissionKind {
                return "Every future \(allowAllPermissionKind) permission prompt"
            }
            return "Every future permission prompt of this type"
        }

        if allowAllPatterns.isEmpty {
            return "Future matching permission requests"
        }

        return "Only requests matching these rules"
    }

    private var allowAllScopeDetail: String {
        if hasWildcardAllowAllScope {
            if let allowAllPermissionKind {
                return "OpenCode sent a wildcard rule. Future \(allowAllPermissionKind) permission prompts can be approved automatically until OpenCode is restarted."
            }
            return "OpenCode sent a wildcard rule. Future prompts of this type can be approved automatically until OpenCode is restarted."
        }

        return "OpenLens will auto-approve future permission prompts only when they match this scope, until OpenCode is restarted."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if confirmsAllowAll && canOfferAllowAll {
                allowAllConfirmation
            } else {
                permissionRequest
            }
        }
        .padding()
        .animation(.snappy(duration: 0.2), value: confirmsAllowAll)
        .background(Color.appBackground)
        .onAppear {
            if initiallyConfirmsAllowAll && canOfferAllowAll {
                selectedDetent = Self.allowAllDetent(for: permission)
            }
        }
    }

    private var permissionRequest: some View {
        VStack(alignment: .leading, spacing: 18) {
            header

            if detail != title {
                Text(detail)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.appSecondary)
                    .lineLimit(4)
            }

            metadata
            Spacer()
            actions
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            SurfaceIconTile(
                icon: "lock.shield",
                fill: Color.appWarning.opacity(0.14),
                foreground: Color.appWarning
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("Permission")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.appWarning)
                    .textCase(.uppercase)

                Text(title)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.appPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var allowAllConfirmation: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                SurfaceIconTile(
                    icon: "checkmark.shield",
                    fill: Color.appWarning.opacity(0.14),
                    foreground: Color.appWarning
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text("Always Allow")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.appWarning)
                        .textCase(.uppercase)

                    Text(AppText.allowAll)
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.appPrimary)
                }
            }

            Text(allowAllExplanation)
                .font(.system(size: 14))
                .foregroundStyle(Color.appSecondary)
                .fixedSize(horizontal: false, vertical: true)

            allowAllScopeCard

            HStack(spacing: 10) {
                permissionControlButton(
                    title: AppText.cancel,
                    systemImage: "chevron.left",
                    fill: Color.appTertiary,
                    foreground: Color.appPrimary
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        confirmsAllowAll = false
                        selectedDetent = Self.defaultPresentationDetent
                    }
                }

                permissionReplyButton(
                    title: AppText.allowAll,
                    systemImage: "checkmark.shield",
                    fill: Color.appWarning,
                    foreground: Color.appBackground,
                    reply: .always
                )
            }
        }
    }

    private var allowAllExplanation: String {
        if hasWildcardAllowAllScope {
            return "Use this only if you trust this agent to continue with this kind of action without asking again."
        }
        return "This keeps the current run moving without approving unrelated future actions."
    }

    private var allowAllScopeCard: some View {
        VStack(spacing: 0) {
            allowAllScopeRow(
                icon: hasWildcardAllowAllScope ? "exclamationmark.triangle" : "scope",
                title: allowAllScopeTitle,
                detail: allowAllScopeDetail,
                emphasis: hasWildcardAllowAllScope
            )

            if hasWildcardAllowAllScope {
                SurfaceDivider(leadingPadding: 28)
                allowAllScopeRow(
                    icon: "asterisk",
                    title: "Wildcard rule from OpenCode",
                    detail: "The raw rule is *, meaning all future prompts of this same type.",
                    emphasis: false
                )
            } else {
                ForEach(Array(allowAllPatterns.prefix(4).enumerated()), id: \.offset) { index, pattern in
                    SurfaceDivider(leadingPadding: 28)
                    allowAllScopeRow(
                        icon: "scope",
                        title: pattern,
                        detail: nil,
                        emphasis: false
                    )

                    if index == 3, allowAllPatterns.count > 4 {
                        SurfaceDivider(leadingPadding: 28)
                        allowAllScopeRow(
                            icon: "ellipsis",
                            title: "\(allowAllPatterns.count - 4) more matching rules",
                            detail: nil,
                            emphasis: false
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .background(Color.appTertiary.opacity(0.72), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func allowAllScopeRow(icon: String, title: String, detail: String?, emphasis: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(emphasis ? Color.appWarning : Color.appSecondary)
                .frame(width: 18)
                .padding(.top, detail == nil ? 0 : 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.appPrimary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.appSecondary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var metadata: some View {
        let rows = metadataRows

        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(spacing: 10) {
                        Image(systemName: row.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.appSecondary)
                            .frame(width: 18)

                        Text(row.value)
                            .font(.system(size: 13, weight: .medium, design: .rounded))
                            .foregroundStyle(Color.appPrimary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 10)

                    if index < rows.count - 1 {
                        SurfaceDivider(leadingPadding: 28)
                    }
                }
            }
            .padding(.horizontal, 12)
            .background(Color.appTertiary.opacity(0.72), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var metadataRows: [(icon: String, value: String)] {
        var rows: [(icon: String, value: String)] = []

        if let toolName {
            rows.append((icon: "wrench.and.screwdriver", value: toolName))
        }

        if let resourceSummary, resourceSummary != detail {
            rows.append((icon: "scope", value: resourceSummary))
        }

        return rows
    }

    private var actions: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                permissionReplyButton(
                    title: AppText.deny,
                    systemImage: "xmark",
                    fill: Color.appTertiary,
                    foreground: Color.appPrimary,
                    reply: .reject
                )

                permissionReplyButton(
                    title: AppText.allowOnce,
                    systemImage: "checkmark",
                    fill: Color.appAccent,
                    foreground: Color.appOnAccent,
                    reply: .once
                )
            }

            if canOfferAllowAll {
                permissionControlButton(
                    title: AppText.allowAll,
                    systemImage: "checkmark.shield",
                    fill: Color.appWarning.opacity(0.14),
                    foreground: Color.appWarning
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        confirmsAllowAll = true
                        selectedDetent = Self.allowAllDetent(for: permission)
                    }
                }
            }

            if let onDefer {
                Button(action: onDefer) {
                    Text("Decide Later")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.appSecondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isResponding)
                .accessibilityHint("Keeps the request pending and lets you use the rest of the app")
            }
        }
        .padding(.top, 2)
    }

    private func permissionReplyButton(
        title: String,
        systemImage: String,
        fill: Color,
        foreground: Color,
        reply: OCPermissionReply
    ) -> some View {
        permissionControlButton(
            title: title,
            systemImage: systemImage,
            fill: fill,
            foreground: foreground,
            isLoading: pendingReply == reply
        ) {
            Task {
                pendingReply = reply
                let didMovePastCurrentRequest = await onRespond(reply)
                if !didMovePastCurrentRequest {
                    pendingReply = nil
                }
            }
        }
    }

    private func permissionControlButton(
        title: String,
        systemImage: String,
        fill: Color,
        foreground: Color,
        isLoading: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
        } label: {
            HStack(spacing: 7) {
                if isLoading {
                    ProgressView()
                        .tint(foreground)
                        .controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .bold))
                }

                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(fill, in: Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isResponding)
    }

    private func compactList(_ values: [String], fallback: [String]) -> String? {
        let visibleValues = (values.isEmpty ? fallback : values)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !visibleValues.isEmpty else { return nil }

        let visiblePrefix = visibleValues.prefix(3).joined(separator: ", ")
        let hiddenCount = visibleValues.count - 3

        guard hiddenCount > 0 else { return visiblePrefix }
        return "\(visiblePrefix) +\(hiddenCount)"
    }
}

#Preview("Permission request") {
    PermissionRequestSheetPreviewHost()
}

#Preview("Always allow confirmation") {
    PermissionRequestSheetPreviewHost(initiallyConfirmsAllowAll: true)
}

private struct PermissionRequestSheetPreviewHost: View {
    @State private var isPresented = true
    @State private var chatClient = ChatClient(demoMode: true)
    @State private var connection = ConnectionManager()
    @State private var selectedDetent = PermissionRequestSheet.defaultPresentationDetent

    private let initiallyConfirmsAllowAll: Bool

    private let permission = OCPermissionRequest(
        id: "preview-permission",
        permission: "bash",
        patterns: ["git push origin feature/app-store-assets"],
        always: ["*"],
        description: "Push the screenshot branch to origin.",
        title: "Permission required",
        toolName: "bash"
    )

    init(initiallyConfirmsAllowAll: Bool = false) {
        self.initiallyConfirmsAllowAll = initiallyConfirmsAllowAll
    }

    var body: some View {
        NavigationStack {
            ChatView(chatClient: chatClient)
        }
        .environment(\.connection, connection)
        .task {
            connection.configureDemoState(projectName: "OpenLens", branch: "feature/permissions")
        }
        .sheet(isPresented: $isPresented) {
            PermissionRequestSheet(
                permission: permission,
                selectedDetent: $selectedDetent,
                initiallyConfirmsAllowAll: initiallyConfirmsAllowAll,
                onRespond: { _ in false }
            )
            .presentationDetents(
                PermissionRequestSheet.presentationDetents(for: permission),
                selection: $selectedDetent
            )
            .presentationBackground(Color.appBackground)
            .presentationContentInteraction(.resizes)
            .presentationDragIndicator(.visible)
            .interactiveDismissDisabled()
        }
    }
}

private extension Array where Element == String {
    var cleanedForDisplay: [String] {
        map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Lists the skills a v2 server can attach while an `@` mention is typed, the
/// way the OpenCode TUI does.
/// Lays out the composer like a token field: chips come first, wrapping onto
/// lines at least `lineHeight` tall, and the last subview, the text field,
/// takes the rest of the final line, or a line of its own when less than
/// `minimumFieldWidth` is left.
private struct ComposerTokenLayout: Layout {
    struct Cache {
        var width: CGFloat?
        var frames: [CGRect] = []
    }

    var spacing: CGFloat
    var minimumFieldWidth: CGFloat
    /// The field's single-line height, so chips centre on its first line.
    var lineHeight: CGFloat

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = nil
        cache.frames.removeAll(keepingCapacity: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard !subviews.isEmpty else { return .zero }

        // Fast path when no slash/skill chips are attached: avoid array
        // allocations and redundant TextKit re-measurement on every keystroke.
        if subviews.count == 1, let field = subviews.first {
            let finiteWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            let fieldSize = field.sizeThatFits(ProposedViewSize(width: finiteWidth, height: nil))
            return CGSize(
                width: proposal.width ?? fieldSize.width,
                height: fieldSize.height
            )
        }

        let computed = frames(for: subviews, width: proposal.width)
        cache.width = proposal.width
        cache.frames = computed
        var maxX: CGFloat = 0
        var maxY: CGFloat = 0
        for frame in computed {
            if frame.maxX > maxX { maxX = frame.maxX }
            if frame.maxY > maxY { maxY = frame.maxY }
        }
        return CGSize(
            width: proposal.width ?? maxX,
            height: maxY
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard !subviews.isEmpty else { return }

        if subviews.count == 1, let field = subviews.first {
            field.place(
                at: bounds.origin,
                proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
            )
            return
        }

        let computed: [CGRect]
        if cache.width == bounds.width, cache.frames.count == subviews.count {
            computed = cache.frames
        } else {
            computed = frames(for: subviews, width: bounds.width)
            cache.width = bounds.width
            cache.frames = computed
        }

        for (subview, frame) in zip(subviews, computed) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func frames(for subviews: Subviews, width: CGFloat?) -> [CGRect] {
        guard let field = subviews.last else { return [] }
        let availableWidth = width ?? .infinity
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var rowY: CGFloat = 0
        var rowHeight: CGFloat = 0

        func startRow() {
            rowY += rowHeight
            x = 0
            rowHeight = 0
        }

        for chip in subviews.dropLast() {
            var size = chip.sizeThatFits(.unspecified)
            size.width = min(size.width, availableWidth)
            if x > 0, x + size.width > availableWidth {
                startRow()
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: rowY + max(0, (lineHeight - size.height) / 2)), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height, lineHeight)
        }

        if x > 0, availableWidth - x < minimumFieldWidth {
            startRow()
        }

        let fieldWidth = availableWidth.isFinite ? availableWidth - x : nil
        let fieldSize = field.sizeThatFits(ProposedViewSize(width: fieldWidth, height: nil))
        frames.append(CGRect(x: x, y: rowY, width: fieldWidth ?? fieldSize.width, height: fieldSize.height))

        return frames
    }
}

private struct SkillMentionPicker: View {
    let skills: [WorkspaceSkillItem]
    var highlightedIndex: Int = 0
    let visualMode: ChatVisualMode
    let onSelect: (WorkspaceSkillItem) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(skills.enumerated()), id: \.element.id) { index, skill in
                    Button {
                        onSelect(skill)
                    } label: {
                        row(for: skill, isHighlighted: index == highlightedIndex)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Attach skill \(skill.id)")

                    if index < skills.count - 1 {
                        Divider()
                            .overlay(isRetroChat ? RetroChatStyle.ink.opacity(0.6) : Color.clear)
                            .padding(.leading, 50)
                    }
                }
            }
        }
        .frame(maxHeight: 252)
        .fixedSize(horizontal: false, vertical: true)
        .chatPopoverChrome(visualMode)
    }

    private func row(for skill: WorkspaceSkillItem, isHighlighted: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wand.and.sparkles")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(primaryTextColor)
                .frame(width: 22)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(skill.mention)
                        .font(isRetroChat ? RetroChatStyle.bodyFont : .system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(primaryTextColor)
                        .lineLimit(1)

                    Text("Skill")
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(secondaryTextColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .chatModeChipChrome(visualMode, usesGlassInStandardMode: false)
                }
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 14))
                        .foregroundStyle(secondaryTextColor)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(isHighlighted ? Color.appAccent.opacity(0.10) : Color.clear)
        .macHoverHighlight(cornerRadius: 8)
        .contentShape(Rectangle())
    }

    private var isRetroChat: Bool {
        visualMode.isRetro
    }

    private var primaryTextColor: Color {
        isRetroChat ? RetroChatStyle.ink : Color.appPrimary
    }

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }
}

private struct ResponseStatusSiriIndicator: View {
    let state: ChatResponseState
    let label: String
    var activityDetail: String? = nil
    var startDate: Date? = nil
    let icon: String
    let color: Color
    let isRetroChat: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var isAnimatedState: Bool {
        state == .generating || state == .stopping
    }

    private var showsTextLabel: Bool {
        state == .stopped || state == .failed
    }

    private var hasRichStatusMetadata: Bool {
        isAnimatedState && (activityDetail != nil || startDate != nil)
    }

    var body: some View {
        ZStack {
            capsuleBackground

            if isAnimatedState {
                HStack(spacing: 8) {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || scenePhase != .active)) { timeline in
                        animatedBars(time: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
                    }

                    if let detail = activityDetail {
                        Text(detail)
                            .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(isRetroChat ? RetroChatStyle.ink : Color.appPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: 190, alignment: .leading)
                    }

                    if let startDate {
                        ElapsedDurationText(startDate: startDate)
                            .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
                    }
                }
                .padding(.horizontal, hasRichStatusMetadata ? 12 : 0)
            } else if showsTextLabel {
                Text(label)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                    .contentTransition(.opacity)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(color)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .frame(minWidth: showsTextLabel ? 74 : 62)
        .frame(height: 34)
        .fixedSize(horizontal: true, vertical: false)
        .clipShape(Capsule(style: .continuous))
        .shadow(color: .black.opacity(isRetroChat ? 0 : 0.1), radius: 12, y: 5)
        .animation(.easeInOut(duration: 0.18), value: state)
    }

    @ViewBuilder
    private var capsuleBackground: some View {
        let palette = indicatorPalette

        ZStack {
            Capsule(style: .continuous)
                .fill(isRetroChat ? RetroChatStyle.paperWarm : Color.appSurface.opacity(0.86))

            if !isRetroChat {
                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: palette.map { $0.opacity(0.14) },
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .padding(.horizontal, 2)
                    .padding(.vertical, 2)
            }

            Capsule(style: .continuous)
                .strokeBorder(
                    isRetroChat ? RetroChatStyle.ink : Color.white.opacity(0.46),
                    lineWidth: isRetroChat ? 2 : 0.7
                )
        }
    }

    private func animatedBars(time: TimeInterval) -> some View {
        HStack(spacing: 4) {
            ForEach(0 ..< 5, id: \.self) { index in
                Capsule(style: .continuous)
                    .fill(barGradient(index: index))
                    .frame(width: 4, height: barHeight(index: index, time: time))
            }
        }
        .frame(height: 24, alignment: .center)
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        let speed = state == .stopping ? 6.2 : 4.7
        let phase = Double(index) * 0.74
        let wave = (sin(time * speed + phase) + 1) / 2
        let accent = (sin(time * (speed * 0.58) - phase) + 1) / 2
        return CGFloat(7 + (wave * 10) + (accent * 4))
    }

    private func barGradient(index: Int) -> LinearGradient {
        let palette = indicatorPalette
        return LinearGradient(
            colors: [
                palette[index % palette.count],
                palette[(index + 1) % palette.count]
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var indicatorPalette: [Color] {
        if isRetroChat {
            return [
                RetroChatStyle.blueAccent,
                RetroChatStyle.magentaAccent,
                RetroChatStyle.danger,
                RetroChatStyle.blueAccent
            ]
        }

        switch state {
        case .stopping:
            return [
                Color(red: 1.0, green: 0.54, blue: 0.16),
                Color(red: 1.0, green: 0.24, blue: 0.36),
                Color(red: 0.94, green: 0.24, blue: 0.78),
                Color(red: 1.0, green: 0.72, blue: 0.2)
            ]
        case .failed:
            return [.red, .orange]
        case .stopped:
            return [Color.appSecondary, Color.appPrimary]
        case .idle, .generating:
            return [
                Color(red: 0.16, green: 0.73, blue: 1.0),
                Color(red: 0.42, green: 0.38, blue: 1.0),
                Color(red: 0.96, green: 0.24, blue: 0.78),
                Color(red: 0.2, green: 0.86, blue: 0.56)
            ]
        }
    }
}

private struct ChatContextUsageRing: View {
    let summary: ChatClient.ContextUsageSummary

    @Environment(\.chatEasterEgg) private var chatEasterEgg

    private var tintColor: Color {
        if chatEasterEgg.visualMode.isRetro {
            return RetroChatStyle.magentaAccent
        }

        guard let usagePercent = summary.usagePercent else { return Color.appSecondary }

        switch usagePercent {
        case ..<70:
            return Color.appSecondary
        case ..<85:
            return .orange
        default:
            return .red
        }
    }

    private var progressValue: Double {
        guard let usagePercent = summary.usagePercent else { return 0 }
        return min(max(Double(usagePercent) / 100, 0), 1)
    }

    var body: some View {
        ZStack {
            if chatEasterEgg.visualMode.isRetro {
                Circle()
                    .fill(RetroChatStyle.paperWarm)
                    .shadow(color: RetroChatStyle.shadow.opacity(0.75), radius: 0, x: 2, y: 2)
            }

            Circle()
                .stroke(chatEasterEgg.visualMode.isRetro ? RetroChatStyle.ink.opacity(0.5) : Color.appSeparator.opacity(0.7), lineWidth: 3)

            Circle()
                .trim(from: 0, to: progressValue)
                .stroke(tintColor, style: StrokeStyle(lineWidth: 4, lineCap: chatEasterEgg.visualMode.isRetro ? .butt : .round))
                .rotationEffect(.degrees(-90))

            Text(summary.usagePercent == nil ? "?" : "%")
                .font(chatEasterEgg.visualMode.isRetro ? RetroChatStyle.smallFont : .system(size: 10, weight: .bold, design: .rounded))
                .foregroundStyle(chatEasterEgg.visualMode.isRetro ? RetroChatStyle.ink : Color.appPrimary)
        }
        .frame(width: 20, height: 20)
        .overlay {
            if chatEasterEgg.visualMode.isRetro {
                Circle()
                    .stroke(RetroChatStyle.ink, lineWidth: 1.5)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(AppText.showContextStatus)
    }

    private var accessibilityLabel: String {
        if summary.isApproximate {
            if let percent = summary.usagePercent {
                return "Approximate context usage, \(percent) percent, based on the last request"
            }
            return "Approximate context usage, \(summary.usedTokens) tokens, based on the last request"
        }
        if let usagePercent = summary.usagePercent,
           let limitTokens = summary.limitTokens,
           limitTokens > 0
        {
            return AppText.contextUsageLabel(usagePercent, usedTokens: summary.usedTokens, limitTokens: limitTokens)
        }

        return AppText.contextUsageLabel(summary.usedTokens)
    }

    private func format(_ value: Int) -> String {
        ChatView.integerFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

private struct ChatContextStatusSheet: View {
    let summary: ChatClient.ContextUsageSummary
    let visualMode: ChatVisualMode

    private var usedRatio: Double {
        guard let usagePercent = summary.usagePercent else { return 0 }
        return min(max(Double(usagePercent) / 100, 0), 1)
    }

    var body: some View {
        ZStack {
            sheetBackground
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Text("Status")
                    .font(isRetroChat ? RetroChatStyle.headerFont : .system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(primaryTextColor)
                    .padding(.vertical, 16)

                contextDetails

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .presentationBackground(isRetroChat ? RetroChatStyle.screenBottom : Color.appBackground)
    }

    private var isRetroChat: Bool {
        visualMode.isRetro
    }

    private var primaryTextColor: Color {
        isRetroChat ? RetroChatStyle.ink : Color.appPrimary
    }

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    private var contextProgressTint: Color {
        guard isRetroChat else { return Color.appPrimary.opacity(0.72) }
        guard let usagePercent = summary.usagePercent else { return RetroChatStyle.blueAccent }

        switch usagePercent {
        case ..<70:
            return RetroChatStyle.blueAccent
        case ..<85:
            return RetroChatStyle.magentaAccent
        default:
            return RetroChatStyle.danger
        }
    }

    @ViewBuilder
    private var sheetBackground: some View {
        if isRetroChat {
            RetroChatScreenBackground()
        } else {
            Color.appBackground
        }
    }

    @ViewBuilder
    private var contextDetails: some View {
        if isRetroChat {
            contextDetailsContent
                .padding(14)
                .modifier(RetroChatPanelChrome(fill: RetroChatStyle.paper, cornerRadius: 7, shadowOffset: 3))
        } else {
            contextDetailsContent
        }
    }

    private var contextDetailsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            contextUsageHeader

            contextProgressBar

            if let modelLabel = summary.modelLabel {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles.rectangle.stack")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(secondaryTextColor)
                    Text(modelLabel)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(secondaryTextColor)
                        .lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder
    private var contextUsageHeader: some View {
        if isRetroChat {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Context")
                        .font(RetroChatStyle.smallFont)
                        .foregroundStyle(secondaryTextColor)

                    Text(usageText)
                        .font(RetroChatStyle.bodyFont)
                        .foregroundStyle(primaryTextColor)

                    Spacer(minLength: 8)
                }

                Text(tokenDetailText)
                    .font(RetroChatStyle.smallFont)
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Context")
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(secondaryTextColor)

                Text(usageText)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(primaryTextColor)

                Spacer(minLength: 8)

                Text(tokenDetailText)
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
    }

    private var usageText: String {
        if let usagePercent = summary.usagePercent {
            return "\(usagePercent)% used"
        }
        return "\(format(summary.usedTokens)) used"
    }

    private var tokenDetailText: String {
        if let limitTokens = summary.limitTokens {
            return "(\(compactFormat(summary.usedTokens)) used / \(compactFormat(limitTokens)))"
        }
        return "(\(compactFormat(summary.usedTokens)) used)"
    }

    private var contextProgressBar: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: isRetroChat ? 2 : 4, style: .continuous)
                    .fill(isRetroChat ? RetroChatStyle.paperWarm : Color.appSeparator.opacity(0.65))
                    .frame(height: isRetroChat ? 10 : 8)
                    .overlay {
                        if isRetroChat {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .stroke(RetroChatStyle.ink, lineWidth: 1.5)
                        }
                    }

                if usedRatio > 0 {
                    RoundedRectangle(cornerRadius: isRetroChat ? 1 : 4, style: .continuous)
                        .fill(contextProgressTint)
                        .frame(
                            width: max(isRetroChat ? 8 : 12, proxy.size.width * usedRatio),
                            height: isRetroChat ? 10 : 8
                        )
                }
            }
        }
        .frame(height: isRetroChat ? 10 : 8)
    }

    private func format(_ value: Int) -> String {
        ChatView.integerFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private func compactFormat(_ value: Int) -> String {
        let number = Double(value)
        if number >= 1_000_000 {
            return String(format: "%.1fM", number / 1_000_000)
        }
        if number >= 1_000 {
            return String(format: "%.1fK", number / 1_000)
        }
        return format(value)
    }
}

private final class ChatScrollMetricsBox {
    var latestScrollState = ChatScrollState.initial
    var lastAutoScrollDate: Date = .distantPast
    var lastHandledContentVersion: UInt?
}

private struct ChatMessagesListView: View {
    @Bindable var chatClient: ChatClient
    let expectedSessionID: String?
    let jumpToLatestRequest: UInt

    @Environment(\.chatEasterEgg) private var chatEasterEgg
    @AppStorage("showThinking") private var showThinking: Bool = true

    @State private var scrollMetrics = ChatScrollMetricsBox()
    @State private var followLatest = true
    @State private var scrollInteraction = ChatScrollInteraction.idle
    @State private var isPastScrollVisibilityThreshold = false
    @State private var pendingForcedScroll = false
    @State private var paginationRestoreAnchorID: String?
    @State private var timelineItems: [ChatTimelineItem]

    private let bottomAnchorID = "bottom"
    private let streamingScrollInterval: TimeInterval = 0.18
    private let settledBottomTolerance: CGFloat = 8
    private let scrollToBottomVisibilityThreshold: CGFloat = 56

    init(chatClient: ChatClient, expectedSessionID: String? = nil, jumpToLatestRequest: UInt = 0) {
        self.expectedSessionID = expectedSessionID
        self.jumpToLatestRequest = jumpToLatestRequest
        self._chatClient = Bindable(wrappedValue: chatClient)
        let showsThinking = UserDefaults.standard.object(forKey: "showThinking") as? Bool ?? true
        let isBound = expectedSessionID == nil || chatClient.currentSession?.id == expectedSessionID
        self._timelineItems = State(
            initialValue: isBound ? chatClient.timelineItems(showsThinking: showsThinking) : []
        )
    }

    private var isBoundToExpectedSession: Bool {
        guard let expectedSessionID else { return true }
        return chatClient.currentSession?.id == expectedSessionID
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    Color.clear.frame(height: isRetroChat ? 150 : 12)

                    LazyVStack(alignment: .leading, spacing: isRetroChat ? 13 : 16) {
                        if !isBoundToExpectedSession
                            || (!chatClient.isStreamSynchronized
                                && timelineItems.isEmpty
                                && chatClient.queuedPrompts.isEmpty) {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading conversation…")
                                    .font(.subheadline)
                                    .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else if !chatClient.isStreamSynchronized,
                                  !timelineItems.isEmpty,
                                  !chatClient.isLoading {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Syncing latest messages…")
                                    .font(.caption)
                                    .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color.appSurface.opacity(0.9), in: Capsule())
                            .overlay {
                                Capsule()
                                    .stroke(Color.appSeparator.opacity(0.7), lineWidth: 0.75)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 2)
                            .transition(.opacity)
                        } else if isBoundToExpectedSession,
                                  chatClient.isStreamSynchronized,
                                  chatClient.currentSession != nil,
                                  timelineItems.isEmpty,
                                  chatClient.queuedPrompts.isEmpty,
                                  !chatClient.isLoading,
                                  chatClient.canCompose {
                            emptyChatQuickStartCard
                        }

                        if isBoundToExpectedSession {
                            if chatClient.hasEarlierMessages {
                                Button {
                                    loadEarlierMessages(using: proxy)
                                } label: {
                                    Text(chatClient.contextEntries.isEmpty ? "Load earlier messages" : "Load earlier history")
                                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 14, weight: .medium))
                                        .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : .secondary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .ifRetroPanel(isRetroChat)
                                }
                            }

                            ForEach(timelineItems) { item in
                                timelineRow(item)
                            }

                            ChatPendingActivityStatusRow(
                                chatClient: chatClient,
                                isRetroChat: isRetroChat
                            )

                            let queuePositions = QueuedPrompt.queuePositions(chatClient.queuedPrompts)
                            ForEach(chatClient.queuedPrompts) { prompt in
                                QueuedPromptBubbleView(
                                    prompt: prompt,
                                    position: queuePositions[prompt.id] ?? 0
                                )
                                .environment(chatClient)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                    }
                    .padding(.horizontal, isRetroChat ? 12 : 16)
                    #if targetEnvironment(macCatalyst)
                    .frame(maxWidth: 920)
                    .frame(maxWidth: .infinity)
                    #endif
                    .animation(.easeOut(duration: 0.22), value: chatClient.queuedPrompts)
                    #if !targetEnvironment(macCatalyst)
                    // Any tap gesture on an ancestor of a `Text` disables the
                    // links inside it. Keyboard dismissal therefore lives on a
                    // background layer that only receives taps on empty space.
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            }
                    }
                    #endif

                    Color.clear
                        .frame(height: 17)
                        .id(bottomAnchorID)
                        .padding(.horizontal, 16)

                    ChatStreamingAutoFollowObserver(
                        chatClient: chatClient,
                        proxy: proxy,
                        bottomAnchorID: bottomAnchorID,
                        minimumInterval: streamingScrollInterval,
                        settledBottomTolerance: settledBottomTolerance,
                        followLatest: $followLatest,
                        scrollInteraction: $scrollInteraction,
                        scrollMetrics: scrollMetrics
                    )
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                }
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: ChatScrollState.self) { geometry in
                    ChatScrollPolicy.state(
                        contentHeight: geometry.contentSize.height,
                        containerHeight: geometry.containerSize.height,
                        contentOffsetY: geometry.contentOffset.y,
                        topInset: geometry.contentInsets.top,
                        bottomInset: geometry.contentInsets.bottom,
                        settledBottomTolerance: settledBottomTolerance,
                        visibilityThreshold: scrollToBottomVisibilityThreshold
                    )
                } action: { _, state in
                    scrollMetrics.latestScrollState = state
                    if isPastScrollVisibilityThreshold != state.isPastVisibilityThreshold {
                        isPastScrollVisibilityThreshold = state.isPastVisibilityThreshold
                    }
                }
                .onScrollPhaseChange { _, newPhase, context in
                    let state = ChatScrollPolicy.state(
                        contentHeight: context.geometry.contentSize.height,
                        containerHeight: context.geometry.containerSize.height,
                        contentOffsetY: context.geometry.contentOffset.y,
                        topInset: context.geometry.contentInsets.top,
                        bottomInset: context.geometry.contentInsets.bottom,
                        settledBottomTolerance: settledBottomTolerance,
                        visibilityThreshold: scrollToBottomVisibilityThreshold
                    )
                    scrollMetrics.latestScrollState = state
                    if isPastScrollVisibilityThreshold != state.isPastVisibilityThreshold {
                        isPastScrollVisibilityThreshold = state.isPastVisibilityThreshold
                    }
                    handleScrollPhaseChange(
                        newPhase,
                        state: state,
                        using: proxy
                    )
                }
                .onChange(of: chatClient.scrollAnchor) {
                    requestForcedScrollToBottom(using: proxy)
                }
                .onChange(of: jumpToLatestRequest) {
                    followLatest = true
                    paginationRestoreAnchorID = nil
                    requestForcedScrollToBottom(using: proxy)
                }
                .refreshable {
                    guard !chatClient.isOfflinePreviewMode else { return }
                    await chatClient.refreshCurrentSessionFromServer()
                }
                .scrollDismissesKeyboard(.interactively)

                if showsScrollToBottomButton {
                    Button {
                        guard scrollInteraction.allowsProgrammaticScroll else { return }
                        pendingForcedScroll = false
                        paginationRestoreAnchorID = nil
                        scrollToBottom(
                            using: proxy,
                            animated: ChatScrollPolicy.shouldAnimateManualScroll(isLoading: chatClient.isLoading),
                            now: Date(),
                            forceFollowLatest: true
                        )
                    } label: {
                        scrollToBottomLabel
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 20)
                    .padding(.bottom, 16)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .accessibilityLabel("Scroll to latest message")
                }
            }
            .animation(.easeOut(duration: 0.18), value: showsScrollToBottomButton)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: rebuildTimeline)
        .onChange(of: chatClient.timelineVersion) { _, _ in
            rebuildTimeline()
        }
        .onChange(of: chatClient.currentSession?.id) { _, _ in
            rebuildTimeline()
        }
        .onChange(of: showThinking) { _, _ in
            rebuildTimeline()
        }
    }

    private var isRetroChat: Bool {
        chatEasterEgg.visualMode.isRetro
    }

#if DEBUG
    private static let logsStressTimelineRebuilds = ProcessInfo.processInfo.arguments.contains("CHAT_STREAM_STRESS_MODE")
#endif

    private func rebuildTimeline() {
        guard isBoundToExpectedSession else {
            if !timelineItems.isEmpty { timelineItems = [] }
            return
        }
        timelineItems = chatClient.timelineItems(showsThinking: showThinking)
#if DEBUG
        if Self.logsStressTimelineRebuilds {
            print(
                "CHAT_STRESS_TIMELINE_REBUILD displayed=\(chatClient.displayedMessages.count) "
                    + "items=\(timelineItems.count) version=\(chatClient.timelineVersion)"
            )
        }
#endif
    }

    private var emptyChatQuickStartCard: some View {
        let suggestions = [
            "Summarize this repository and recent changes",
            "Check git status and any failing tests",
            "Review open diffs and suggest improvements"
        ]
        return VStack(alignment: .leading, spacing: 10) {
            Text("Quick start")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
                .textCase(.uppercase)

            ForEach(suggestions, id: \.self) { prompt in
                Button {
                    chatClient.inputText = prompt
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.appAccent)
                        Text(prompt)
                            .font(.subheadline)
                            .foregroundStyle(isRetroChat ? RetroChatStyle.ink : Color.appPrimary)
                            .multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .font(.caption)
                            .foregroundStyle(Color.appSecondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.appSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.appSeparator, lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 16)
    }

    private func isUnfinishedRunningAssistantTail(_ message: ChatMessage) -> Bool {
        chatClient.isLoading
            && chatClient.displayedMessages.last?.id == message.id
            && (message.finish == nil || message.finish?.isEmpty == true)
    }

    @ViewBuilder
    private func timelineRow(_ item: ChatTimelineItem) -> some View {
        switch item.content {
        case .context(let entry):
            SessionContextTimelineRow(entry: entry, initiallyExpanded: ScreenshotFixtures.expandsContextDetails)
        case .message(let message):
            VStack(alignment: .leading, spacing: 4) {
                MessageBubbleView(
                    message: message,
                    submissionState: message.role == .user
                        ? chatClient.promptSubmissionState(forMessageID: message.id)
                        : nil,
                    onReuseInComposer: chatClient.canCompose ? { text in
                        chatClient.reuseTextInComposer(text)
                    } : nil,
                    onUndo: chatClient.canUndo(message) ? {
                        Task { await chatClient.undo(message) }
                    } : nil
                )
                if message.role == .assistant,
                   !message.isStreaming,
                   !isUnfinishedRunningAssistantTail(message),
                   !message.content.isEmpty {
                    MessageActionsBar(
                        message: message,
                        isRetroChat: isRetroChat,
                        onReuseInComposer: chatClient.canCompose ? { text in
                            chatClient.reuseTextInComposer(text)
                        } : nil
                    )
                }
            }
        case .assistantSegment(let message, let segment):
            VStack(alignment: .leading, spacing: 4) {
                AssistantSegmentTimelineRow(
                    message: message,
                    segmentID: segment.id,
                    animatesSubagentStatus: item.animatesSubagentStatus,
                    onReuseInComposer: chatClient.canCompose ? { text in
                        chatClient.reuseTextInComposer(text)
                    } : nil
                )
                // One always-visible action row under the finished reply, so
                // copy and share never depend on a long-press landing right.
                if !message.isStreaming,
                   !isUnfinishedRunningAssistantTail(message),
                   message.assistantSegments.last?.id == segment.id,
                   !message.content.isEmpty {
                    MessageActionsBar(
                        message: message,
                        isRetroChat: isRetroChat,
                        onReuseInComposer: chatClient.canCompose ? { text in
                            chatClient.reuseTextInComposer(text)
                        } : nil
                    )
                }
            }
        case .streamingAssistantText(let message, let projection):
            MessageBubbleView(
                message: message,
                assistantSegments: [],
                streamingText: projection
            )
        case .turnFileChanges(let message):
            TurnFileChangesTimelineRow(chatClient: chatClient, message: message)
        }
    }

    @ViewBuilder
    private var scrollToBottomLabel: some View {
        if isRetroChat {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(RetroChatStyle.paperWarm)
                RetroChatDoubleBorder(cornerRadius: 6)
                Image(systemName: "arrow.down")
                    .font(.system(size: 18, weight: .black, design: .monospaced))
                    .foregroundStyle(RetroChatStyle.ink)
            }
            .frame(width: 42, height: 42)
        } else {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 34))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.appOnAccent, Color.appAccent)
        }
    }

    private func scrollToBottom(
        using proxy: ScrollViewProxy,
        animated: Bool,
        now: Date,
        forceFollowLatest: Bool = false
    ) {
        if forceFollowLatest {
            followLatest = true
        }

        scrollMetrics.lastAutoScrollDate = now
        ChatStreamInstrumentation.recordScrollToBottom()

        if animated {
            withAnimation(.smooth(duration: streamingScrollInterval, extraBounce: 0)) {
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        }
    }

    private func requestForcedScrollToBottom(using proxy: ScrollViewProxy) {
        guard followLatest else {
            pendingForcedScroll = false
            return
        }

        guard ChatScrollPolicy.shouldPerformProgrammaticScroll(
            interaction: scrollInteraction
        ) else {
            pendingForcedScroll = true
            return
        }

        pendingForcedScroll = false
        paginationRestoreAnchorID = nil
        scrollToBottom(
            using: proxy,
            animated: false,
            now: Date(),
            forceFollowLatest: true
        )
    }

    private func handleScrollPhaseChange(
        _ phase: ScrollPhase,
        state: ChatScrollState,
        using proxy: ScrollViewProxy
    ) {
        let interaction = ChatScrollPolicy.interaction(for: phase)
        scrollInteraction = interaction
        followLatest = ChatScrollPolicy.updatedFollowLatest(
            currentValue: followLatest,
            interaction: interaction,
            isAtBottom: state.isAtBottom
        )

        if interaction.isUserControlled {
            // User intent wins immediately, before the drag has moved far
            // enough for geometry thresholds to change.
            return
        }

        guard interaction == .idle else { return }

        if pendingForcedScroll {
            requestForcedScrollToBottom(using: proxy)
            return
        }

        if let anchorID = paginationRestoreAnchorID {
            restorePositionAfterLoadingEarlierMessages(
                anchorID: anchorID,
                using: proxy
            )
        }
    }

    private func loadEarlierMessages(using proxy: ScrollViewProxy) {
        guard ChatScrollPolicy.shouldLoadEarlierMessages(
            hasEarlierMessages: chatClient.hasEarlierMessages,
            interaction: scrollInteraction,
            hasPendingRestoration: paginationRestoreAnchorID != nil
        ), let anchorID = timelineItems.first?.id else { return }

        paginationRestoreAnchorID = anchorID
        chatClient.loadEarlierMessages()
        restorePositionAfterLoadingEarlierMessages(
            anchorID: anchorID,
            using: proxy
        )
    }

    private func restorePositionAfterLoadingEarlierMessages(
        anchorID: String,
        using proxy: ScrollViewProxy
    ) {
        Task { @MainActor in
            // Give the rebuilt LazyVStack one layout pass before restoring the
            // first item that was visible before older messages were prepended.
            try? await Task.sleep(for: .milliseconds(32))
            guard paginationRestoreAnchorID == anchorID,
                  scrollInteraction.allowsProgrammaticScroll else { return }

            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                proxy.scrollTo(anchorID, anchor: .top)
            }
            paginationRestoreAnchorID = nil
        }
    }

    private var showsScrollToBottomButton: Bool {
        guard !timelineItems.isEmpty else { return false }
        return ChatScrollPolicy.shouldShowScrollToLatest(
            followLatest: followLatest,
            isPastVisibilityThreshold: isPastScrollVisibilityThreshold
        )
    }
}

private struct QueuedPromptBubbleView: View {
    let prompt: QueuedPrompt
    let position: Int

    @Environment(\.openLensTheme) private var theme
    @Environment(\.chatEasterEgg) private var chatEasterEgg
    @Environment(ChatClient.self) private var chatClient
    @State private var showFullReader = false
    @State private var gallerySelection: ChatImageGallerySelection?

    var body: some View {
        let presentation = UserMessagePresentation.makeQueuedPreview(for: bodyText)

        HStack(alignment: .bottom, spacing: isRetroChat ? 6 : 8) {
            Spacer(minLength: isRetroChat ? 42 : 64)

            VStack(alignment: .trailing, spacing: 6) {
                let images = prompt.attachments.compactMap(\.image)
                if !images.isEmpty {
                    let imageItems = images.map(ChatImageItem.fromPromptImage)
                    HStack(spacing: 6) {
                        ForEach(Array(zip(images, imageItems)), id: \.0.id) { image, item in
                            Button {
                                gallerySelection = ChatImageGallerySelection(items: imageItems, initialItemID: item.id)
                            } label: {
                                PromptImageThumbnail(
                                    cacheKey: image.id,
                                    source: .data(image.data),
                                    side: 64,
                                    showsZoomBadge: true
                                )
                            }
                            .buttonStyle(.plain)
                            .chatImageContextMenu(item: item) {
                                gallerySelection = ChatImageGallerySelection(items: imageItems, initialItemID: item.id)
                            }
                            .accessibilityLabel(item.title)
                            .accessibilityHint(AppText.imageViewAndZoom)
                        }
                    }
                    .adaptiveImageViewerPresentation(selection: $gallerySelection)
                }
                ForEach(prompt.attachments) { attachment in
                    switch attachment {
                    case .image:
                        EmptyView()
                    case let .textFile(file):
                        PromptAttachmentChip(title: file.name, kind: .textFile)
                    case let .serverFile(reference):
                        PromptAttachmentChip(title: reference.displayName, kind: .serverFile)
                    }
                }
                ForEach(prompt.fileNames, id: \.self) { name in
                    PromptAttachmentChip(title: name, kind: .serverFile)
                }

                if let kindTitle {
                    Text(kindTitle)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .semibold))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : .secondary)
                        .padding(.trailing, 4)
                }

                queuedBubbleContent(for: presentation)
                    .padding(.horizontal, isRetroChat ? 14 : 16)
                    .padding(.vertical, isRetroChat ? 10 : 11)
                    .background {
                        RoundedRectangle(cornerRadius: isRetroChat ? 7 : theme.radius.card, style: .continuous)
                            .fill(isRetroChat ? RetroChatStyle.paperWarm : Color.appAccent.opacity(0.10))
                            .shadow(
                                color: isRetroChat ? RetroChatStyle.shadow : .clear,
                                radius: 0,
                                x: isRetroChat ? 3 : 0,
                                y: isRetroChat ? 3 : 0
                            )
                    }
                    .overlay {
                        if isRetroChat {
                            RetroChatDoubleBorder(cornerRadius: 7)
                        } else {
                            RoundedRectangle(cornerRadius: theme.radius.card, style: .continuous)
                                .strokeBorder(
                                    Color.appAccent.opacity(0.48),
                                    style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                                )
                        }
                    }

                HStack(spacing: 5) {
                    statusIcon
                        .accessibilityHidden(true)
                    Text(statusText)
                    if chatClient.queuedPromptMutationID == prompt.id {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel(AppText.updatingQueuedPrompt)
                    } else if chatClient.supportsQueuedPromptActions(prompt) {
                        promptActions
                    }
                }
                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(isRetroChat ? RetroChatStyle.magentaAccent : Color.appAccent)
                .padding(.trailing, 4)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var promptActions: some View {
        Menu {
            if chatClient.canSteerQueuedPrompt(prompt) {
                Button(AppText.promoteQueuedPrompt, systemImage: "arrow.up.forward") {
                    Task { await chatClient.steerQueuedPrompt(prompt) }
                }
            }
            Button(AppText.cancelQueuedPrompt, systemImage: "xmark", role: .destructive) {
                Task { await chatClient.cancelQueuedPrompt(prompt) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!chatClient.canCancelQueuedPrompt(prompt))
        .accessibilityLabel(AppText.queuedPromptActions)
        .accessibilityIdentifier("queuedPromptActions-\(prompt.messageID)")
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch prompt.state {
        case .submitting:
            ProgressView()
                .controlSize(.mini)
                .tint(isRetroChat ? RetroChatStyle.magentaAccent : Color.appAccent)
        case .queued:
            Image(systemName: "clock.fill")
                .font(.system(size: 10, weight: .semibold))
        }
    }

    private var statusText: String {
        switch prompt.state {
        case .submitting:
            AppText.queuePromptSubmitting
        case .queued where prompt.delivery == .steer:
            "\(AppText.queuePromptQueued) · \(AppText.queuePromptSteers)"
        case .queued where position == 1:
            "\(AppText.queuePromptQueued) · \(AppText.queuePromptRunsNext)"
        case .queued:
            "\(AppText.queuePromptQueued) · \(AppText.queuePromptPosition(position))"
        }
    }

    /// Labels entries that are not plain prompts.
    private var kindTitle: String? {
        switch prompt.kind {
        case .user, .compaction, .move:
            nil
        case let .synthetic(description):
            description?.nilIfBlank ?? AppText.queuedSyntheticDefault
        }
    }

    private var bodyText: String {
        switch prompt.kind {
        case .user, .synthetic:
            prompt.text
        case .compaction:
            AppText.queuedCompaction
        case let .move(directory):
            AppText.queuedMove(to: directory)
        }
    }

    @ViewBuilder
    private func queuedBubbleContent(for presentation: UserMessagePresentation.Mode) -> some View {
        let chipStyle: SkillChipStyle = isRetroChat ? .retro : .standard(.appAccent)
        let textFont: Font = isRetroChat ? RetroChatStyle.bodyFont : .system(size: 16)
        let textColor: Color = isRetroChat ? RetroChatStyle.ink : Color.appPrimary

        switch presentation {
        case .full(let shortText):
            TableAwareTextView(text: shortText, usesRetroTypography: isRetroChat) { prose in
                SkillMentionText(text: prose, chipStyle: chipStyle)
                    .font(textFont)
                    .foregroundStyle(textColor)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([kindTitle, shortText].compactMap { $0 }.joined(separator: ". "))

        case let .collapsible(preview, metrics, _):
            VStack(alignment: .leading, spacing: 8) {
                SkillMentionText(text: preview, chipStyle: chipStyle)
                    .font(textFont)
                    .foregroundStyle(textColor)
                    .lineLimit(UserMessagePresentation.queuedPreviewLineLimit)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    Label(metrics.summaryLabel, systemImage: "doc.text")
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button {
                        showFullReader = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("Read full")
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.blueAccent : Color.appAccent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel([kindTitle, preview, metrics.summaryLabel].compactMap { $0 }.joined(separator: ". "))
            .sheet(isPresented: $showFullReader) {
                SelectableTextSheet(
                    text: bodyText,
                    title: "Queued Prompt",
                    subtitle: metrics.summaryLabel
                )
            }
        }
    }

    private var isRetroChat: Bool {
        chatEasterEgg.visualMode.isRetro
    }
}

/// Compact icon row under a finished assistant reply: copy, share, select,
/// reuse. Uses the materialized `content` so it never joins chunks on main.
private struct MessageActionsBar: View {
    let message: ChatMessage
    let isRetroChat: Bool
    let onReuseInComposer: ((String) -> Void)?

    private struct SelectableText: Identifiable {
        let id = UUID()
        let text: String
    }

    @State private var didCopy = false
    @State private var selectableText: SelectableText?

    private var tint: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    var body: some View {
        HStack(spacing: 2) {
            actionButton(
                systemImage: didCopy ? "checkmark" : "doc.on.doc",
                label: didCopy ? "Copied" : AppText.copyMessage,
                tint: didCopy ? .green : tint
            ) {
                UIPasteboard.general.string = message.content
                didCopy = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.4))
                    didCopy = false
                }
            }

            ShareLink(item: message.content) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(tint)
                    .frame(width: 32, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Share message")

            actionButton(systemImage: "text.cursor", label: "Select Text", tint: tint) {
                selectableText = SelectableText(text: message.content)
            }

            if let onReuseInComposer {
                actionButton(systemImage: "arrow.up.doc", label: "Reuse in Composer", tint: tint) {
                    onReuseInComposer(message.content)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, isRetroChat ? 8 : 2)
        .sheet(item: $selectableText) { item in
            SelectableTextSheet(
                text: item.text,
                onReuseInComposer: onReuseInComposer
            )
        }
    }

    private func actionButton(systemImage: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 32, height: 28)
                .macHoverHighlight(cornerRadius: 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Isolated observation subtree for the pre-stream "Agent is working…" status
/// so `currentActivity.currentLabel` updates never invalidate `ChatMessagesListView`.
private struct ChatPendingActivityStatusRow: View {
    let chatClient: ChatClient
    let isRetroChat: Bool

    var body: some View {
        if chatClient.isLoading, chatClient.pendingAssistantMessage == nil {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(chatClient.currentActivity?.currentLabel ?? "Agent is working…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
            }
            .padding(.vertical, 6)
        }
    }
}

/// The flattened timeline keeps a stable segment identity, while the row reads
/// the current value directly from its observable message. A tool status change
/// therefore invalidates only this row instead of rebuilding the entire chat
/// timeline to replace a copied `AssistantSegment` value.
private struct AssistantSegmentTimelineRow: View {
    let message: ChatMessage
    let segmentID: String
    let animatesSubagentStatus: Bool
    var onReuseInComposer: ((String) -> Void)? = nil

    var body: some View {
        if let segment = message.assistantSegment(withID: segmentID) {
            MessageBubbleView(
                message: message,
                assistantSegments: [segment],
                animatesSubagentStatus: animatesSubagentStatus,
                onReuseInComposer: onReuseInComposer
            )
        }
    }
}

/// A deliberately tiny observation subtree for stream ticks. It keeps
/// auto-follow responsive without causing the parent list to materialize its
/// complete timeline again for each text-buffer flush.
private struct ChatStreamingAutoFollowObserver: View {
    @Bindable var chatClient: ChatClient

    let proxy: ScrollViewProxy
    let bottomAnchorID: String
    let minimumInterval: TimeInterval
    let settledBottomTolerance: CGFloat
    @Binding var followLatest: Bool
    @Binding var scrollInteraction: ChatScrollInteraction
    let scrollMetrics: ChatScrollMetricsBox

    var body: some View {
        Color.clear
            .task(id: chatClient.contentVersion) {
                let contentVersion = chatClient.contentVersion
                guard scrollMetrics.lastHandledContentVersion != nil else {
                    scrollMetrics.lastHandledContentVersion = contentVersion
                    return
                }

                // Coalesce a burst and let the new row height reach the scroll
                // geometry before deciding whether any movement is necessary.
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled else { return }

                let now = Date()
                let currentScroll = scrollMetrics.latestScrollState
                let shouldAutoFollow = ChatScrollPolicy.shouldAutoFollow(
                    isLoading: chatClient.isLoading,
                    followLatest: followLatest,
                    interaction: scrollInteraction,
                    bottomDistance: currentScroll.bottomDistance,
                    bottomOverscroll: currentScroll.bottomOverscroll,
                    settledBottomTolerance: settledBottomTolerance,
                    contentVersion: contentVersion,
                    lastHandledContentVersion: scrollMetrics.lastHandledContentVersion,
                    now: now,
                    lastAutoScrollDate: scrollMetrics.lastAutoScrollDate,
                    minimumInterval: minimumInterval
                )
                scrollMetrics.lastHandledContentVersion = contentVersion
                guard shouldAutoFollow else { return }

                scrollMetrics.lastAutoScrollDate = now
                ChatStreamInstrumentation.recordScrollToBottom()
                // A stream emits many small content updates. Scrolling them
                // with a fresh animation every ~180 ms keeps the scroll view
                // in perpetual layout/animation work and can amplify a busy
                // transcript into visible hitching. Auto-follow is therefore
                // deliberately immediate; the explicit user action remains
                // the only animated scroll path.
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                }
            }
    }
}

struct ChatScrollState: Equatable {
    var bottomDistance: CGFloat
    var bottomOverscroll: CGFloat
    var isAtBottom: Bool
    var isPastVisibilityThreshold: Bool

    static let initial = ChatScrollState(
        bottomDistance: .infinity,
        bottomOverscroll: 0,
        isAtBottom: false,
        isPastVisibilityThreshold: false
    )
}

enum ChatScrollInteraction: Equatable {
    case idle
    case userControlled
    case programmatic

    var isUserControlled: Bool {
        self == .userControlled
    }

    var allowsProgrammaticScroll: Bool {
        self == .idle
    }
}

enum ChatScrollPolicy {
    static func bottomMetrics(
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        contentOffsetY: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> (distance: CGFloat, overscroll: CGFloat) {
        let minimumOffset = -topInset
        let maximumOffset = max(
            minimumOffset,
            contentHeight - containerHeight + bottomInset
        )
        return (
            distance: max(0, maximumOffset - contentOffsetY),
            overscroll: max(0, contentOffsetY - maximumOffset)
        )
    }

    static func state(
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        contentOffsetY: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat,
        settledBottomTolerance: CGFloat,
        visibilityThreshold: CGFloat
    ) -> ChatScrollState {
        let metrics = bottomMetrics(
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            contentOffsetY: contentOffsetY,
            topInset: topInset,
            bottomInset: bottomInset
        )
        return ChatScrollState(
            bottomDistance: metrics.distance,
            bottomOverscroll: metrics.overscroll,
            isAtBottom: isAtBottom(
                bottomDistance: metrics.distance,
                bottomOverscroll: metrics.overscroll,
                tolerance: settledBottomTolerance
            ),
            isPastVisibilityThreshold: metrics.distance > visibilityThreshold
        )
    }

    static func isAtBottom(
        bottomDistance: CGFloat,
        bottomOverscroll: CGFloat,
        tolerance: CGFloat
    ) -> Bool {
        bottomDistance <= tolerance && bottomOverscroll <= tolerance
    }

    static func interaction(for phase: ScrollPhase) -> ChatScrollInteraction {
        switch phase {
        case .idle:
            .idle
        case .tracking, .interacting, .decelerating:
            .userControlled
        case .animating:
            .programmatic
        }
    }

    static func updatedFollowLatest(
        currentValue: Bool,
        interaction: ChatScrollInteraction,
        isAtBottom: Bool
    ) -> Bool {
        if interaction.isUserControlled {
            return false
        }
        if interaction == .idle, isAtBottom {
            return true
        }
        return currentValue
    }

    static func shouldAutoFollow(
        isLoading: Bool,
        followLatest: Bool,
        interaction: ChatScrollInteraction,
        bottomDistance: CGFloat,
        bottomOverscroll: CGFloat,
        settledBottomTolerance: CGFloat,
        contentVersion: UInt,
        lastHandledContentVersion: UInt?,
        now: Date,
        lastAutoScrollDate: Date,
        minimumInterval: TimeInterval
    ) -> Bool {
        guard isLoading,
              followLatest,
              interaction.allowsProgrammaticScroll,
              bottomDistance > settledBottomTolerance
              || bottomOverscroll > settledBottomTolerance,
              contentVersion != lastHandledContentVersion else { return false }
        return now.timeIntervalSince(lastAutoScrollDate) >= minimumInterval
    }

    static func shouldLoadEarlierMessages(
        hasEarlierMessages: Bool,
        interaction: ChatScrollInteraction,
        hasPendingRestoration: Bool
    ) -> Bool {
        hasEarlierMessages
            && interaction.allowsProgrammaticScroll
            && !hasPendingRestoration
    }

    static func shouldPerformProgrammaticScroll(
        interaction: ChatScrollInteraction
    ) -> Bool {
        interaction.allowsProgrammaticScroll
    }

    static func shouldShowScrollToLatest(
        followLatest: Bool,
        isPastVisibilityThreshold: Bool
    ) -> Bool {
        guard !followLatest else { return false }
        return isPastVisibilityThreshold
    }

    static func shouldAnimateManualScroll(isLoading: Bool) -> Bool {
        !isLoading
    }
}

private enum ComposerAttachmentSource {
    case photos
    case files
    case repository
}

// MARK: - Isolated Observation Hosts for Chat Chrome & Toolbar

/// Isolates subagent parent-banner observations (`isLoading`, `activeTurnStartDate`,
/// `sessionsService`) from root `ChatView.body`.
private struct ChatSubagentParentBannerHost: View {
    let chatClient: ChatClient
    let isRetroChat: Bool
    let onOpenParent: (String) -> Void

    @Environment(\.sessionsService) private var sessionsService

    var body: some View {
        if !chatClient.isOfflinePreviewMode,
           let parentID = chatClient.currentSession?.parentID?.nilIfBlank {
            SubagentParentBanner(
                parentTitle: sessionsService.session(withID: parentID)?.title,
                subagentName: chatClient.currentSession?.agent,
                isSubagentRunning: chatClient.isLoading,
                isStopping: chatClient.isStoppingResponse,
                startDate: chatClient.activeTurnStartDate,
                isRetroChat: isRetroChat,
                onOpenParent: {
                    onOpenParent(parentID)
                },
                onStopSubagent: {
                    chatClient.abort()
                }
            )
        }
    }
}

/// Isolates pending-attention and error-banner observations from root `ChatView.body`.
private struct ChatStatusBannersHost: View {
    private struct PendingAttention {
        let icon: String
        let title: String
        let open: () -> Void
    }

    let chatClient: ChatClient
    let isRetroChat: Bool

    private var primaryTextColor: Color {
        isRetroChat ? RetroChatStyle.ink : Color.appPrimary
    }

    private var secondaryTextColor: Color {
        isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary
    }

    private var pendingAttention: PendingAttention? {
        if let permission = chatClient.pendingPermission, !chatClient.showPermissionAlert {
            return PendingAttention(
                icon: "lock.shield.fill",
                title: permission.title?.nilIfBlank ?? permission.toolDisplayName?.nilIfBlank ?? AppText.permissionRequired,
                open: { chatClient.showPermissionAlert = true }
            )
        }
        if chatClient.pendingQuestion != nil, !chatClient.showQuestionSheet {
            return PendingAttention(
                icon: "questionmark.circle.fill",
                title: "The agent is waiting for your answer",
                open: { chatClient.showQuestionSheet = true }
            )
        }
        if let form = chatClient.pendingForm, !chatClient.showFormSheet, !chatClient.isResolvingForm {
            return PendingAttention(
                icon: "list.bullet.rectangle.fill",
                title: form.title.nilIfBlank ?? "The agent is waiting for a form response",
                open: { chatClient.showFormSheet = true }
            )
        }
        return nil
    }

    var body: some View {
        if let attention = pendingAttention {
            Button(action: attention.open) {
                HStack(spacing: 8) {
                    Image(systemName: attention.icon)
                        .font(.system(size: 13))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.danger : Color.appWarning)
                    Text(attention.title)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                        .foregroundStyle(primaryTextColor)
                        .lineLimit(1)
                    Spacer()
                    Text("Review")
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .semibold))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.danger : Color.appWarning)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background((isRetroChat ? RetroChatStyle.danger : Color.appWarning).opacity(0.10))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(attention.title). Tap to review.")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }

        if let error = chatClient.presentedError {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(isRetroChat ? RetroChatStyle.danger : .orange)
                    .font(.system(size: 13))
                Text(error.message)
                    .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13))
                    .foregroundStyle(secondaryTextColor)
                Spacer()
                Button(error.canRetry ? AppText.tryAgain : AppText.dismiss) {
                    switch error {
                    case .location:
                        chatClient.synchronizeCurrentSessionFromServer()
                    case .viewing:
                        chatClient.retryViewingDisplayedResult()
                    case .operation:
                        chatClient.dismissError()
                    }
                }
                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                .foregroundStyle(primaryTextColor)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isRetroChat ? RetroChatStyle.paperWarm : Color.appSurface)
            .overlay(alignment: .top) {
                (isRetroChat ? RetroChatStyle.ink : Color.appSeparator)
                    .frame(height: isRetroChat ? 2 : 0.5)
            }
        }
    }
}

/// Isolated principal toolbar view so global session activity, subagent badges,
/// and connection status updates never invalidate root `ChatView.body`, the
/// message list, or the composer.
private struct ChatToolbarPrincipalView: View {
    let chatClient: ChatClient
    let initialSession: OCSession?
    let visualMode: ChatVisualMode
    let canSwitchSession: Bool
    @Binding var isShowingActiveAgentsPopover: Bool
    let onSwitchSession: () -> Void
    let onShowActiveAgents: () -> Void
    let onSelectSession: (OCSession) -> Void
    let onSelectSessionID: (String) -> Void

    @Environment(\.connection) private var connection
    @Environment(\.sessionsService) private var sessionsService

    private var isRetroChat: Bool { visualMode.isRetro }

    private var headerSession: OCSession? {
        guard let initialSession else {
            return chatClient.currentSession
        }
        return chatClient.currentSession?.id == initialSession.id
            ? chatClient.currentSession
            : initialSession
    }

    private var projectName: String? {
        chatClient.sessionLocationState == .ready
            ? (headerSession?.workspaceDisplayName ?? connection.projectName)
            : connection.projectName
    }

    private var resolvedSessionTitle: String {
        guard let title = headerSession?.title else { return "OpenCode" }
        return title.nilIfBlank ?? AppText.titleUntitled
    }

    private var statusColor: Color {
        if isRetroChat {
            switch connection.state {
            case .connected: return RetroChatStyle.blueAccent
            case .reconnecting, .connecting: return RetroChatStyle.magentaAccent
            case .disconnected: return RetroChatStyle.mutedInk.opacity(0.7)
            case .error: return RetroChatStyle.danger
            }
        }
        switch connection.state {
        case .connected: return .green
        case .reconnecting, .connecting: return .orange
        case .disconnected, .error: return Color.gray.opacity(0.5)
        }
    }

    private var sessionTitleLabel: some View {
        Text(resolvedSessionTitle)
            .font(isRetroChat ? RetroChatStyle.headerFont : .headline)
            .foregroundStyle(isRetroChat ? RetroChatStyle.ink : .primary)
            .lineLimit(1)
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
    }

    var body: some View {
        let otherActiveSessionCount = ScreenshotFixtures.opensActiveAgentsPopover
            ? sessionsService.activeSessionCount(excluding: nil)
            : (chatClient.isOfflinePreviewMode ? 0 : sessionsService.activeSessionCount(excluding: headerSession?.id))
        let runningSubagentCount = otherActiveSessionCount > 0 || chatClient.isOfflinePreviewMode
            ? 0
            : chatClient.currentSessionSubagents().filter(\.isRunning).count
        let activeBadgeText: String? = {
            if otherActiveSessionCount > 0 {
                return "\(otherActiveSessionCount) active"
            }
            if runningSubagentCount > 0 {
                return runningSubagentCount == 1 ? "1 subagent" : "\(runningSubagentCount) subagents"
            }
            return nil
        }()
        let showsActiveAgentsPopover = !chatClient.isOfflinePreviewMode || ScreenshotFixtures.opensActiveAgentsPopover

        VStack(alignment: .center, spacing: 2) {
            HStack(spacing: 8) {
                if canSwitchSession {
                    Button(action: onSwitchSession) {
                        HStack(spacing: 4) {
                            sessionTitleLabel
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : Color.appSecondary)
                        }
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Switch session, \(resolvedSessionTitle)")
                    .accessibilityIdentifier("chat.switchSession")
                } else {
                    sessionTitleLabel
                }

                if let badgeText = activeBadgeText {
                    Button {
                        if showsActiveAgentsPopover {
                            onShowActiveAgents()
                        } else if canSwitchSession {
                            onSwitchSession()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(isRetroChat ? RetroChatStyle.blueAccent : Color.appAccent)
                                .frame(width: 6, height: 6)
                                .symbolEffect(.pulse)
                            Text(badgeText)
                                .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(isRetroChat ? RetroChatStyle.blueAccent : Color.appAccent)
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            (isRetroChat ? RetroChatStyle.blueAccent : Color.appAccent).opacity(0.14),
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .stroke((isRetroChat ? RetroChatStyle.blueAccent : Color.appAccent).opacity(0.28), lineWidth: 1)
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Inspect running chats and live agent activity")
                    .accessibilityLabel("View live agent activity, \(badgeText)")
                    .accessibilityIdentifier("chat.activeAgentsPill")
                    .popover(isPresented: $isShowingActiveAgentsPopover, arrowEdge: .top) {
                        if showsActiveAgentsPopover {
                            ChatActiveAgentsPopoverHost(
                                chatClient: chatClient,
                                headerSession: headerSession,
                                onSelectSession: onSelectSession,
                                onSelectSessionID: onSelectSessionID
                            )
                        }
                    }
                }
            }

            HStack(spacing: 4) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                    .symbolEffect(.pulse, isActive: connection.state == .connecting || connection.state == .reconnecting)
                    .padding(.trailing, 4)

                if let projectName {
                    Image(systemName: "folder")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.mutedInk : .gray)
                    Text(projectName)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : .secondary)
                        .lineLimit(1)
                }

                if let branch = connection.branch {
                    if projectName != nil {
                        Text("\u{00B7}")
                            .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13))
                            .foregroundStyle(isRetroChat ? RetroChatStyle.mutedInk : .gray)
                    }
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.mutedInk : .gray)
                    Text(branch)
                        .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .medium))
                        .foregroundStyle(isRetroChat ? RetroChatStyle.secondaryInk : .secondary)
                        .lineLimit(1)
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal)
            .chatHeaderStatusChrome(visualMode)
        }
        .safeAreaPadding(.vertical)
    }
}

/// Only evaluates live activity label, subagents, and shell watchers while the
/// Active Agents popover is actually presented on screen.
private struct ChatActiveAgentsPopoverHost: View {
    let chatClient: ChatClient
    let headerSession: OCSession?
    let onSelectSession: (OCSession) -> Void
    let onSelectSessionID: (String) -> Void

    var body: some View {
        ActiveAgentsPopoverView(
            currentSession: ScreenshotFixtures.opensActiveAgentsPopover ? nil : headerSession,
            isCurrentSessionGenerating: chatClient.isLoading,
            currentActivityLabel: chatClient.currentActivity?.currentLabel,
            currentTurnStartDate: chatClient.activeTurnStartDate,
            currentSubagents: chatClient.isOfflinePreviewMode ? [] : chatClient.currentSessionSubagents(),
            currentShellWatchers: chatClient.activeBackgroundWatchers.filter { $0.kind == .shell },
            onSelectSession: onSelectSession,
            onSelectSessionID: onSelectSessionID,
            onStopCurrentSession: {
                Task { await chatClient.stopAllCurrentSessionAgents() }
            }
        )
    }
}

private struct ChatToolbarRecordingButtonView: View {
    let chatClient: ChatClient
    let visualMode: ChatVisualMode

    @Environment(\.connection) private var connection

    private var isRetroChat: Bool { visualMode.isRetro }

    private var recordingLabel: String {
        chatClient.isRecordingStream ? AppText.recordingStop : AppText.recordingStart
    }

    private var recordingIcon: String {
        chatClient.isRecordingStream ? "stop.circle.fill" : "record.circle"
    }

    private var recordingTint: Color {
        if isRetroChat {
            return chatClient.isRecordingStream ? RetroChatStyle.danger : RetroChatStyle.secondaryInk
        }
        return chatClient.isRecordingStream ? .red : Color.appSecondary
    }

    private var statusText: String {
        switch connection.state {
        case .connected: AppText.statusConnected
        case .reconnecting: AppText.statusReconnecting
        case .connecting: AppText.statusConnecting
        case .disconnected: AppText.statusOffline
        case .error: AppText.statusError
        }
    }

    var body: some View {
        Button {
            if chatClient.isRecordingStream {
                chatClient.stopStreamRecording()
            } else {
                chatClient.startStreamRecording()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: recordingIcon)
                    .font(.system(size: 13, weight: .semibold))
                Text(recordingLabel)
                    .font(isRetroChat ? RetroChatStyle.smallFont : .system(size: 13, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(recordingTint)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .chatRecordingButtonChrome(visualMode)
        }
        .accessibilityLabel(recordingLabel)
        .accessibilityHint(statusText)
    }
}

/// Isolated session actions menu so `chatClient.messages`, `isLoading`,
/// `contextUsageSummary`, `subagents`, and `sessionsService.activeSessionCount`
/// never invalidate root `ChatView.body`.
private struct ChatToolbarActionsMenuView: View {
    let chatClient: ChatClient
    let initialSession: OCSession?
    let visualMode: ChatVisualMode
    let canSwitchSession: Bool
    let onShowInsights: () -> Void
    let onShowSessionReview: () -> Void
    let onShowMeridianUsage: () -> Void
    let onShowContext: () -> Void
    let onRenameSession: () -> Void
    let onSyncSession: () -> Void
    let onScrollToBottom: () -> Void
    let onSwitchSession: () -> Void
    let onShowSubagents: () -> Void
    let onShowActiveAgents: () -> Void

    @Environment(\.sessionsService) private var sessionsService

    private var isRetroChat: Bool { visualMode.isRetro }

    private var headerSession: OCSession? {
        guard let initialSession else {
            return chatClient.currentSession
        }
        return chatClient.currentSession?.id == initialSession.id
            ? chatClient.currentSession
            : initialSession
    }

    var body: some View {
        let subagents = chatClient.isOfflinePreviewMode ? [] : chatClient.currentSessionSubagents()
        let runningSubagents = subagents.filter(\.isRunning).count
        let otherActiveSessionCount = ScreenshotFixtures.opensActiveAgentsPopover
            ? sessionsService.activeSessionCount(excluding: nil)
            : (chatClient.isOfflinePreviewMode ? 0 : sessionsService.activeSessionCount(excluding: headerSession?.id))
        let hasSession = chatClient.currentSession != nil
        let canInspectContext = chatClient.showsActiveContext || chatClient.contextUsageSummary != nil
        let canStopAll = !chatClient.isOfflinePreviewMode && (chatClient.isLoading || runningSubagents > 0)
        let canShowActiveAgents = !chatClient.isOfflinePreviewMode || ScreenshotFixtures.opensActiveAgentsPopover

        Menu {
            if canSwitchSession {
                Button(action: onSwitchSession) {
                    Label("Switch Session", systemImage: "bubble.left.and.bubble.right")
                }
            }
            if canShowActiveAgents, (otherActiveSessionCount > 0 || runningSubagents > 0) {
                Button(action: onShowActiveAgents) {
                    Label("Live Agent Activity", systemImage: "bolt.horizontal.circle")
                }
            }
            if !subagents.isEmpty {
                Button(action: onShowSubagents) {
                    let badge = runningSubagents > 0
                        ? "Subagent Threads (\(runningSubagents) running)"
                        : "Subagent Threads (\(subagents.count))"
                    Label(badge, systemImage: "person.2.wave.2")
                }
            }
            if chatClient.hasDisplayedMessages {
                Button {
                    if let latest = chatClient.latestCompletedAssistantReplyContent() {
                        UIPasteboard.general.string = latest
                    }
                } label: {
                    Label("Copy Last Reply", systemImage: "doc.on.doc")
                }
            }
            if hasSession {
                Button(action: onShowInsights) {
                    Label("Session Insights", systemImage: "chart.bar.xaxis")
                }
            }
            if !chatClient.isOfflinePreviewMode && hasSession {
                Button(action: onShowSessionReview) {
                    Label("Session Changes & Revert", systemImage: "doc.text.magnifyingglass")
                }
            }
            Button(action: onShowMeridianUsage) {
                Label("Meridian Usage", systemImage: "gauge.with.dots.needle.67percent")
            }
            if canInspectContext {
                Button(action: onShowContext) {
                    Label("Inspect Context", systemImage: "text.bubble")
                }
            }
            if !chatClient.isOfflinePreviewMode && hasSession {
                Button(action: onRenameSession) {
                    Label("Rename Session", systemImage: "pencil")
                }
            }
            Divider()
            if !chatClient.isOfflinePreviewMode && hasSession {
                Button(action: onSyncSession) {
                    Label("Sync Session", systemImage: "arrow.clockwise")
                }
            }
            if chatClient.hasDisplayedMessages {
                Button(action: onScrollToBottom) {
                    Label("Jump to Latest", systemImage: "arrow.down.to.line")
                }
            }
            if canStopAll {
                Divider()
                Button(role: .destructive) {
                    Task { await chatClient.stopAllCurrentSessionAgents() }
                } label: {
                    Label(
                        runningSubagents > 0 ? "Stop Chat & Subagents" : "Stop Running Turn",
                        systemImage: "stop.circle"
                    )
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(isRetroChat ? RetroChatStyle.ink : Color.appPrimary)
        }
        .accessibilityLabel("Session actions")
    }
}

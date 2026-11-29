import SwiftUI

struct RunBanner: Identifiable, Equatable {
    let id: String
    let type: String
    let attempt: Int
    let maxAttempts: Int
    let delaySeconds: Double
    let error: String
    let timestamp: Date?
    let sessionId: String?
}

struct SessionLogEntry: Identifiable {
    let id: String
    let role: String
    let agent: String?
    let model: String?
    let variant: String?
    let timestamp: Date?
    let entries: [LogEntry]

    enum LogEntry {
        case text(String)
        case reasoning(String)
        case tool(name: String, input: String?, output: String?)

        var displayText: String {
            switch self {
            case .text(let t): return t
            case .reasoning(let r): return "[thinking] \(r)"
            case .tool(let name, let input, let output):
                var s = "[tool: \(name)]"
                if let input, !input.isEmpty { s += " \(input.prefix(120))" }
                if let output, !output.isEmpty { s += " → \(output.prefix(120))" }
                return s
            }
        }

        var color: Color {
            switch self {
            case .text: return .primary
            case .reasoning: return .purple
            case .tool: return .blue
            }
        }
    }
}

struct SessionItem: Identifiable {
    let id: String
    let title: String?
    let agent: String?
    let timeCreated: TimeInterval?
}

/// Reports the scroll content's full frame in the scroll view's own
/// coordinate space. Tracking the whole frame (not just the bottom edge)
/// tells user scrolls apart from content growth: rows appended at the
/// bottom move maxY but leave minY alone, while a real scroll-up by the
/// user moves minY down. No macOS 14+ scroll APIs needed.
private struct ScrollContentFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

enum DisplayItem: Identifiable {
    case message(SessionLogEntry)
    case banner(RunBanner)
    var id: String {
        switch self {
        case .message(let m): return m.id
        case .banner(let b): return b.id
        }
    }
    var timestamp: Date? {
        switch self {
        case .message(let m): return m.timestamp
        case .banner(let b): return b.timestamp
        }
    }
}

struct LogPopoverView: View {
    let subworkerName: String
    let baseURL: String

    @State private var sessions: [SessionItem] = []
    @State private var sessionsLoading = true
    @State private var sessionsError: String?
    @State private var selectedSessionId: String?
    /// Last Devin session this panel auto-opened, so a manual pick wins.
    @State private var autoSelectedDevinSession: String?
    @State private var messages: [SessionLogEntry] = []
    @State private var messagesLoading = false
    @State private var messagesError: String?

    // Batch loading state
    @State private var allSessionIds: [String] = []
    @State private var loadedBatchCount = 0
    @State private var isLoadingMore = false
    @State private var hasMoreSessions = true
    private let batchSize = 5

    // Auto-scroll trigger
    @State private var scrollTarget: UUID?
    @State private var selectedSessionChanged = false
    // Keyed by sessionId so two sessions returning identical JSON (e.g. both
    // empty) can't dedupe-block each other's legitimate updates.
    @State private var lastMessagesFingerprint: [String: Int] = [:]
    // Prevents overlapping /list requests (onAppear can fire more than once
    // inside an NSHostingController-hosted NSPopover) from racing each other.
    @State private var sessionsFetchInFlight = false
    // Pin-to-bottom scroll state — true unless the user has manually scrolled up.
    @State private var isPinnedToBottom = true
    @State private var pendingScrollWork: DispatchWorkItem?
    /// Trailing load-burst scroll work. Cancelled the moment the user scrolls
    /// up, so late layout retries can never yank the view back down.
    @State private var pendingBurstWork: [DispatchWorkItem] = []
    /// minY of the scroll content (in scroll space) last seen while pinned at
    /// the bottom — the reference for telling user scroll-ups apart from rows
    /// appended underneath a pinned view.
    @State private var pinnedTopMinY: CGFloat = 0
    /// Fingerprint of the first message. Changes only when older history is
    /// prepended above — never on live appends below.
    @State private var firstMessageFingerprint: String? = nil
    private let maxMessages = 200

    @State private var banners: [RunBanner] = []
    @State private var bannerObserver: NSObjectProtocol?
    @State private var liveRunning = false
    @State private var liveStartedAt: Date?
    @State private var liveStartedObserver: NSObjectProtocol?
    @State private var liveCompletedObserver: NSObjectProtocol?
    @State private var liveTick = 0
    @State private var verticalTodos: [TodoItem] = []
    @State private var isHoveringTodoModule = false
    @State private var subagentKeys: [LivestreamStore.SubagentKey] = []
    @State private var expandedSubagent: LivestreamStore.SubagentKey? = nil
    @State private var subagentPollTimers: [LivestreamStore.SubagentKey: Timer] = [:]
    @State private var isHoveringSubagentStrip = false
    @State private var liveMessagesPollTimer: Timer?
    @State private var liveTickTimer: Timer?
    @State private var messageFetchLimit = 20
    /// Oldest `info.id` currently on screen. `loadMoreMessages` walks backwards from
    /// here instead of re-requesting a longer tail, which is what used to re-download
    /// the whole transcript and throw the scroll position away on every scroll-up.
    @State private var oldestLoadedMessageId: String?
    @State private var hasMoreMessages = true
    @State private var isLoadingMoreMessages = false
    @State private var continuingIds: Set<String> = []
    @ObservedObject private var feed: LivestreamStore.AgentFeed
    @MainActor init(subworkerName: String, baseURL: String) {
        self.subworkerName = subworkerName
        self.baseURL = baseURL
        _feed = ObservedObject(wrappedValue: LivestreamStore.AgentFeed(agent: subworkerName))
    }

    private var displayItems: [DisplayItem] {
        var items: [DisplayItem] = messages.map { .message($0) }
        let relevant = banners.filter { $0.sessionId == nil || $0.sessionId == selectedSessionId || selectedSessionId == nil }
        items.append(contentsOf: relevant.map { .banner($0) })
        return items.sorted { ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Logs: \(subworkerName)")
                    .font(.headline)
                Spacer()
                if isLoadingMore {
                    ProgressView().controlSize(.mini)
                }
                Button("Refresh") {
                    loadedBatchCount = 0
                    hasMoreSessions = true
                    fetchSessions()
                    if let sid = selectedSessionId {
                        fetchMessages(sessionId: sid, showSpinner: false)
                    }
                }
            }
            .padding()

            Divider()

            HStack(spacing: 0) {
                sessionSidebar
                Divider()
                messagesPanel
            }
            .overlay(alignment: .trailing) {
                HStack(spacing: 4) {
                    Spacer()
                    if let exp = expandedSubagent, subagentKeys.contains(exp) {
                        SubagentBubbleView(key: exp, baseURL: baseURL, onClose: { expandedSubagent = nil })
                            .frame(width: 250, height: 320)
                            .background(.regularMaterial)
                            .cornerRadius(10)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.pink.opacity(0.3), lineWidth: 1))
                            .shadow(radius: 6)
                            .padding(.trailing, 26)
                    }
                    subagentStrip
                }
                .allowsHitTesting(expandedSubagent != nil || !subagentKeys.isEmpty)
            }
        }
        .frame(width: 760, height: 560)
        .onAppear {
            warmupAndFetchSessions()
            observeRunLogs()
            observeRunBanners()
            observeLiveLifecycle()
            startLiveTick()
            checkInitialRunningState()
            startLiveMessagesPolling()
        }
        .onDisappear {
            stopObservingRunLogs()
            stopObservingRunBanners()
            stopObservingLiveLifecycle()
            stopLiveMessagesPolling()
            stopLiveTick()
            stopAllSubagentPolling()
        }
        .onReceive(LivestreamStore.shared.throttled) { agent in
            if agent == subworkerName {
                verticalTodos = feed.todos.map { TodoItem(content: $0.content, status: $0.status, priority: $0.priority) }
                autoSelectDevinRunIfNeeded()
            }
        }
        .onReceive(LivestreamStore.shared.subagentThrottled) { key in
            if key.parentAgent == subworkerName { refreshSubagentsFromLive() }
        }
    }

    // MARK: - Session Sidebar (batch loading)

    private var sessionSidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                if let photo = ProfilePhotos.shared.circularPhoto(for: subworkerName, size: 72) {
                    Image(nsImage: photo)
                        .resizable()
                        .frame(width: 72, height: 72)
                } else {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.22))
                        Text(agentMonogram)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.accentColor)
                    }
                    .frame(width: 72, height: 72)
                }
                Text(subworkerName)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .help(subworkerName)
                  HStack(spacing:8){
                      Button(action: {
                          let remember = UserDefaults.standard.bool(forKey: "viewerRememberMini")
                          if remember { UserDefaults.standard.set("miniBubble", forKey: "viewerPreferredUI") }
                          NotificationCenter.default.post(name: .eliaShowMiniBubble, object: nil, userInfo: ["name": subworkerName])
                          NotificationCenter.default.post(name: .eliaCloseLogViewer, object: nil)
                      }) {
                          HStack(spacing:4){ Image(systemName:"bubble.left.fill").font(.system(size:9)); Text("Mini bubble").font(.system(size:10, weight:.semibold)) }
                          .foregroundColor(.white).padding(.horizontal,10).padding(.vertical,5).background(Color.accentColor).cornerRadius(6)
                      }.buttonStyle(.plain)
                      Toggle(isOn: Binding(get:{ UserDefaults.standard.bool(forKey:"viewerRememberMini") }, set:{ UserDefaults.standard.set($0, forKey:"viewerRememberMini") })) { Text("Remember").font(.caption2).foregroundColor(.secondary) }.toggleStyle(.checkbox).controlSize(.mini)
                  }.padding(.top,4)
             }.frame(maxWidth: .infinity)
             .padding(.vertical, 10)

            Divider()

            Text("Sessions")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

            Divider()

            if let devinSession = DevinRunner.shared.session(for: subworkerName) {
                devinSessionRow(devinSession)
                Divider()
            }

            if sessionsLoading {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Loading…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = sessionsError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sessions.isEmpty {
                Text("No sessions")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(sessions) { session in
                            sessionRow(session)
                        }

                        if hasMoreSessions && !sessionsLoading {
                            ProgressView()
                                .controlSize(.mini)
                                .padding(8)
                                .onAppear {
                                    loadNextBatch()
                                }
                        }
                    }
                }
            }
        }
        .frame(width: 210)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    /// A Devin run has no bridge session, so without this row the sidebar says
    /// "No sessions" while the live stream is running in the right-hand pane.
    private func devinSessionRow(_ sessionId: String) -> some View {
        let isLive = DevinRunner.shared.isRunning(subworkerName)
        let isSelected = selectedSessionId == sessionId
        return Button(action: { selectDevinSession(sessionId) }) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isLive ? Color.red : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)
                    Text(isLive ? "Devin · live" : "Devin · last run")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(isSelected ? .white : .primary)
                        .lineLimit(1)
                    Spacer()
                }
                Text(sessionId)
                    .font(.caption2)
                    .foregroundColor(isSelected ? .white.opacity(0.7) : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isSelected ? Color.accentColor : Color.clear)
            .cornerRadius(4)
        }
        .buttonStyle(.plain)
    }

    /// Selecting the Devin row means "show the live stream": there is no
    /// transcript on the bridge for this session, so every fetch is skipped and
    /// the store is pointed at the run's own session.
    private func selectDevinSession(_ sessionId: String) {
        selectedSessionId = sessionId
        selectedSessionChanged = true
        isPinnedToBottom = true
        messages = []
        messagesError = nil
        messagesLoading = false
        verticalTodos = []
        oldestLoadedMessageId = nil
        hasMoreMessages = false
        isLoadingMoreMessages = false
        // Point the store at the run's own session so `visibleEntries`
        // keeps serving the live stream instead of a transcript that does
        // not exist on the bridge.
        LivestreamStore.shared.selectSession(agent: subworkerName, sessionId: sessionId)
        subagentKeys = []
        expandedSubagent = nil
        stopAllSubagentPolling()
    }

    /// Opens the log viewer on the live run instead of on last week's session.
    /// One shot per Devin session: once the user picks another session, the
    /// panel must not yank the selection back on every token.
    private func autoSelectDevinRunIfNeeded() {
        guard DevinRunner.shared.isRunning(subworkerName),
              let sid = DevinRunner.shared.session(for: subworkerName),
              autoSelectedDevinSession != sid
        else { return }
        autoSelectedDevinSession = sid
        guard selectedSessionId != sid else { return }
        selectDevinSession(sid)
    }

    private func sessionRow(_ session: SessionItem) -> some View {
        let isSelected = session.id == selectedSessionId
        let isContinuing = continuingIds.contains(session.id)
        return Button(action: {
            guard session.id != selectedSessionId else {
                fetchMessages(sessionId: session.id)
                return
            }
            selectedSessionId = session.id
            selectedSessionChanged = true
            isPinnedToBottom = true
            messages = []
            messagesError = nil
            verticalTodos = []
            messageFetchLimit = 20
            oldestLoadedMessageId = nil
            hasMoreMessages = true
            isLoadingMoreMessages = false
            LivestreamStore.shared.selectSession(agent: subworkerName, sessionId: session.id)
            resetLiveBuffer(for: subworkerName)
            subagentKeys = []
            expandedSubagent = nil
            stopAllSubagentPolling()
            fetchMessages(sessionId: session.id)
        }) {
            VStack(alignment: .leading, spacing: 2) {
                Text(sessionTitle(session))
                    .font(.caption)
                    .foregroundColor(isSelected ? .white : .primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let ts = session.timeCreated {
                        Text(sessionDate(ts))
                            .font(.caption2)
                            .foregroundColor(isSelected ? .white.opacity(0.7) : .secondary)
                    } else {
                        Text(String(session.id.prefix(8)) + "…")
                            .font(.caption2)
                            .foregroundColor(isSelected ? .white.opacity(0.7) : .secondary)
                    }
                    Spacer()
                    Button(action: {
                        continueSession(sessionId: session.id)
                    }) {
                        HStack(spacing: 3) {
                            if isContinuing {
                                ProgressView().controlSize(.mini).scaleEffect(0.6)
                            }
                            Text(isContinuing ? "Sending…" : "Continue")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundColor(isSelected ? .white : .accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.white.opacity(0.2) : Color.accentColor.opacity(0.14))
                        .cornerRadius(4)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(isSelected ? Color.white.opacity(0.3) : Color.accentColor.opacity(0.3), lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .disabled(isContinuing)
                    .help("Send 'continue the tasks' to this session")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isSelected ? Color.accentColor : Color.clear)
            .cornerRadius(4)
        }
        .buttonStyle(.plain)
    }

    private func continueSession(sessionId: String) {
        guard let url = URL(string: "\(baseURL)/sessions/\(subworkerName)/\(sessionId)/continue") else { return }
        continuingIds.insert(sessionId)
        var request = EliaAuth.authorize(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["message": "continue the tasks"])
        URLSession.shared.dataTask(with: request) { _, response, _ in
            DispatchQueue.main.async {
                continuingIds.remove(sessionId)
                if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                    selectedSessionId = sessionId
                    fetchMessages(sessionId: sessionId, showSpinner: false)
                    fetchSessions()
                }
            }
        }.resume()
    }

    // MARK: - Messages Panel (auto-scroll + tool banners)

    private var messagesPanel: some View {
        GeometryReader { outerGeo in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if messagesLoading {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Loading messages…")
                                    .foregroundColor(.secondary)
                            }
                            .padding()
                            .frame(maxWidth: .infinity)
                        } else if let err = messagesError {
                            Text(err)
                                .foregroundColor(.red)
                                .padding()
                        } else {
                            if !displayItems.isEmpty {
                                if hasMoreMessages && !isLoadingMoreMessages {
                                    HStack(spacing: 6) {
                                        ProgressView().controlSize(.mini)
                                        Text("Older messages — scroll up to load").font(.caption2).foregroundColor(.secondary)
                                    }.frame(maxWidth: .infinity).padding(.vertical, 4).onAppear { loadMoreMessages() }
                                    Divider()
                                }
                                ForEach(displayItems) { item in
                                    switch item {
                                    case .message(let msg):
                                        messageRow(msg)
                                    case .banner(let b):
                                        systemBanner(b)
                                    }
                                    Divider()
                                }
                            }
                            if hasLiveContent(for: subworkerName) {
                                liveStreamPanel
                            } else if liveRunning {
                                liveWaitingView
                            } else if displayItems.isEmpty {
                                if selectedSessionId == nil {
                                    Text("Select a session")
                                        .foregroundColor(.secondary)
                                        .padding()
                                } else {
                                    VStack(spacing: 8) {
                                        Text("No messages in this session")
                                            .foregroundColor(.secondary)
                                        Text("Trigger the agent or wait for it to write its first message.")
                                            .font(.caption2).foregroundColor(.secondary.opacity(0.7))
                                    }
                                    .padding()
                                }
                            }
                        }

                        // Single unambiguous "end of everything" marker — historical
                        // messages, banners, AND the live stream/waiting view all sit
                        // above this, so scrolling here always means scrolling to the
                        // true tail regardless of which branch above is active.
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomAnchorId)
                    }
                    .padding(8)
                    .background(
                        GeometryReader { contentGeo in
                            Color.clear.preference(
                                key: ScrollContentFrameKey.self,
                                value: contentGeo.frame(in: .named(Self.scrollCoordinateSpace))
                            )
                        }
                    )
                }
                .coordinateSpace(name: Self.scrollCoordinateSpace)
                .onPreferenceChange(ScrollContentFrameKey.self) { frame in
                    let atBottom = frame.maxY <= outerGeo.size.height + 48
                    if atBottom {
                        pinnedTopMinY = frame.minY
                        if !isPinnedToBottom { isPinnedToBottom = true }
                    } else if frame.minY > pinnedTopMinY + 24 {
                        // Genuine user scroll-up: the top of the content moved
                        // down. Rows appended below a pinned view move maxY
                        // only, so follow-scrolls never trip this branch.
                        pendingScrollWork?.cancel()
                        pendingScrollWork = nil
                        pendingBurstWork.forEach { $0.cancel() }
                        pendingBurstWork = []
                        if isPinnedToBottom { isPinnedToBottom = false }
                    }
                    // Else: content grew beneath the pinned view while a
                    // follow-scroll is landing — hold the pin, change nothing.
                }
                .onChange(of: messages.count) { _ in
                    // History pagination prepends older messages above (first
                    // message changes); live traffic only appends below. Never
                    // yank a history reader to the bottom.
                    let fp = Self.messageFingerprint(messages.first)
                    defer { firstMessageFingerprint = fp }
                    if fp == nil { return }
                    if let prev = firstMessageFingerprint, prev != fp { return }
                    requestScroll(proxy: proxy)
                }
                .onChange(of: banners) { _ in
                    requestScroll(proxy: proxy)
                }
                .onChange(of: liveEntries) { _ in
                    requestScroll(proxy: proxy)
                }
                .onChange(of: selectedSessionChanged) { changed in
                    guard changed else { return }
                    selectedSessionChanged = false
                    isPinnedToBottom = true
                    scrollBurst(proxy: proxy)
                }
                .onChange(of: messagesLoading) { isLoading in
                    if !isLoading && !messages.isEmpty {
                        isPinnedToBottom = true
                        scrollBurst(proxy: proxy)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !isPinnedToBottom {
                        Button {
                            isPinnedToBottom = true
                            requestScroll(proxy: proxy, force: true)
                        } label: {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.accentColor)
                                .clipShape(Circle())
                                .shadow(radius: 3)
                        }
                        .buttonStyle(.plain)
                        .help("Scroll to latest")
                        .padding(.trailing, 12)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .scale))
                    }
                }
            }
            .overlay(alignment: .leading) {
                HStack(spacing: 0) {
                    verticalTodoStrip
                    Spacer()
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .padding(.leading, 3)
                .allowsHitTesting(!verticalTodos.isEmpty)
            }
        }
    }

    private static let bottomAnchorId = "log-scroll-bottom-anchor"
    private static let scrollCoordinateSpace = "log-scroll-area"

    /// Coalesces rapid-fire updates (WS delta bursts can arrive many times a
    /// second) into a single throttled scroll, and only auto-scrolls while the
    /// user hasn't deliberately scrolled away from the bottom — unless `force`
    /// is set (session switch / explicit jump-to-latest).
    private func requestScroll(proxy: ScrollViewProxy, force: Bool = false, delay: TimeInterval = 0.05) {
        guard force || isPinnedToBottom else { return }
        pendingScrollWork?.cancel()
        // Follow-scrolls land instantly (no ease): during a live run this
        // fires per message and animations would stack into lag. Explicit
        // jumps (arrow, session switch) keep their ease in scrollBurst.
        let work = DispatchWorkItem {
            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
        }
        pendingScrollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Stable identity of the list head. History pagination prepends older
    /// messages (head changes); live traffic appends below (head stable).
    private static func messageFingerprint(_ msg: SessionLogEntry?) -> String? {
        guard let msg else { return nil }
        let head = msg.entries.first?.displayText.prefix(64) ?? ""
        return "\(msg.timestamp?.timeIntervalSince1970 ?? 0)-\(head)"
    }

    /// Settles the view at the true bottom after an explicit load (session
    /// switch / initial fetch). The immediate hop lands at once; trailing
    /// retries cover late layout passes. All trailing work is tracked so that
    /// scrolling up cancels it — it can never drag the user back down.
    private func scrollBurst(proxy: ScrollViewProxy) {
        pendingBurstWork.forEach { $0.cancel() }
        pendingBurstWork = []
        requestScroll(proxy: proxy, force: true)
        for delay in [0.2, 0.45, 0.8, 1.2] {
            let work = DispatchWorkItem {
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
                }
            }
            pendingBurstWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func messageRow(_ msg: SessionLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text((msg.agent ?? msg.role).uppercased())
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(msg.role == "assistant" ? Color.blue : Color.green)
                    .cornerRadius(4)
                if let model = msg.model {
                    Text(msg.variant.flatMap { $0.isEmpty ? nil : "\(model) (\($0))" } ?? model)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let ts = msg.timestamp {
                    Text(ts, style: .time)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            ForEach(Array(msg.entries.enumerated()), id: \.offset) { _, entry in
                messageEntry(entry)
            }
        }
        .padding(.vertical, 4)
        .id(msg.id)
    }

    @ViewBuilder
    private func messageEntry(_ entry: SessionLogEntry.LogEntry) -> some View {
        switch entry {
        case .text(let t):
            MarkdownView(text: t, baseColor: .primary)
                .fixedSize(horizontal: false, vertical: true)
        case .reasoning(let r):
            HStack(alignment: .top, spacing: 6) {
                Rectangle()
                    .fill(Color.gray.opacity(0.35))
                    .frame(width: 2)
                MarkdownView(text: r, baseColor: .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .tool(let name, let input, let output):
            if name.lowercased().contains("todo"), let todos = extractTodosForLive(input: input, output: output, delta: input ?? ""), !todos.isEmpty {
                todoWriteBanner(todos: todos)
            } else if name.lowercased() == "edit", let input, !input.isEmpty,
               let diff = parseEditPayload(input) {
                editDiffBanner(filePath: diff.path, oldString: diff.old, newString: diff.new)
            } else if name.lowercased() == "write", let input, !input.isEmpty,
                      let wp = parseWritePayload(input) {
                writeFileBanner(filePath: wp.path, contentPreview: wp.preview, output: output)
            } else {
                ToolJSONDisplay(name: name, input: input, output: output)
                    .font(.system(size: 10))
            }
        }
    }

    private func hostPath(_ path: String) -> String {
        LocalPaths.hostPath(path)
    }

    private struct EditPayload { let path: String; let old: String; let new: String }
    private struct WritePayload { let path: String; let preview: String }

    private func parseEditPayload(_ raw: String) -> EditPayload? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let path = (obj["filePath"] as? String ?? obj["file_path"] as? String ?? obj["path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        let old = obj["oldString"] as? String ?? obj["old_string"] as? String ?? obj["oldText"] as? String ?? ""
        let new = obj["newString"] as? String ?? obj["new_string"] as? String ?? obj["newText"] as? String ?? ""
        if old.isEmpty && new.isEmpty { return nil }
        return EditPayload(path: hostPath(path), old: old, new: new)
    }

    private func parseWritePayload(_ raw: String) -> WritePayload? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let path = (obj["filePath"] as? String ?? obj["file_path"] as? String ?? obj["path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return nil }
        let content = obj["content"] as? String ?? ""
        return WritePayload(path: hostPath(path), preview: String(content.prefix(500)))
    }

    private struct TodoItem { let content: String; let status: String; let priority: String }
    private func todoDotColor(_ status: String) -> Color {
        switch status {
        case "completed": return .green
        case "in_progress": return .blue
        case "cancelled": return .red
        default: return .gray
        }
    }
    private func todoPriorityColor(_ p: String) -> Color {
        switch p {
        case "high": return .red.opacity(0.7)
        case "medium": return .orange.opacity(0.7)
        default: return .secondary
        }
    }
    private func todoWriteBanner(todos: [TodoItem]) -> some View {
        let completed = todos.filter { $0.status == "completed" }.count
        let inProgress = todos.filter { $0.status == "in_progress" }.count
        let pending = todos.filter { $0.status == "pending" }.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "checklist").font(.caption2).foregroundColor(.purple)
                Text("Todo List").font(.system(.caption, design: .monospaced)).fontWeight(.semibold).foregroundColor(.purple)
                Text("\(completed)/\(todos.count)").font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundColor(.secondary).padding(.horizontal, 6).padding(.vertical, 2).background(Color.purple.opacity(0.12)).cornerRadius(4)
                if inProgress > 0 { Text("\(inProgress) running").font(.caption2).foregroundColor(.blue) }
                if pending > 0 { Text("\(pending) pending").font(.caption2).foregroundColor(.secondary) }
                Spacer()
            }
            .padding(.horizontal, 8).padding(.vertical, 6).background(Color.purple.opacity(0.08)).clipShape(RoundedCorner(radius: 6, corners: [.topLeft, .topRight]))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(todos.prefix(10).enumerated()), id: \.offset) { _, t in
                    HStack(spacing: 8) {
                        todoDotView(status: t.status)
                        Text(t.content).font(.system(size: 11)).foregroundColor(t.status == "completed" ? .secondary : .primary).lineLimit(2).truncationMode(.tail)
                        Spacer()
                        Text(t.priority).font(.system(size: 9, weight: .medium)).foregroundColor(todoPriorityColor(t.priority)).padding(.horizontal, 4).padding(.vertical, 1).background(Color.secondary.opacity(0.08)).cornerRadius(3)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5).background(todoRowBackground(status: t.status))
                    if t.content != todos.prefix(10).last?.content { Divider().opacity(0.3) }
                }
                if todos.count > 10 { Text("… \(todos.count - 10) more").font(.caption2).foregroundColor(.secondary).padding(6) }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .frame(maxHeight: todos.count > 6 ? 220 : nil)
            .clipShape(RoundedCorner(radius: 6, corners: [.bottomLeft, .bottomRight]))
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.purple.opacity(0.25), lineWidth: 1))
    }
    private func todoDotView(status: String) -> some View {
        let color = todoDotColor(status)
        return ZStack {
            Circle().fill(color).frame(width: 8, height: 8)
            if status == "in_progress" { Circle().stroke(Color.blue.opacity(0.4), lineWidth: 2).frame(width: 11, height: 11) }
        }.frame(width: 11, height: 11)
    }
    private func todoRowBackground(status: String) -> Color {
        switch status {
        case "in_progress": return Color.blue.opacity(0.06)
        case "completed": return Color.green.opacity(0.04)
        default: return Color.clear
        }
    }
    private var verticalTodoStrip: some View {
        Group {
            if !verticalTodos.isEmpty {
                VStack(spacing: 7) {
                    ForEach(Array(verticalTodos.prefix(10).enumerated()), id: \.offset) { _, t in
                        HStack(spacing: 6) {
                            todoDotView(status: t.status)
                            if isHoveringTodoModule {
                                Text(t.content).font(.system(size: 10)).foregroundColor(t.status == "completed" ? .secondary : .primary).lineLimit(1).truncationMode(.tail)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    if verticalTodos.count > 10 {
                        Text("…\(verticalTodos.count - 10)").font(.caption2).foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 8).padding(.horizontal, isHoveringTodoModule ? 8 : 4)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.96))
                .cornerRadius(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.purple.opacity(0.28), lineWidth: 1))
                .shadow(color: .black.opacity(0.08), radius: 4, x: 1, y: 2)
                .frame(width: isHoveringTodoModule ? min(260, 520) : 18)
                .onHover { hovering in withAnimation(.easeOut(duration: 0.2)) { isHoveringTodoModule = hovering } }
            }
        }
    }

    // MARK: - Subagents (mirrors RunPopupController)
    private var subagentStrip: some View {
        Group {
            if !subagentKeys.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "person.2.fill").font(.system(size: 8)).foregroundColor(.pink)
                    ForEach(subagentKeys.prefix(12), id: \.self) { k in
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { expandedSubagent = (expandedSubagent == k) ? nil : k }
                        } label: {
                            HStack(spacing: 5) {
                                Circle().fill(subagentDotColor(k)).frame(width: 7, height: 7)
                                if isHoveringSubagentStrip {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(k.description).font(.system(size: 9)).foregroundColor(.primary).lineLimit(1)
                                        Text(k.kind).font(.system(size: 8)).foregroundColor(.secondary).lineLimit(1)
                                    }
                                }
                            }
                        }.buttonStyle(.plain)
                    }
                    if subagentKeys.count > 12 { Text("+\(subagentKeys.count - 12)").font(.caption2).foregroundColor(.secondary) }
                }
                .padding(.vertical, 8).padding(.horizontal, 4)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.96))
                .cornerRadius(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.pink.opacity(0.28), lineWidth: 1))
                .shadow(color: .black.opacity(0.08), radius: 4, x: -1, y: 2)
                .frame(width: isHoveringSubagentStrip ? 190 : 18)
                .onHover { hovering in withAnimation(.easeOut(duration: 0.2)) { isHoveringSubagentStrip = hovering } }
                .padding(.trailing, 3)
            }
        }
    }

    private func subagentDotColor(_ k: LivestreamStore.SubagentKey) -> Color {
        if isSubagentComplete(k) { return .green }
        if liveRunning { return .blue }
        return .orange
    }

    private func isSubagentComplete(_ k: LivestreamStore.SubagentKey) -> Bool {
        for e in feed.entries {
            if case .tool(_, let name, _, let output) = e, name.lowercased() == "background_output",
               let o = output, o.contains("Task Result"), o.contains(k.sessionId) { return true }
        }
        return false
    }

    private func updateSubagents(from rawMessages: [[String: Any]]) {
        let keys = LivestreamStore.shared.extractSubagents(parentAgent: subworkerName, rawMessages: rawMessages)
        var liveRaw: [[String: Any]] = []
        for e in feed.entries {
            if case .tool(_, let name, let input, let output) = e, ["call_omo_agent", "task", "subtask", "hub", "team_create"].contains(name.lowercased()) {
                var part: [String: Any] = ["type": "tool", "tool": name]
                if let i = input { part["input"] = i }
                if let o = output { part["output"] = o }
                liveRaw.append(["parts": [part]])
            }
        }
        var liveKeys: [LivestreamStore.SubagentKey] = []
        if !liveRaw.isEmpty {
            liveKeys = LivestreamStore.shared.extractSubagents(parentAgent: subworkerName, rawMessages: liveRaw)
        }
        var merged = keys
        for k in liveKeys where !merged.contains(k) { merged.append(k) }
        let hasReal = merged.contains { $0.sessionId.hasPrefix("ses_") }
        if hasReal { merged.removeAll { $0.sessionId.hasPrefix("pending:team") } }
        let oldKeys = subagentKeys
        subagentKeys = merged
        if let exp = expandedSubagent, !merged.contains(exp) { expandedSubagent = nil }
        for k in merged where !oldKeys.contains(k) && !k.sessionId.hasPrefix("pending:") && !k.sessionId.hasPrefix("task:") {
            startPollingSubagent(k)
        }
        for k in oldKeys where !merged.contains(k) {
            subagentPollTimers[k]?.invalidate()
            subagentPollTimers.removeValue(forKey: k)
        }
    }

    private func refreshSubagentsFromLive() {
        var liveRaw: [[String: Any]] = []
        for e in feed.entries {
            if case .tool(_, let name, let input, let output) = e, ["call_omo_agent", "task", "subtask", "hub", "team_create"].contains(name.lowercased()) {
                var part: [String: Any] = ["type": "tool", "tool": name]
                if let i = input { part["input"] = i }
                if let o = output { part["output"] = o }
                liveRaw.append(["parts": [part]])
            }
        }
        if liveRaw.isEmpty { return }
        let liveKeys = LivestreamStore.shared.extractSubagents(parentAgent: subworkerName, rawMessages: liveRaw)
        let hasReal = liveKeys.contains { $0.sessionId.hasPrefix("ses_") }
        if hasReal { subagentKeys.removeAll { $0.sessionId.hasPrefix("pending:team") } }
        for k in liveKeys where !subagentKeys.contains(k) {
            subagentKeys.append(k)
            if !k.sessionId.hasPrefix("pending:") { startPollingSubagent(k) }
        }
    }

    private func startPollingSubagent(_ key: LivestreamStore.SubagentKey) {
        guard subagentPollTimers[key] == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
            Task { @MainActor in self.pollSubagent(key) }
        }
        RunLoop.main.add(t, forMode: .common)
        subagentPollTimers[key] = t
        pollSubagent(key)
    }

    private func pollSubagent(_ key: LivestreamStore.SubagentKey) {
        guard let url = URL(string: "\(baseURL)/sessions/\(subworkerName)?session_id=\(key.sessionId)&limit=30") else { return }
        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = json["messages"] as? [[String: Any]] else { return }
            Task { @MainActor in LivestreamStore.shared.mergeSubagentHistory(key: key, rawMessages: raw) }
        }.resume()
    }

    private func stopAllSubagentPolling() {
        for t in subagentPollTimers.values { t.invalidate() }
        subagentPollTimers.removeAll()
    }

    private func systemBanner(_ b: RunBanner) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.orange)
                Text("ELIA SYSTEM")
                    .font(.system(.caption, design: .monospaced))
                    .fontWeight(.bold)
                    .foregroundColor(.orange)
                if b.attempt > 0 {
                    Text("Reinjection \(b.attempt)/\(b.maxAttempts)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15))
                        .cornerRadius(4)
                } else {
                    Text("Reinjection")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15))
                        .cornerRadius(4)
                }
                Spacer()
                if let ts = b.timestamp {
                    Text(ts, style: .time)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Text("Agent didn't finish — provider returned an error. System re-injected \"\(b.error.isEmpty ? "continue the tasks" : b.error)\" \(b.delaySeconds > 0 ? "after \(String(format: "%.0f", b.delaySeconds))s" : "to keep the run alive").")
                .font(.caption)
                .foregroundColor(.primary)
                .fixedSize(horizontal: false, vertical: true)
            if !b.error.isEmpty && b.error != "Agent didn't finish — system reinjected" {
                Text(b.error)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.3), lineWidth: 1))
        .cornerRadius(8)
        .id(b.id)
    }

    @ViewBuilder
    private var liveStreamPanel: some View {
        let entries = feed.entries
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("LIVE")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange)
                    .cornerRadius(4)
                Text(subworkerName)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
            }
            ForEach(entries) { entry in
                switch entry {
                case .reasoning(_, let text):
                    VStack(alignment: .leading, spacing: 2) {
                        Text("THINKING")
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.7))
                            .tracking(0.6)
                        HStack(alignment: .top, spacing: 6) {
                            Rectangle()
                                .fill(Color.gray.opacity(0.35))
                                .frame(width: 2)
                            MarkdownView(text: text, baseColor: .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                case .text(_, let text):
                    MarkdownView(text: LivestreamParsing.streamingSafeMarkdown(text), baseColor: .primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                case .tool(_, let name, let input, let output):
                    let lname = name.lowercased()
                    if lname == "todowrite", let todos = LivestreamParsing.extractTodos(input: input, output: output, delta: input ?? ""), !todos.isEmpty {
                        todoWriteBanner(todos: todos.map{ TodoItem(content:$0.content, status:$0.status, priority:$0.priority) })
                    } else if lname == "edit", let input, let diff = LivestreamParsing.parseEdit(input) {
                        editDiffBanner(filePath: diff.path, oldString: diff.old, newString: diff.new)
                    } else if lname == "write", let input, let wp = LivestreamParsing.parseWrite(input) {
                        writeFileBanner(filePath: wp.path, contentPreview: wp.preview, output: output)
                    } else {
                        ToolJSONDisplay(name: name, input: input, output: output)
                            .font(.system(size: 8))
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .id("live-stream")
        Divider()
    }

    private var liveWaitingView: some View {
        let isDevin = DevinRunner.shared.isRunning(subworkerName)
        let devinSession = DevinRunner.shared.session(for: subworkerName)
        let elapsed: String = {
            guard let start = liveStartedAt else { return "" }
            let s = Int(Date().timeIntervalSince(start))
            if s < 60 { return "\(s)s" }
            return "\(s/60)m \(s%60)s"
        }()
        let dots = String(repeating: ".", count: (liveTick % 3) + 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("LIVE").font(.system(.caption, design: .monospaced)).foregroundColor(.white).padding(.horizontal, 6).padding(.vertical, 2).background(Color.orange).cornerRadius(4)
                Text(subworkerName).font(.caption).foregroundColor(.secondary)
                Spacer()
                ProgressView().controlSize(.mini).scaleEffect(0.7)
                if !elapsed.isEmpty {
                    Text(elapsed).font(.caption2).foregroundColor(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Agent running\(dots)")
                        .font(.caption).foregroundColor(.primary)
                    Spacer()
                }
                Text(isDevin ? "Devin is warming up (MCP servers) • waiting for first token"
                             : "Connecting to opencode • waiting for first token")
                    .font(.caption2).foregroundColor(.secondary)
                HStack(spacing: 4) {
                    Circle().fill(Color.green).frame(width: 6, height: 6).opacity(0.9)
                    Text(isDevin ? "Devin · ACP" : "WS: streaming").font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
                    Spacer()
                    Text(isDevin ? (devinSession.map { "Session \($0)" } ?? "Session pending")
                                 : "Session will appear when opencode creates it").font(.system(size: 9)).foregroundColor(.secondary.opacity(0.7))
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.06))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.2), lineWidth: 1))
            .cornerRadius(8)
        }
        .padding(.vertical, 4)
        .id("live-waiting")
    }

    private func observeLiveLifecycle() {
        liveStartedObserver = NotificationCenter.default.addObserver(forName: SubworkerManager.subworkerStartedNotification, object: nil, queue: .main) { note in
            guard let name = note.userInfo?["name"] as? String, name == self.subworkerName else { return }
            self.liveRunning = true
            self.liveStartedAt = Date()
            self.liveTick = 0
            self.autoSelectedDevinSession = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.fetchSessions() }
        }
        liveCompletedObserver = NotificationCenter.default.addObserver(forName: SubworkerManager.subworkerCompletedNotification, object: nil, queue: .main) { note in
            guard let name = note.userInfo?["name"] as? String, name == self.subworkerName else { return }
            self.liveRunning = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.fetchSessions() }
        }
    }

    private func stopObservingLiveLifecycle() {
        if let o = liveStartedObserver { NotificationCenter.default.removeObserver(o); liveStartedObserver = nil }
        if let o = liveCompletedObserver { NotificationCenter.default.removeObserver(o); liveCompletedObserver = nil }
    }

     private func startLiveTick() {
        stopLiveTick()
        // Bindings, not `self`: capturing self would also capture liveTickTimer's
        // own box, and the run loop would hold a live timer forever.
        let running = $liveRunning, tick = $liveTick
        let t = Timer(timeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                if running.wrappedValue { tick.wrappedValue += 1 }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        liveTickTimer = t
    }

    private func stopLiveTick() {
        liveTickTimer?.invalidate()
        liveTickTimer = nil
    }

    /// @State storage is reference-backed, so the delegate can reach these even
    /// after `contentViewController = nil` skipped onDisappear. Observer stops
    /// belong here too: an un-removed observer block holds this view's state
    /// boxes, so a leaked observer leaks the whole populated view.
    func releaseResources() {
        stopLiveTick()
        stopLiveMessagesPolling()
        stopAllSubagentPolling()
        stopObservingRunLogs()
        stopObservingRunBanners()
        stopObservingLiveLifecycle()
    }

    private func startLiveMessagesPolling() {
        stopLiveMessagesPolling()
        let t = Timer(timeInterval: 1.8, repeats: true) { _ in
            Task { @MainActor in
                guard let sid = self.selectedSessionId else { return }
                // Nothing to fetch for a Devin run: the pane is fed by the
                // store, so waking this timer for it is pure overhead.
                if DevinRunner.shared.session(for: self.subworkerName) == sid { return }
                if self.liveRunning || self.hasLiveContent(for: self.subworkerName) {
                    self.fetchMessages(sessionId: sid, showSpinner: false)
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        liveMessagesPollTimer = t
    }

    private func stopLiveMessagesPolling() {
        liveMessagesPollTimer?.invalidate()
        liveMessagesPollTimer = nil
    }

    private func checkInitialRunningState() {
        // A Devin run is invisible to the bridge: `/status` says not running
        // while the agent is mid-run, so ask the runner first.
        if DevinRunner.shared.isRunning(subworkerName) {
            liveRunning = true
            if liveStartedAt == nil { liveStartedAt = Date() }
        }
        guard let url = URL(string: "\(baseURL)/status") else { return }
        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = json["subworkers"] as? [[String: Any]] else { return }
            DispatchQueue.main.async {
                if let sw = arr.first(where: { ($0["name"] as? String) == self.subworkerName }),
                   (sw["running"] as? Bool) == true {
                    self.liveRunning = true
                    if self.liveStartedAt == nil { self.liveStartedAt = Date() }
                }
            }
        }.resume()
    }

    private func streamingSafeMarkdown(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return text }
        let fenceCount = text.components(separatedBy: "```").count - 1
        if fenceCount % 2 == 1 {
            return text + "\n```"
        }
        return text
    }

    // MARK: - Tool Banner Rendering

    private func toolBanner(icon: String, title: String, color: Color, content: String) -> some View {
        let safeContent = content.isEmpty ? "—" : content
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundColor(color)
                Text(title)
                    .font(.system(.caption, design: .monospaced))
                    .fontWeight(.semibold)
                    .foregroundColor(color)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.1))
            .clipShape(RoundedCorner(radius: 6, corners: [.topLeft, .topRight]))

            ScrollView(.horizontal, showsIndicators: false) {
                Text(safeContent)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.primary.opacity(0.8))
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .frame(maxHeight: 200)
            .clipShape(RoundedCorner(radius: 6, corners: [.bottomLeft, .bottomRight]))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(color.opacity(0.2), lineWidth: 1)
        )
    }

    private func writeFileBanner(filePath: String, contentPreview: String, output: String?) -> some View {
        let name = (filePath as NSString).lastPathComponent
        let dir = (filePath as NSString).deletingLastPathComponent
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.badge.plus").font(.caption2).foregroundColor(.green)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(.caption, design: .monospaced)).fontWeight(.semibold).foregroundColor(.green)
                    Text(dir).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if let out = output, !out.isEmpty {
                    Text(out).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Color.green.opacity(0.1))
            .clipShape(RoundedCorner(radius: 6, corners: [.topLeft, .topRight]))
            if !contentPreview.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(contentPreview)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.primary.opacity(0.7))
                        .textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                }
                .background(Color(nsColor: .controlBackgroundColor))
                .frame(maxHeight: 120)
                .clipShape(RoundedCorner(radius: 6, corners: [.bottomLeft, .bottomRight]))
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.green.opacity(0.25), lineWidth: 1))
    }

    private func editDiffBanner(filePath: String, oldString: String, newString: String) -> some View {
        let oldLines = oldString.components(separatedBy: "\n")
        let newLines = newString.components(separatedBy: "\n")
        let diff = lineDiff(old: oldLines, new: newLines)
        let name = (filePath as NSString).lastPathComponent
        let dir = (filePath as NSString).deletingLastPathComponent
        let added = diff.filter { $0.kind == .added }.count
        let removed = diff.filter { $0.kind == .removed }.count
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "pencil.and.scribble").font(.caption2).foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(.caption, design: .monospaced)).fontWeight(.semibold).foregroundColor(.orange)
                    Text(dir).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text("+\(added) −\(removed)").font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundColor(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2).background(Color.secondary.opacity(0.12)).cornerRadius(4)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(Color.orange.opacity(0.1))
            .clipShape(RoundedCorner(radius: 6, corners: [.topLeft, .topRight]))
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.prefix(80).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 6) {
                        Text(row.kind.prefix).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundColor(row.kind.color).frame(width: 14, alignment: .center)
                        Text(row.text).font(.system(size: 10, design: .monospaced)).foregroundColor(row.kind == .added ? .green : row.kind == .removed ? .red : .primary.opacity(0.85)).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(row.kind.bg)
                }
                if diff.count > 80 {
                    Text("… \(diff.count - 80) more lines").font(.caption2).foregroundColor(.secondary).padding(6)
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .frame(maxHeight: 220)
            .clipShape(RoundedCorner(radius: 6, corners: [.bottomLeft, .bottomRight]))
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.orange.opacity(0.25), lineWidth: 1))
    }

    private enum DiffKind { case added, removed, unchanged
        var prefix: String { switch self { case .added: return "+"; case .removed: return "−"; case .unchanged: return " " } }
        var color: Color { switch self { case .added: return .green; case .removed: return .red; case .unchanged: return .secondary } }
        var bg: Color { switch self { case .added: return Color.green.opacity(0.08); case .removed: return Color.red.opacity(0.08); case .unchanged: return .clear } }
    }
    private struct DiffRow { let kind: DiffKind; let text: String }
    private func lineDiff(old: [String], new: [String]) -> [DiffRow] {
        if old.isEmpty { return new.map { DiffRow(kind: .added, text: $0) } }
        if new.isEmpty { return old.map { DiffRow(kind: .removed, text: $0) } }
        var i = 0, j = 0
        var out: [DiffRow] = []
        while i < old.count || j < new.count {
            if i < old.count && j < new.count && old[i] == new[j] {
                out.append(DiffRow(kind: .unchanged, text: old[i])); i+=1; j+=1
            } else if j < new.count && (i >= old.count || !old[i...].contains(new[j])) {
                out.append(DiffRow(kind: .added, text: new[j])); j+=1
            } else if i < old.count {
                out.append(DiffRow(kind: .removed, text: old[i])); i+=1
            } else {
                out.append(DiffRow(kind: .added, text: new[j])); j+=1
            }
        }
        return out
    }

    private func parseEditLivePayload(_ raw: String, output: String?) -> EditPayload? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if raw.contains("oldString") || raw.contains("old_string") { return nil }
            return nil
        }
        let path = (obj["filePath"] as? String ?? obj["file_path"] as? String ?? obj["path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if path.isEmpty { return nil }
        let old = obj["oldString"] as? String ?? obj["old_string"] as? String ?? ""
        let new = obj["newString"] as? String ?? obj["new_string"] as? String ?? ""
        if old.isEmpty && new.isEmpty { return nil }
        return EditPayload(path: hostPath(path), old: old, new: new)
    }
    private func parseWriteLivePayload(_ raw: String) -> WritePayload? {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let path = (obj["filePath"] as? String ?? obj["file_path"] as? String ?? obj["path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if path.isEmpty { return nil }
        let content = obj["content"] as? String ?? obj["input"] as? String ?? ""
        return WritePayload(path: hostPath(path), preview: String(content.prefix(500)))
    }

    private func toolIcon(_ name: String) -> String {
        switch name.lowercased() {
        case "bash", "shell", "interactive_bash": return "terminal"
        case "read", "view": return "doc.text"
        case "write", "edit": return "pencil.and.document"
        case "grep", "search": return "magnifyingglass"
        case "glob", "find": return "folder"
        case "task", "agent", "call_omo_agent": return "person.2"
        case "skill": return "wand.and.stars"
        case "background_output", "background_cancel": return "arrow.triangle.2.circlepath"
        case "codegraph_explore": return "point.3.connected.trianglepath.dotted"
        case "websearch", "web_search_exa", "webfetch": return "globe"
        default: return "wrench.and.screwdriver"
        }
    }

    private func toolDisplayName(_ name: String) -> String {
        switch name.lowercased() {
        case "bash": return "Terminal"
        case "interactive_bash": return "Shell"
        case "read": return "Read File"
        case "write": return "Write File"
        case "edit": return "Edit File"
        case "grep": return "Search"
        case "glob": return "Find Files"
        case "task": return "Subtask"
        case "call_omo_agent": return "Agent Call"
        case "skill": return "Skill"
        case "background_output": return "BG Output"
        case "background_cancel": return "BG Cancel"
        case "codegraph_explore": return "CodeGraph"
        case "websearch", "web_search_exa": return "Web Search"
        case "webfetch": return "Fetch URL"
        default: return name
        }
    }

    private func toolColor(_ name: String) -> Color {
        switch name.lowercased() {
        case "bash", "shell", "interactive_bash": return .orange
        case "read", "view": return .cyan
        case "write": return .green
        case "edit": return .yellow
        case "grep", "search", "glob", "find": return .purple
        case "task", "agent", "call_omo_agent": return .pink
        case "skill": return .indigo
        case "background_output", "background_cancel": return .teal
        case "codegraph_explore": return .mint
        case "websearch", "web_search_exa", "webfetch": return .blue
        default: return .blue
        }
    }

    private func formatToolContent(name: String, input: String?, output: String?) -> String {
        var parts: [String] = []

        if let input, !input.isEmpty {
            let formatted = formatToolInput(name: name, raw: input)
            if !formatted.isEmpty { parts.append(formatted) }
        }

        if let output, !output.isEmpty {
            let display = output.count > 600 ? String(output.prefix(600)) + "…" : output
            parts.append(display)
        }

        return parts.joined(separator: "\n")
    }

    private func formatToolInput(name: String, raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "{}" || trimmed == "()" || trimmed.isEmpty { return "" }
            return String(raw.prefix(500))
        }
        if obj.isEmpty { return "" }

        func fp(_ o: [String: Any]) -> String? {
            (o["filePath"] as? String ?? o["file_path"] as? String ?? o["path"] as? String ?? o["filepath"] as? String)
        }

        switch name.lowercased() {
        case "bash", "shell", "interactive_bash":
            if let cmd = obj["command"] as? String { return "$ \(cmd)" }

        case "read":
            if let path = fp(obj) { return hostPath(path) }

        case "write":
            if let path = fp(obj) {
                let hp = hostPath(path)
                if let content = obj["content"] as? String, !content.isEmpty {
                    return "\(hp)\n\(content.prefix(200))"
                }
                return hp
            }

        case "edit":
            if let path = fp(obj) { return hostPath(path) }

        case "grep":
            if let pattern = obj["pattern"] as? String { return pattern }

        case "glob":
            if let pattern = obj["pattern"] as? String { return pattern }

        case "task":
            if let prompt = obj["prompt"] as? String { return String(prompt.prefix(300)) }
            if let desc = obj["description"] as? String { return desc }

        case "websearch", "web_search_exa":
            if let query = obj["query"] as? String { return query }

        case "webfetch":
            if let url = obj["url"] as? String { return url }

        case "codegraph_explore":
            if let query = obj["query"] as? String { return query }

        default:
            break
        }

        let fallbackKeys = ["command", "query", "pattern", "filePath", "content", "url", "prompt", "description", "script", "selector"]
        for key in fallbackKeys {
            if let val = obj[key] as? String, !val.isEmpty {
                return "\(key): \(val.prefix(300))"
            }
        }

        return String(raw.prefix(500))
    }

    // MARK: - Session Helpers

    private var agentMonogram: String {
        let parts = subworkerName.split(separator: "-").map(String.init)
        let initials = parts.prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
        if initials.count == 2 { return initials }
        let firstWord = parts.first ?? subworkerName
        return String(firstWord.prefix(2)).uppercased()
    }

    private func sessionTitle(_ session: SessionItem) -> String {
        if let t = session.title, !t.isEmpty { return t }
        return String(session.id.prefix(16)) + "…"
    }

    private static let sessionDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return formatter
    }()

    private func sessionDate(_ ts: TimeInterval) -> String {
        Self.sessionDateFormatter.string(from: Date(timeIntervalSince1970: ts / 1000))
    }

    // MARK: - Warmup (prevent 1-session-0-msg cold start)
    private func warmupAndFetchSessions() {
        guard let warmURL = URL(string: "\(baseURL)/health") else { fetchSessions(); return }
        // Fire a lightweight health check to wake Docker + warm SQLite cache before the heavier /list
        URLSession.shared.dataTask(with: EliaAuth.authorize(warmURL)) { _, _, _ in
            DispatchQueue.main.async {
                // Also warm the opencode DB via a cheap list with limit, then fetch real sessions
                self.warmSessionsDBAndFetch()
            }
        }.resume()
    }

    private func warmSessionsDBAndFetch() {
        // Warm the opencode DB cache so the subsequent /list returns all sessions, not fallback 1
        guard let warmListURL = URL(string: "\(baseURL)/sessions/\(subworkerName)/list") else { fetchSessions(); return }
        var warmReq = EliaAuth.authorize(warmListURL)
        warmReq.timeoutInterval = 12
        URLSession.shared.dataTask(with: warmReq) { _, _, _ in
            DispatchQueue.main.async { self.fetchSessions() }
        }.resume()
        // Fallback: if warm takes >1.2s, still fetchSessions so UI doesn't stall
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if self.sessionsLoading && self.sessions.isEmpty {
                self.fetchSessions()
            }
        }
    }

    // MARK: - Batch Loading

    private func fetchSessions() {
        guard let url = URL(string: "\(baseURL)/sessions/\(subworkerName)/list") else { return }
        // onAppear can fire more than once for a SwiftUI view hosted inside an
        // NSHostingController-backed NSPopover; without this guard two
        // concurrent /list requests race and stomp each other's state.
        guard !sessionsFetchInFlight else { return }
        sessionsFetchInFlight = true
        sessionsLoading = true
        sessionsError = nil

        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { data, _, _ in
            DispatchQueue.main.async {
                defer { sessionsFetchInFlight = false }
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawSessions = json["sessions"] as? [[String: Any]] else {
                    sessionsLoading = false
                    if sessions.isEmpty { sessionsError = "Could not load sessions" }
                    return
                }

                let allParsed = rawSessions.compactMap { s -> SessionItem? in
                    guard let sid = s["session_id"] as? String, !sid.isEmpty else { return nil }
                    return SessionItem(
                        id: sid,
                        title: s["title"] as? String,
                        agent: s["agent"] as? String,
                        timeCreated: s["time_created"] as? TimeInterval
                    )
                }

                allSessionIds = allParsed.map(\.id)
                loadedBatchCount = 0
                sessions = []
                hasMoreSessions = !allParsed.isEmpty

                loadBatchFrom(allParsed)
                sessionsLoading = false
                sessionsError = nil
            }
        }.resume()
    }

    private func loadBatchFrom(_ allParsed: [SessionItem]) {
        let start = loadedBatchCount * batchSize
        let end = min(start + batchSize, allParsed.count)
        guard start < allParsed.count else {
            hasMoreSessions = false
            return
        }

        let batch = Array(allParsed[start..<end])
        sessions.append(contentsOf: batch)
        loadedBatchCount += 1
        hasMoreSessions = end < allParsed.count

        if selectedSessionId == nil {
            // A Devin run is live: open on it, not on last week's session.
            if DevinRunner.shared.isRunning(subworkerName),
               let devin = DevinRunner.shared.session(for: subworkerName) {
                selectDevinSession(devin)
            } else if let first = sessions.first {
                selectedSessionId = first.id
                isPinnedToBottom = true
                messageFetchLimit = 20
                hasMoreMessages = true
                isLoadingMoreMessages = false
                fetchMessages(sessionId: first.id)
            }
        }
    }

    private func loadNextBatch() {
        guard !isLoadingMore, hasMoreSessions else { return }
        isLoadingMore = true

        guard let url = URL(string: "\(baseURL)/sessions/\(subworkerName)/list") else {
            isLoadingMore = false
            return
        }

        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { data, _, _ in
            DispatchQueue.main.async {
                defer { isLoadingMore = false }
                guard let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawSessions = json["sessions"] as? [[String: Any]] else { return }

                let allParsed = rawSessions.compactMap { s -> SessionItem? in
                    guard let sid = s["session_id"] as? String, !sid.isEmpty else { return nil }
                    return SessionItem(
                        id: sid,
                        title: s["title"] as? String,
                        agent: s["agent"] as? String,
                        timeCreated: s["time_created"] as? TimeInterval
                    )
                }

                let start = loadedBatchCount * batchSize
                let end = min(start + batchSize, allParsed.count)
                guard start < allParsed.count else {
                    hasMoreSessions = false
                    return
                }

                let batch = Array(allParsed[start..<end])
                sessions.append(contentsOf: batch)
                loadedBatchCount += 1
                hasMoreSessions = end < allParsed.count
            }
        }.resume()
    }

    // MARK: - Live log streaming (WS run_log events)

    enum LiveEntry: Equatable {
        case liveReasoning(String)
        case liveText(String)
        case liveTool(name: String, input: String?, output: String?)
    }

    @State private var liveEntries: [String: [LiveEntry]] = [:]
    @State private var liveAgent: String?
    @State private var runLogObserver: NSObjectProtocol?

    private func hasLiveContent(for name: String) -> Bool {
        !feed.entries.isEmpty
    }

    private func liveCoalescedText(for name: String) -> String {
        feed.entries.compactMap { if case .text(_, let t) = $0 { return t } else if case .reasoning(_, let t) = $0 { return t } else { return nil } }.joined()
    }

    private func liveCoalescedReasoning(for name: String) -> String {
        feed.entries.compactMap { if case .reasoning(_, let t) = $0 { return t } else { return nil } }.joined()
    }

    private func appendLiveDelta(for name: String, field: String, delta: String) {
        if name == subworkerName && !liveRunning {
            liveRunning = true
            if liveStartedAt == nil { liveStartedAt = Date() }
        }
        if liveEntries[name] == nil { liveEntries[name] = [] }
        switch field {
        case "reasoning":
            if let last = liveEntries[name]?.last, case .liveReasoning(let cur) = last {
                if delta == cur || cur.hasSuffix(delta) || (cur.contains(delta) && delta.count < 40) {
                    return
                }
                var next: String
                if delta.hasPrefix(cur) { next = delta }
                else if cur.isEmpty { next = delta }
                else if delta.count > 1 && cur.hasSuffix(String(delta.prefix(1))) {
                    next = cur + delta
                } else {
                    if delta.count < cur.count && cur.contains(delta) { return }
                    next = cur + delta
                }
                if next.count > 12000 { next = String(next.suffix(8000)) }
                liveEntries[name]?[liveEntries[name]!.count - 1] = .liveReasoning(next)
            } else {
                let capped = delta.count > 12000 ? String(delta.suffix(8000)) : delta
                liveEntries[name]?.append(.liveReasoning(capped))
            }
        case "tool":
            let parsed: (String, String?, String?) = {
                if let data = delta.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let tool = obj["tool"] as? String ?? "tool"
                    // Handle input-as-object (historical format uses dict) vs input-as-string (WS stringified)
                    if let inputStr = obj["input"] as? String {
                        return (tool, inputStr, obj["output"] as? String)
                    }
                    if let inputDict = obj["input"] as? [String: Any] {
                        if let d = try? JSONSerialization.data(withJSONObject: inputDict),
                           let s = String(data: d, encoding: .utf8) {
                            return (tool, s, obj["output"] as? String)
                        }
                        return (tool, nil, obj["output"] as? String)
                    }
                    if obj["filePath"] != nil || obj["oldString"] != nil || obj["content"] != nil {
                        return (tool, delta, obj["output"] as? String)
                    }
                    return (tool, obj["input"] as? String, obj["output"] as? String)
                }
                return (delta.isEmpty ? "tool" : delta, nil, nil)
            }()
            if let last = liveEntries[name]?.last, case .liveTool(let ln, let li, let lo) = last,
               ln == parsed.0 && li == parsed.1 && lo == parsed.2 {
                return
            }
            liveEntries[name]?.append(.liveTool(name: parsed.0, input: parsed.1, output: parsed.2))
            if (liveEntries[name]?.count ?? 0) > 40 {
                liveEntries[name] = Array(liveEntries[name]!.suffix(40))
            }
            if parsed.0.lowercased().contains("todo"), name == subworkerName {
                if let todos = extractTodosForLive(input: parsed.1, output: parsed.2, delta: delta), !todos.isEmpty {
                    verticalTodos = todos
                }
            } else if name == subworkerName, delta.lowercased().contains("\"todos\"") {
                // Fallback: field was mislabeled but payload is a todoWrite
                if let todos = extractTodosForLive(input: parsed.1, output: parsed.2, delta: delta), !todos.isEmpty {
                    verticalTodos = todos
                }
            }
        default:
            if name == subworkerName, delta.lowercased().contains("\"todos\""), let todos = extractTodosForLive(input: nil, output: nil, delta: delta), !todos.isEmpty {
                verticalTodos = todos
                if liveEntries[name] == nil { liveEntries[name] = [] }
                liveEntries[name]?.append(.liveTool(name: "todowrite", input: delta, output: nil))
                if (liveEntries[name]?.count ?? 0) > 40 { liveEntries[name] = Array(liveEntries[name]!.suffix(40)) }
                if name != liveAgent { liveAgent = name }
                return
            }
            if let last = liveEntries[name]?.last, case .liveText(let cur) = last {
                if delta == cur { return }
                if delta.count < 80 && cur.contains(delta) { return }
                var next: String
                if delta.hasPrefix(cur) { next = delta }
                else if cur.hasSuffix(delta) { return }
                else { next = cur + delta }
                if next.count > 12000 { next = String(next.suffix(8000)) }
                liveEntries[name]?[liveEntries[name]!.count - 1] = .liveText(next)
            } else {
                let capped = delta.count > 12000 ? String(delta.suffix(8000)) : delta
                liveEntries[name]?.append(.liveText(capped))
            }
        }
        if name != liveAgent { liveAgent = name }
    }

    private func extractTodosForLive(input: String?, output: String?, delta: String) -> [TodoItem]? {
        // Single funnel for both runtimes (OpenCode `todowrite`, OMP todo
        // tools): the shared parser every viewer uses. The old local
        // exact-match parsing missed OMP payloads here.
        guard let items = LivestreamParsing.extractTodos(input: input, output: output, delta: delta), !items.isEmpty else { return nil }
        return items.map { TodoItem(content: $0.content, status: $0.status, priority: $0.priority) }
    }

    private func observeRunLogs() {
        runLogObserver = NotificationCenter.default.addObserver(
            forName: SubworkerManager.runLogNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let name = note.userInfo?["name"] as? String,
                  let delta = note.userInfo?["text"] as? String else { return }
            let field = note.userInfo?["field"] as? String ?? "text"
            self.appendLiveDelta(for: name, field: field, delta: delta)
        }
    }

    private func resetLiveBuffer(for name: String) {
        liveEntries[name] = nil
    }

    private func stopObservingRunLogs() {
        if let obs = runLogObserver {
            NotificationCenter.default.removeObserver(obs)
            runLogObserver = nil
        }
    }

    private func observeRunBanners() {
        bannerObserver = NotificationCenter.default.addObserver(
            forName: SubworkerManager.runBannerNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let name = note.userInfo?["name"] as? String,
                  name == self.subworkerName,
                  let dict = note.userInfo?["banner"] as? [String: Any] else { return }
            let b = RunBanner(
                id: UUID().uuidString,
                type: dict["type"] as? String ?? "reinjection",
                attempt: dict["attempt"] as? Int ?? 1,
                maxAttempts: dict["max_attempts"] as? Int ?? 3,
                delaySeconds: dict["delay_seconds"] as? Double ?? 0,
                error: dict["error"] as? String ?? "",
                timestamp: (dict["timestamp"] as? Double).map { Date(timeIntervalSince1970: $0/1000) } ?? Date(),
                sessionId: dict["session_id"] as? String
            )
            self.banners.append(b)
            if self.banners.count > 20 { self.banners = Array(self.banners.suffix(20)) }
        }
    }

    private func stopObservingRunBanners() {
        if let obs = bannerObserver {
            NotificationCenter.default.removeObserver(obs)
            bannerObserver = nil
        }
    }

    private func bannerFromContinueMessage(id: String, ts: Date?) -> RunBanner {
        RunBanner(id: id, type: "reinjection", attempt: 0, maxAttempts: 3, delaySeconds: 0, error: "Agent didn't finish — system reinjected", timestamp: ts, sessionId: nil)
    }

    // MARK: - Fetch Messages

    private func fetchMessages(sessionId: String, showSpinner: Bool = true, before: String? = nil, prepend: Bool = false) {
        // Devin sessions exist only inside `devin acp`: the bridge has no
        // transcript for them, and a GET here would paint an error over the
        // live stream the pane is already showing. Guarded assignments so a
        // 1.8 s poll cannot invalidate the whole panel for an unchanged value.
        if DevinRunner.shared.session(for: subworkerName) == sessionId {
            if !messages.isEmpty { messages = [] }
            if messagesError != nil { messagesError = nil }
            if messagesLoading { messagesLoading = false }
            hasMoreMessages = false
            return
        }
        var comps = URLComponents(string: "\(baseURL)/sessions/\(subworkerName)")
        comps?.queryItems = [
            URLQueryItem(name: "session_id", value: sessionId),
            URLQueryItem(name: "limit", value: String(messageFetchLimit)),
        ]
        if let before { comps?.queryItems?.append(URLQueryItem(name: "before", value: before)) }
        guard let url = comps?.url else { return }
        if showSpinner { messagesLoading = true }

        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { data, _, _ in
            // Parsed off the main actor: a 200-message page is milliseconds of work and
            // doing it inside DispatchQueue.main stalled every poll on the UI thread.
            let page: (messages: [[String: Any]], hasMore: Bool, nextBefore: String?)? = {
                guard let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let msgs = obj["messages"] as? [[String: Any]] else { return nil }
                return (msgs, obj["has_more"] as? Bool ?? false, obj["next_before"] as? String)
            }()
            DispatchQueue.main.async {
                defer { messagesLoading = false; isLoadingMoreMessages = false }
                // The user may have already navigated to a different session
                // by the time this response lands — applying it now would
                // silently overwrite the correct session's content with a
                // stale one. This was the main cause of the "empty panel /
                // must click 2-3x" symptom: whichever of two in-flight
                // requests happened to finish last used to win unconditionally.
                guard sessionId == self.selectedSessionId else { return }

                guard let page, let data else {
                    if messages.isEmpty { messagesError = "Could not load messages" }
                    return
                }
                let rawMessages = page.messages
                if prepend { hasMoreMessages = page.hasMore }

                // Identical payload → keep current views untouched (5s polling).
                // Keyed per-session: two different sessions can legitimately
                // return byte-identical JSON (e.g. both "no messages yet"),
                // and a global fingerprint would wrongly swallow that update,
                // leaving stale content on screen until the fingerprint
                // happened to change via some other session.
                let fingerprint = String(data: data, encoding: .utf8)?.hashValue ?? 0
                if fingerprint == lastMessagesFingerprint[sessionId] && !messages.isEmpty {
                    return
                }
                lastMessagesFingerprint[sessionId] = fingerprint

                var derivedBanners: [RunBanner] = []
                var filtered: [SessionLogEntry] = []
                for (idx, raw) in rawMessages.enumerated() {
                    if let info = raw["info"] as? [String: Any],
                       let parts = raw["parts"] as? [[String: Any]],
                       parts.count == 1, let t = parts.first?["text"] as? String, t == "continue the tasks",
                       (info["role"] as? String) == "user" {
                        let ts: Date? = (info["time"] as? [String: Any])?["created"] as? Double == nil ? nil : {
                            if let c = (info["time"] as? [String: Any])?["created"] as? Double { return Date(timeIntervalSince1970: c/1000) } ; return nil
                        }()
                        let errFromPrev: String = {
                            if idx > 0, let prev = rawMessages[idx-1]["info"] as? [String: Any], let err = prev["error"] as? [String: Any], let d = err["data"] as? [String: Any], let m = d["message"] as? String { return m }
                            return "Agent didn't finish — system reinjected"
                        }()
                        derivedBanners.append(RunBanner(id: "\(sessionId)-banner-\(idx)", type: "reinjection", attempt: 0, maxAttempts: 3, delaySeconds: 0, error: errFromPrev, timestamp: ts, sessionId: sessionId))
                        continue
                    }
                    if let entry = parseMessage(raw, id: (raw["info"] as? [String: Any])?["id"] as? String ?? "\(sessionId)-\(idx)") {
                        filtered.append(entry)
                    }
                }
                if rawMessages.isEmpty && !messages.isEmpty {
                    hasMoreMessages = false
                    isLoadingMoreMessages = false
                    return
                }
                LivestreamStore.shared.mergeHistory(agent: self.subworkerName, sessionId: sessionId, rawMessages: rawMessages)
                updateSubagents(from: rawMessages)
                let allParsed = filtered
                if prepend {
                    let seen = Set(messages.map { $0.id })
                    let merged = allParsed.filter { !seen.contains($0.id) } + messages
                    // Same ceiling as the tail path, keeping the newest rows: without
                    // it, scrolling up through a long session grows the array forever.
                    messages = merged.count > maxMessages ? Array(merged.suffix(maxMessages)) : merged
                } else {
                    messages = allParsed.count > maxMessages ? Array(allParsed.suffix(maxMessages)) : allParsed
                    oldestLoadedMessageId = page.nextBefore
                    hasMoreMessages = page.hasMore
                }
                var merged = derivedBanners
                let liveForSession = self.banners.filter { $0.sessionId == sessionId || $0.sessionId == nil }
                for b in liveForSession where !merged.contains(where: { $0.id == b.id }) {
                    merged.append(b)
                }
                for b in self.banners where b.sessionId != nil && b.sessionId != sessionId {
                    if !merged.contains(where: { $0.id == b.id }) { merged.append(b) }
                }
                banners = merged.sorted { ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast) }
                messagesError = nil
                // History todo scan mirrors LivestreamStore.mergeHistory (which
                // ingested the same payload above): any tool whose name
                // contains "todo" (OpenCode `todowrite`, OMP todo tools),
                // newest first, with the same input/output normalization. Only
                // fills the strip synchronously — never clears on a miss (the
                // store remains source of truth via onReceive).
                var latestTodos: [TodoItem]? = nil
                for raw in rawMessages.reversed() {
                    for part in (raw["parts"] as? [[String: Any]] ?? []) {
                        guard (part["tool"] as? String)?.lowercased().contains("todo") == true else { continue }
                        let inputStr: String? = {
                            if let s = part["input"] as? String { return s }
                            if let d = part["input"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return s }
                            if let n = part["input"] as? NSNumber { return n.stringValue }
                            return nil
                        }()
                        let outputStr: String? = {
                            if let s = part["output"] as? String { return s }
                            if let n = part["output"] as? NSNumber { return n.stringValue }
                            if let d = part["output"] as? [String: Any], let jd = try? JSONSerialization.data(withJSONObject: d), let s = String(data: jd, encoding: .utf8) { return s }
                            if let a = part["output"] as? [Any], let jd = try? JSONSerialization.data(withJSONObject: a), let s = String(data: jd, encoding: .utf8) { return s }
                            return nil
                        }()
                        if let t = extractTodosForLive(input: inputStr, output: outputStr, delta: inputStr ?? ""), !t.isEmpty { latestTodos = t; break }
                    }
                    if latestTodos != nil { break }
                }
                if let t = latestTodos, !t.isEmpty { verticalTodos = t }

                // Only explicit loads (session switch / initial fetch, i.e.
                // showSpinner) re-pin and jump to the bottom. Silent background
                // refreshes — live polls, history pagination — must never steal
                // the user's scroll position.
                if showSpinner { selectedSessionChanged = true }
            }
        }.resume()
    }

    private func loadMoreMessages() {
        guard !isLoadingMoreMessages, hasMoreMessages, let sid = selectedSessionId else { return }
        // Older rows are appended above the cursor rather than by re-requesting a
        // longer tail: the old path re-downloaded every message already on screen and
        // rebuilt the whole list, which is what lost the scroll position.
        guard let cursor = oldestLoadedMessageId else { return }
        isLoadingMoreMessages = true
        fetchMessages(sessionId: sid, showSpinner: false, before: cursor, prepend: true)
    }

    private func parseMessage(_ raw: [String: Any], id: String) -> SessionLogEntry? {
        guard let info = raw["info"] as? [String: Any],
              let parts = raw["parts"] as? [[String: Any]] else { return nil }

        let role = info["role"] as? String ?? "unknown"
        let agent = info["agent"] as? String

        var timestamp: Date?
        if let timeObj = info["time"] as? [String: Any],
           let created = timeObj["created"] as? TimeInterval {
            timestamp = Date(timeIntervalSince1970: created / 1000)
        }

        let entries: [SessionLogEntry.LogEntry] = parts.compactMap { part -> SessionLogEntry.LogEntry? in
            guard let type = part["type"] as? String else { return nil }
            switch type {
            case "text":
                if let text = part["text"] as? String, !text.isEmpty {
                    return .text(text)
                }
                return nil
            case "reasoning":
                if let text = part["text"] as? String, !text.isEmpty {
                    return .reasoning(text)
                }
                return nil
            case "tool":
                let toolName = part["tool"] as? String ?? "?"
                let input: String? = {
                    if let obj = part["input"] as? [String: Any] {
                        guard JSONSerialization.isValidJSONObject(obj),
                              let data = try? JSONSerialization.data(withJSONObject: obj) else {
                            return String(describing: obj)
                        }
                        return String(data: data, encoding: .utf8)
                    }
                    if let str = part["input"] as? String { return str }
                    if let scalar = part["input"] as? NSNumber { return scalar.stringValue }
                    return nil
                }()
                let output: String? = {
                    if let str = part["output"] as? String { return str }
                    if let num = part["output"] as? NSNumber { return num.stringValue }
                    if let arr = part["output"] as? [Any] {
                        guard JSONSerialization.isValidJSONObject(arr),
                              let data = try? JSONSerialization.data(withJSONObject: arr) else {
                            return String(describing: arr)
                        }
                        return String(data: data, encoding: .utf8)
                    }
                    if let dict = part["output"] as? [String: Any] {
                        guard JSONSerialization.isValidJSONObject(dict),
                              let data = try? JSONSerialization.data(withJSONObject: dict) else {
                            return String(describing: dict)
                        }
                        return String(data: data, encoding: .utf8)
                    }
                    return nil
                }()
                return .tool(name: toolName, input: input, output: output)
            default:
                return nil
            }
        }

        guard !entries.isEmpty else { return nil }
        let model = info["model"] as? String
        let variant = info["variant"] as? String
        return SessionLogEntry(id: id, role: role, agent: agent, model: model, variant: variant, timestamp: timestamp, entries: entries)
    }
}

// MARK: - RoundedCorner Extension

struct RoundedCorner: Shape {
    var radius: CGFloat
    var corners: CornerSet

    struct CornerSet: OptionSet {
        let rawValue: Int
        static let topLeft = CornerSet(rawValue: 1 << 0)
        static let topRight = CornerSet(rawValue: 1 << 1)
        static let bottomLeft = CornerSet(rawValue: 1 << 2)
        static let bottomRight = CornerSet(rawValue: 1 << 3)
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(radius, min(rect.width, rect.height) / 2)

        let tl = corners.contains(.topLeft) ? r : 0
        let tr = corners.contains(.topRight) ? r : 0
        let bl = corners.contains(.bottomLeft) ? r : 0
        let br = corners.contains(.bottomRight) ? r : 0

        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        if tr > 0 { path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY + tr), radius: tr) }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        if br > 0 { path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX - br, y: rect.maxY), radius: br) }
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        if bl > 0 { path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY - bl), radius: bl) }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        if tl > 0 { path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.minX + tl, y: rect.minY), radius: tl) }
        path.closeSubpath()
        return path
    }
}

import Foundation
import Combine
import Network

// MARK: - Debug Logging

enum AppLog {
    // Release builds stay silent; DEBUG builds keep verbose logging.
    // The old hardcoded `true` wrote an unbounded 18M debug.log and
    // burned disk/CPU on every poll in production.
    #if DEBUG
    static let debug = true
    #else
    static let debug = false
    #endif
    private static let maxLogBytes: UInt64 = 2 * 1024 * 1024

    /// Always writes, in release too. Start/stop failures otherwise leave no
    /// trace: `d` is compiled out, and the error only ever appears in a popup
    /// too narrow to read, so a failed launch is indistinguishable from no attempt.
    static func important(_ msg: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] [IMPORTANT] \(msg)\n"
        let path = NSString(string: "~/Library/Logs/EliaTopBar/server-start.log").expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: path))
        }
    }

    static func d(_ msg: String, file: String = #file, line: Int = #line) {
        guard debug else { return }
        let fn = (file as NSString).lastPathComponent
        let line_out = "[DEBUG \(fn):\(line)] \(msg)\n"
        FileHandle.standardError.write(Data(line_out.utf8))
        let path = NSString(string: "~/Library/Logs/EliaTopBar/debug.log").expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // Rotate instead of growing forever.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           (attrs[.size] as? UInt64 ?? 0) > maxLogBytes {
            try? FileManager.default.removeItem(atPath: path)
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line_out.utf8))
            handle.closeFile()
        } else {
            try? line_out.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Models

struct SubworkerInfo: Identifiable, Equatable {
    let id: String
    let name: String
    var enabled: Bool
    var running: Bool
    var nextRun: String?
    var scheduleType: String?
    /// Interval-schedule hours (server sends them in /status `schedule.hours`).
    var scheduleHours: [Int]?
    var scheduleMinute: Int?
    /// Weekday filter 0=Sun..6=Sat; nil = every day.
    var scheduleDays: [Int]?
    var scheduleExpression: String?
    var scheduleEvery: Int?
    var lastError: String?
    var lastErrorAt: Date?
    var lastCompleted: Date?
    var model: String?
    var variant: String?
}

struct ServerHealth: Equatable {
    let state: String
    let healthStatus: String
    let pid: Int?
    let restartCount: Int
}

// MARK: - Model Selection

// MARK: - Local Path Mapping

/// The server reports paths inside its sandbox as `/data/...`, which is
/// `OPENCODE_PATHS_ROOT` — start.sh points that at `<repo>/server/data`.
enum LocalPaths {
    static func hostPath(_ path: String) -> String {
        guard path == "/data" || path.hasPrefix("/data/") else { return path }
        let root = dataRoot()
        return path == "/data" ? root : root + String(path.dropFirst("/data".count))
    }

    static func dataRoot() -> String {
        let candidate = SubworkerServerManager.configuredRepoPath + "/server/data"
        if FileManager.default.fileExists(atPath: candidate) { return candidate }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("EliaAI").path
    }
}

enum SubworkerModels {
    /// Shared with ui_electron — trigger_template.js reads this file to pick `--model`.
    /// Overridable; defaults to ~/EliaAI/ui_electron/model-selections.json so the
    /// app works on any account instead of one hardcoded home directory.
    static var selectionsPath: String {
        if let stored = UserDefaults.standard.string(forKey: "modelSelectionsPath"),
           !stored.trimmingCharacters(in: .whitespaces).isEmpty {
            return (stored as NSString).expandingTildeInPath
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/subworker-opencode-rust/ui_electron/model-selections.json").path
    }

    static var defaultModel = "opencode/big-pickle"

    static func displayName(for id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }
}

struct ModelOption: Identifiable {
    let id: String        // "provider/model-id"
    let name: String
    let provider: String
    let variants: [String] // reasoning effort levels (low/medium/high/max…)
    // Dynamic roster flags (plan §2): default false when the server omits
    // them, so old servers without is_new/deprecated keep working badge-free.
    let isNew: Bool
    let isDeprecated: Bool
    init(id: String, name: String, provider: String, variants: [String],
         isNew: Bool = false, isDeprecated: Bool = false) {
        self.id = id
        self.name = name
        self.provider = provider
        self.variants = variants
        self.isNew = isNew
        self.isDeprecated = isDeprecated
    }
}

/// One API key stored for a service (bridge `config-home/api-keys.json`). The raw key
/// never reaches the app — only its mask and identity hash.
struct ServiceKey: Identifiable {
    let hash: String
    let mask: String
    let label: String
    let active: Bool
    var id: String { hash }
}

/// One service of the `/connect` catalogue, as returned by the bridge `GET /providers`.
struct ServiceInfo: Identifiable {
    let id: String
    let name: String
    let connected: Bool
    let hasKey: Bool
    let modelsCount: Int
    let activeKey: String?
    let keys: [ServiceKey]
}

enum EliaAuth {
    static let defaultToken = "70c0bb6a44c6cb1f45f07ee25ddb9038c042b82ddb1f7b15d9e5417b1b3bd039"

    static var token: String {
        let stored = UserDefaults.standard.string(forKey: "eliaAuthToken") ?? ""
        return stored.isEmpty ? defaultToken : stored
    }

    static func authorize(_ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(token, forHTTPHeaderField: "X-Elia-Token")
        return request
    }

    static func authorize(_ url: URL) -> URLRequest {
        authorize(URLRequest(url: url))
    }
}

// MARK: - SubworkerManager

@MainActor
final class SubworkerManager: ObservableObject {
    static let modelsLoadedNotification = Notification.Name("EliaTopBarModelsLoaded")
    // Published state
    @Published var wsConnected = false
    @Published var wsError: String?
    @Published var subworkers: [SubworkerInfo] = []
    @Published var serverHealth: ServerHealth?
    @Published var lastError: String?
    @Published var runningCount = 0
    @Published var totalEnabled = 0
    @Published var isLoading = true
    @Published var statusError: String?
    /// Fleet icon ordering mode (see sortedRunningNames).
    @Published var fleetOrderMode: String = UserDefaults.standard.string(forKey: "fleetOrderMode") ?? "default"
    /// Last streaming activity per agent — drives "latest_msg" ordering.
    @Published var lastActivity: [String: Date] = [:]
    /// Completed-run counters this app session — drives "runs" ordering.
    @Published var runCounts: [String: Int] = [:]
    @Published var modelSelections: [String: String] = [:]
    @Published var modelVariants: [String: String] = [:]
    @Published var availableModels: [ModelOption] = []
    /// Service catalogue + stored API keys (bridge `GET /providers`). Drives the
    /// "Services & API keys…" submenu.
    @Published var providers: [ServiceInfo] = []
    @Published var mainAgentName = "elia"
    /// Roster generation counter from the server (plan §2). nil until the
    /// first payload that carries `models_version`; old servers never send
    /// it and simply never trigger a version refetch. Not persisted, not in
    /// UserDefaults — session-only by assignment constraint.
    private var lastSeenModelsVersion: Int?

    var hasError: Bool { wsError != nil || lastError != nil }
    var allIdle: Bool { runningCount == 0 && !hasError }
    var currentBaseURL: String { baseURL }

    // WebSocket
    private var wsTask: URLSessionWebSocketTask?
    private var wsReconnectDelay: TimeInterval = 1.0
    private var pingTimer: Timer?
    private var wsReconnectTimer: Timer?
    private var pongWatchdog: Timer?
    private var awaitingPong = false
    /// Consecutive unanswered pings. First miss is tolerated (slow Docker/SSH-mux
    /// path), second consecutive miss tears the WS down. Reset on any pong.
    private var missedPongs = 0
    /// RTT of the last answered ping, for connection telemetry.
    private var lastPingAt: Date?

    // HTTP polling
    private var pollTimer: Timer?
    private var pollInterval: TimeInterval = 5.0
    private var serverHealthTimer: Timer?

    // Network path monitor — fires within ~1s of a Wi-Fi roam.
    private var pathMonitor: NWPathMonitor?
    private let pathMonitorQueue = DispatchQueue(label: "com.elia.topbar.pathMonitor")

    // Session
    private let session = URLSession(configuration: .default)
    private var baseURL = "http://localhost:5656"
    private var wsURL = "ws://localhost:5656/ws"

    // MARK: - Start / Stop

    func start() {
        AppLog.d("Starting SubworkerManager")
        isLoading = true
        statusError = nil
        loadModelSelections()
        fetchMainAgent()
        fetchModels()
        startPathMonitor()
        connectWebSocket()
        startServerHealthPolling()
    }

    func stop() {
        AppLog.d("Stopping SubworkerManager")
        stopPathMonitor()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        wsConnected = false
        pingTimer?.invalidate()
        pingTimer = nil
        clearPongState()
        wsReconnectTimer?.invalidate()
        wsReconnectTimer = nil
        stopHTTPPolling()
        serverHealthTimer?.invalidate()
        serverHealthTimer = nil
        isLoading = true
        statusError = nil
    }

    func forceReconnect() {
        AppLog.d("forceReconnect — tearing down WS + timers, fresh connect")
        wsReconnectDelay = 1.0
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        wsConnected = false
        pingTimer?.invalidate()
        pingTimer = nil
        clearPongState()
        wsReconnectTimer?.invalidate()
        wsReconnectTimer = nil
        connectWebSocket()
        Task { await fetchStatus() }
        Task { await fetchServerHealth() }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                NotificationCenter.default.post(name: Self.networkPathChangedNotification, object: nil)
                if path.status == .satisfied {
                    if !self.wsConnected {
                        AppLog.d("Network path satisfied — reconnecting WS")
                        self.forceReconnect()
                    }
                } else {
                    AppLog.d("Network path unsatisfied")
                }
            }
        }
        m.start(queue: pathMonitorQueue)
        pathMonitor = m
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func scheduleTimer(interval: TimeInterval, repeats: Bool, block: @escaping (Timer) -> Void) -> Timer {
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: repeats, block: block)
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    func updateBaseURL(_ url: String) {
        AppLog.d("Updating base URL: \(url)")
        baseURL = url
        wsURL = url.replacingOccurrences(of: "http://", with: "ws://")
            .replacingOccurrences(of: "https://", with: "wss://")
        if !wsURL.hasSuffix("/ws") {
            wsURL = wsURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/ws"
        }
        stop()
        start()
    }

    // MARK: - WebSocket

    private func connectWebSocket() {
        guard let url = URL(string: wsURL) else {
            AppLog.d("Invalid WS URL: \(wsURL)")
            wsError = "Invalid server URL"
            startHTTPPolling()
            return
        }

        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil

        AppLog.d("Connecting WS to \(wsURL)")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "token", value: EliaAuth.token)]
        components.queryItems = queryItems
        let task = session.webSocketTask(with: components.url!)
        wsTask = task
        task.resume()

        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            guard let self else { return }
            if self.wsConnected {
                AppLog.d("WS connected successfully")
                return
            }
            AppLog.d("WS connection timeout (5s) — Docker/Colima path can be slow")
            self.handleDisconnect()
        }

        receiveMessages()
        startPingTimer()
    }

    private func receiveMessages() {
        wsTask?.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.handleWSMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleWSMessage(text)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveMessages()
                case .failure(let error):
                    AppLog.d("WS receive error: \(error.localizedDescription)")
                    self.handleDisconnect()
                }
            }
        }
    }

    private func handleWSMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            AppLog.d("Failed to parse WS message")
            return
        }

        let event = json["event"] as? String ?? ""

        switch event {
        case "initial_status":
            handleInitialStatus(json)
            applyServerHealth(from: json)
        case "status_update":
            handleStatusUpdate(json)
            applyServerHealth(from: json)
        case "subworker_started":
            handleSubworkerStarted(json)
        case "subworker_completed", "subworker_success":
            handleSubworkerCompleted(json)
        case "subworker_cancelled":
            handleSubworkerCancelled(json)
        case "subworker_error":
            handleSubworkerError(json)
        case "run_log":
            if let name = json["name"] as? String,
               let delta = json["text"] as? String {
                lastActivity[name] = Date()
                let field = json["field"] as? String ?? "text"
                let sid = json["session_id"] as? String
                Task { @MainActor in
                    if let sid { LivestreamStore.shared.observeLive(agent: name, sessionId: sid) }
                    LivestreamStore.shared.appendDelta(agent: name, field: field, delta: delta, sessionId: sid)
                }
                var logInfo: [String: Any] = ["name": name, "text": delta, "field": field]
                if let sid { logInfo["session_id"] = sid }
                NotificationCenter.default.post(
                    name: SubworkerManager.runLogNotification,
                    object: nil,
                    userInfo: logInfo
                )
            }
        case "run_banner":
            if let name = json["name"] as? String,
               let banner = json["banner"] as? [String: Any] {
                lastActivity[name] = Date()
                NotificationCenter.default.post(
                    name: SubworkerManager.runBannerNotification,
                    object: nil,
                    userInfo: ["name": name, "banner": banner]
                )
            }
        case "pong":
            if let sent = lastPingAt { AppLog.d("Received pong rtt=\(Int(Date().timeIntervalSince(sent) * 1000))ms") } else { AppLog.d("Received pong") }
            missedPongs = 0
            clearPongState()
            if !wsConnected {
                wsConnected = true
                wsError = nil
                statusError = nil
                wsReconnectDelay = 1.0
                setSlowPolling()
            }
        default:
            // Check if this is a connection success without explicit event
            if json["subworkers"] != nil && !wsConnected {
                handleInitialStatus(json)
            }
            AppLog.d("Unknown WS event: \(event)")
        }
    }

    static let runLogNotification = Notification.Name("SubworkerRunLog")
    static let runBannerNotification = Notification.Name("SubworkerRunBanner")
    static let subworkerStartedNotification = Notification.Name("SubworkerStarted")
    static let subworkerCompletedNotification = Notification.Name("SubworkerCompleted")
    static let subworkerToggleNotification = Notification.Name("SubworkerToggleCompleted")
    static let networkPathChangedNotification = Notification.Name("EliaNetworkPathChanged")

    /// Single source of truth for server state — WS events carry it so the
    /// icon and the menu can never disagree.
    private func applyServerHealth(from json: [String: Any]) {
        guard let status = json["opencode_health"] as? String else { return }
        let mapped = ServerHealth(
            state: status == "healthy" ? "running" : "stopped",
            healthStatus: status,
            pid: nil,
            restartCount: 0
        )
        if mapped != serverHealth {
            serverHealth = mapped
        }
    }

    /// Full snapshot pushed by the server on every state change — replaces HTTP polling.
    private func handleStatusUpdate(_ json: [String: Any]) {
        guard let swArray = json["subworkers"] as? [[String: Any]] else { return }

        let previous = subworkers
        var parsed: [SubworkerInfo] = []
        for dict in swArray {
            guard let name = dict["name"] as? String else { continue }
            let old = previous.first(where: { $0.name == name })
            let running = dict["running"] as? Bool ?? false
            let sched = dict["schedule"] as? [String: Any]
            let sType = dict["schedule_type"] as? String ?? sched?["type"] as? String ?? old?.scheduleType
            let info = SubworkerInfo(
                id: name,
                name: name,
                enabled: dict["enabled"] as? Bool ?? false,
                running: running,
                nextRun: dict["next_run"] as? String ?? old?.nextRun,
                scheduleType: sType,
                scheduleHours: sched?["hours"] as? [Int] ?? old?.scheduleHours,
                scheduleMinute: sched?["minute"] as? Int ?? old?.scheduleMinute,
                scheduleDays: sched?["days"] as? [Int] ?? old?.scheduleDays,
                scheduleExpression: sched?["expression"] as? String ?? old?.scheduleExpression,
                scheduleEvery: sched?["every"] as? Int ?? old?.scheduleEvery,
                lastError: running ? nil : old?.lastError,
                lastErrorAt: running ? nil : old?.lastErrorAt,
                lastCompleted: running ? nil : old?.lastCompleted,
                model: dict["model"] as? String ?? old?.model,
                variant: dict["variant"] as? String ?? old?.variant
            )
            parsed.append(info)
            if let m = info.model, !m.isEmpty { modelSelections[name] = m }
            if let v = info.variant { modelVariants[name] = v }
        }

        subworkers = withLocalDevinRuns(parsed)
        recalculateCounts()
        AppLog.d("status_update total=\(parsed.count) running=\(runningCount) ws=\(wsConnected) hasError=\(hasError) statusError=\(statusError ?? "-") lastError=\(lastError ?? "-")")
        noteModelsVersion(from: json)
    }

    /// A Devin run never reaches the bridge, so the bridge's snapshot always
    /// says `running: false` for an agent that is mid-run right now. The local
    /// run is the truth: without this the menu, the run popup header and the
    /// running counters flip to "done" seconds after a Devin run starts.
    private func withLocalDevinRuns(_ parsed: [SubworkerInfo]) -> [SubworkerInfo] {
        let live = Set(DevinRunner.shared.activeAgents)
        guard !live.isEmpty else { return parsed }
        return parsed.map { info in
            guard live.contains(info.name) else { return info }
            var copy = info
            copy.running = true
            copy.lastError = nil
            copy.lastErrorAt = nil
            return copy
        }
    }

    private func handleInitialStatus(_ json: [String: Any]) {
        guard let swArray = json["subworkers"] as? [[String: Any]] else {
            AppLog.d("No subworkers in initial_status")
            return
        }

        AppLog.d("Received initial_status: \(swArray.count) subworkers")
        loadModelSelections()

        var parsed: [SubworkerInfo] = []
        for dict in swArray {
            guard let name = dict["name"] as? String else { continue }
            let schedule = dict["schedule"] as? [String: Any]
            let sType = dict["schedule_type"] as? String ?? schedule?["type"] as? String
            let info = SubworkerInfo(
                id: name,
                name: name,
                enabled: dict["enabled"] as? Bool ?? false,
                running: dict["running"] as? Bool ?? false,
                nextRun: dict["next_run"] as? String,
                scheduleType: sType,
                scheduleHours: schedule?["hours"] as? [Int],
                scheduleMinute: schedule?["minute"] as? Int,
                scheduleDays: schedule?["days"] as? [Int],
                scheduleExpression: schedule?["expression"] as? String,
                scheduleEvery: schedule?["every"] as? Int,
                model: dict["model"] as? String,
                variant: dict["variant"] as? String
            )
            parsed.append(info)
        }

        subworkers = withLocalDevinRuns(parsed)
        for sw in parsed {
            if let m = sw.model, !m.isEmpty { modelSelections[sw.name] = m }
            if let v = sw.variant { modelVariants[sw.name] = v }
        }
        recalculateCounts()
        isLoading = false
        statusError = nil
        lastError = nil
        noteModelsVersion(from: json)

        if !wsConnected {
            wsConnected = true
            wsError = nil
            wsReconnectDelay = 1.0
            stopHTTPPolling()
            setSlowPolling()
        }
    }

    private func handleSubworkerStarted(_ json: [String: Any]) {
        guard let name = json["name"] as? String else { return }
        AppLog.d("Subworker started: \(name)")

        // Run boundary. The popup for this run opens on this very event, so the
        // previous run's transcript, todo list and subagent streams have to go
        // now — otherwise the fresh panel renders them as if they were this
        // run's, until the first delta of the new run lands.
        Task { @MainActor in LivestreamStore.shared.noteRunStarted(agent: name) }

        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].running = true
            subworkers[idx].lastError = nil
            subworkers[idx].lastErrorAt = nil
            recalculateCounts()
        }
        var startedInfo: [String: Any] = ["name": name]
        if let sid = json["session_id"] as? String { startedInfo["session_id"] = sid }
        NotificationCenter.default.post(name: Self.subworkerStartedNotification, object: nil, userInfo: startedInfo)
    }

    private func handleSubworkerCompleted(_ json: [String: Any]) {
        guard let name = json["name"] as? String else { return }
        AppLog.d("Subworker completed: \(name)")

        AppLog.important("WS-COMPLETED-RECEIVED \(name)")
        runCounts[name, default: 0] += 1
        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].running = false
            subworkers[idx].lastError = nil
            subworkers[idx].lastErrorAt = nil
            subworkers[idx].lastCompleted = Date()
        }
        recalculateCounts()
        var doneInfo: [String: Any] = ["name": name]
        if let sid = json["session_id"] as? String { doneInfo["session_id"] = sid }
        NotificationCenter.default.post(name: Self.subworkerCompletedNotification, object: nil, userInfo: doneInfo)
    }

    private func handleSubworkerCancelled(_ json: [String: Any]) {
        guard let name = json["name"] as? String else { return }
        AppLog.d("Subworker cancelled: \(name)")

        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].running = false
            subworkers[idx].lastError = nil
            subworkers[idx].lastErrorAt = nil
        }
        recalculateCounts()
    }

    private func handleSubworkerError(_ json: [String: Any]) {
        guard let name = json["name"] as? String else { return }
        guard let errorMsg = json["error"] as? String, !errorMsg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            AppLog.d("Subworker error event without message for \(name) — treating as plain completion, no badge")
            handleSubworkerCompleted(json)
            return
        }
        AppLog.d("Subworker error: \(name) - \(errorMsg) subs=\(subworkers.count) running=\(runningCount)")

        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].running = false
            subworkers[idx].lastError = errorMsg
            subworkers[idx].lastErrorAt = Date()
        }
        lastError = "\(name): \(errorMsg)"
        recalculateCounts()
        var errInfo: [String: Any] = ["name": name, "error": errorMsg]
        if let sid = json["session_id"] as? String { errInfo["session_id"] = sid }
        NotificationCenter.default.post(name: Self.subworkerCompletedNotification, object: nil, userInfo: errInfo)
    }

    private func handleDisconnect() {
        AppLog.d("WS disconnected subs=\(subworkers.count) running=\(runningCount) wsError=\(wsError ?? "-") statusError=\(statusError ?? "-")")
        clearPongState()
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        wsConnected = false
        statusError = "WebSocket disconnected"
        if subworkers.isEmpty {
            isLoading = false
        }
        startHTTPPolling()
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        AppLog.d("Scheduling reconnect in \(wsReconnectDelay)s")
        wsReconnectTimer?.invalidate()
        wsReconnectTimer = scheduleTimer(interval: wsReconnectDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectWebSocket()
            }
        }
        wsReconnectDelay = min(wsReconnectDelay * 2, 30.0)
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = scheduleTimer(interval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let task = self.wsTask else { return }
                if self.awaitingPong {
                    AppLog.d("Previous ping never answered (1/2) — tolerating, next ping decides")
                    self.awaitingPong = false
                    self.missedPongs += 1
                    return
                }
                let ping = URLSessionWebSocketTask.Message.string("{\"type\":\"ping\"}")
                task.send(ping) { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let error {
                            AppLog.d("Ping error: \(error.localizedDescription)")
                            self.handleDisconnect()
                        } else {
                            self.awaitingPong = true
                            self.lastPingAt = Date()
                            self.startPongWatchdog()
                        }
                    }
                }
            }
        }
    }

    private func startPongWatchdog() {
        pongWatchdog?.invalidate()
        pongWatchdog = scheduleTimer(interval: 10.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.awaitingPong else { return }
                self.awaitingPong = false
                self.missedPongs += 1
                if self.missedPongs >= 2 {
                    AppLog.d("No pong 2x in a row — reconnecting WS")
                    self.missedPongs = 0
                    self.handleDisconnect()
                } else {
                    AppLog.d("No pong within 10s (1/2) — tolerating, next ping decides")
                }
            }
        }
    }

    private func clearPongState() {
        awaitingPong = false
        pongWatchdog?.invalidate()
        pongWatchdog = nil
    }

    // MARK: - HTTP Polling

    private func startHTTPPolling() {
        guard pollTimer == nil else { return }
        AppLog.d("Starting HTTP status polling (5s)")
        pollInterval = 5.0
        pollTimer = scheduleTimer(interval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchStatus()
            }
        }
        Task { await fetchStatus() }
    }

    private func stopHTTPPolling() {
        AppLog.d("Stopping HTTP status polling")
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func setSlowPolling() {
        guard pollTimer == nil || pollInterval != 15.0 else { return }
        AppLog.d("HTTP status polling every 15s (WS backup)")
        pollInterval = 15.0
        pollTimer?.invalidate()
        pollTimer = scheduleTimer(interval: 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchStatus()
            }
        }
    }

    private func startServerHealthPolling() {
        serverHealthTimer?.invalidate()
        serverHealthTimer = scheduleTimer(interval: 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchServerHealth()
                if self?.availableModels.isEmpty == true {
                    self?.fetchModels()
                }
                self?.fetchMainAgent()
            }
        }
        Task { await fetchServerHealth() }
    }

    // MARK: - HTTP Requests

    func fetchStatus() async {
        guard let url = URL(string: "\(baseURL)/status") else { return }
        AppLog.d("Fetching /status")

        do {
            let (data, response) = try await session.data(for: EliaAuth.authorize(url))
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                statusError = "Status: HTTP \(http.statusCode)"
                isLoading = false
                return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let swArray = json["subworkers"] as? [[String: Any]] else {
                statusError = "Invalid /status response"
                isLoading = false
                return
            }

            var parsed: [SubworkerInfo] = []
            for dict in swArray {
                guard let name = dict["name"] as? String else { continue }
                let old = subworkers.first(where: { $0.name == name })
                let running = dict["running"] as? Bool ?? false
                let schedule = dict["schedule"] as? [String: Any]
                let sType = dict["schedule_type"] as? String ?? schedule?["type"] as? String
                let serverError = dict["last_error"] as? String
                // Keep a stable timestamp when the server repeats the same error string,
                // otherwise every poll creates a fresh Date() and the array never compares
                // equal — which re-publishes $subworkers and re-fires every subscriber.
                let errorAt: Date? = running ? nil : (serverError != nil ? (old?.lastError == serverError ? old?.lastErrorAt : Date()) : old?.lastErrorAt)
                let info = SubworkerInfo(
                    id: name,
                    name: name,
                    enabled: dict["enabled"] as? Bool ?? false,
                    running: running,
                    nextRun: dict["next_run"] as? String,
                    scheduleType: sType,
                    scheduleHours: schedule?["hours"] as? [Int],
                    scheduleMinute: schedule?["minute"] as? Int,
                    scheduleDays: schedule?["days"] as? [Int],
                    scheduleExpression: schedule?["expression"] as? String,
                    scheduleEvery: schedule?["every"] as? Int,
                    lastError: running ? nil : (serverError ?? old?.lastError),
                    lastErrorAt: errorAt,
                    lastCompleted: running ? nil : old?.lastCompleted,
                    model: dict["model"] as? String ?? old?.model,
                    variant: dict["variant"] as? String ?? old?.variant
                )
                parsed.append(info)
            }
            // Assign only on real change: unconditional assignment re-publishes
            // $subworkers every poll and re-fires the menu/icon/reconcile chain.
            if parsed != subworkers {
                subworkers = parsed
            }
            loadModelSelections()
            for sw in parsed {
                if let m = sw.model, !m.isEmpty { modelSelections[sw.name] = m }
                if let v = sw.variant { modelVariants[sw.name] = v }
            }
            recalculateCounts()
            isLoading = false
            statusError = nil
            AppLog.d("Status updated: \(parsed.count) subworkers")
            noteModelsVersion(from: json)
        } catch {
            statusError = error.localizedDescription
            isLoading = false
            AppLog.d("Status fetch error: \(error.localizedDescription)")
        }
    }

    func fetchServerHealth() async {
        guard let url = URL(string: "\(baseURL)/server/health") else { return }
        AppLog.d("Fetching /server/health")

        do {
            let (data, _) = try await session.data(for: EliaAuth.authorize(url))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            serverHealth = ServerHealth(
                state: json["state"] as? String ?? "unknown",
                healthStatus: json["health_status"] as? String ?? "unknown",
                pid: json["pid"] as? Int,
                restartCount: json["restart_count"] as? Int ?? 0
            )
            fetchMainAgent()
            AppLog.d("Server health: \(json["state"] as? String ?? "?")")
        } catch {
            AppLog.d("Server health fetch error: \(error.localizedDescription)")
        }
    }

    /// Trigger a subworker.
    ///
    /// - Parameter prompt: when set, it replaces the agent's `PROMPT.md` for
    ///   that run. The bridge takes it verbatim, so the caller must send the
    ///   full prompt — see `VoicePromptBuilder`.
    func triggerSubworker(_ name: String, prompt: String? = nil,
                          completion: ((Bool, String) -> Void)? = nil) {
        // Devin-direct routing: when the CLI config carries a model, agent
        // runs go straight to `devin acp` and never touch this bridge. The
        // running flag is flipped locally — it is what drives the topbar
        // icon, the menu status line, the notch island and the run popup.
        if DevinRunner.shared.isEnabled {
            if let idx = subworkers.firstIndex(where: { $0.name == name }) {
                subworkers[idx].running = true
                subworkers[idx].lastError = nil
                recalculateCounts()
            }
            DevinRunner.shared.run(agent: name, prompt: prompt) { [weak self] agent, error in
                guard let self,
                      let idx = self.subworkers.firstIndex(where: { $0.name == agent })
                else { return }
                self.subworkers[idx].running = false
                if let error, !error.isEmpty {
                    self.subworkers[idx].lastError = error
                    self.lastError = "\(agent): \(error)"
                }
                self.recalculateCounts()
            }
            completion?(true, "devin")
            return
        }
        guard let url = URL(string: "\(baseURL)/trigger/\(name)") else {
            completion?(false, "invalid trigger URL")
            return
        }
        AppLog.d("Triggering subworker: \(name)")
        var request = EliaAuth.authorize(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let model = modelSelections[name] ?? ""
        let variant = modelVariants[name] ?? ""
        var body: [String: String] = ["model": model, "variant": variant]
        if let prompt, !prompt.isEmpty {
            body["prompt"] = prompt
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            Task { @MainActor [weak self] in
                if let error {
                    AppLog.d("Trigger error: \(error.localizedDescription)")
                    self?.lastError = "Trigger failed: \(error.localizedDescription)"
                    completion?(false, error.localizedDescription)
                } else if let http = response as? HTTPURLResponse,
                          http.statusCode == 200 || http.statusCode == 202 {
                    AppLog.d("Triggered \(name) successfully")
                    if let idx = self?.subworkers.firstIndex(where: { $0.name == name }) {
                        self?.subworkers[idx].running = true
                        self?.subworkers[idx].lastError = nil
                    }
                    self?.recalculateCounts()
                    completion?(true, "bun")
                } else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                    AppLog.d("Trigger failed: \(name) status=\(status)")
                    self?.lastError = "Trigger failed: \(name) HTTP \(status)"
                    completion?(false, "HTTP \(status)")
                }
            }
        }.resume()
    }

    /// Subworkers with an enable/disable request still in flight. The menu shows
    /// a spinner row for these instead of a plain command, so the request is
    /// visible rather than looking like nothing happened.
    @Published private(set) var pendingToggles: Set<String> = []

    func enableSubworker(_ name: String) {
        guard let url = URL(string: "\(baseURL)/enable/\(name)") else { return }
        AppLog.d("Enabling subworker: \(name)")
        pendingToggles.insert(name)
        // Optimistic: flip immediately so UI moves agent to Active list without waiting for round-trip.
        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].enabled = true
            recalculateCounts()
        }
        var request = EliaAuth.authorize(url)
        request.httpMethod = "POST"

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingToggles.remove(name)
                if let error {
                    AppLog.d("Enable error: \(error.localizedDescription)")
                    self.lastError = "Enable failed: \(error.localizedDescription)"
                    if let idx = self.subworkers.firstIndex(where: { $0.name == name }) {
                        self.subworkers[idx].enabled = false
                        self.recalculateCounts()
                    }
                    NotificationCenter.default.post(name: Self.subworkerToggleNotification, object: nil)
                    return
                }
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    AppLog.d("Enable HTTP \(http.statusCode)")
                    self.lastError = "Enable failed: HTTP \(http.statusCode)"
                    if let idx = self.subworkers.firstIndex(where: { $0.name == name }) {
                        self.subworkers[idx].enabled = false
                        self.recalculateCounts()
                    }
                    NotificationCenter.default.post(name: Self.subworkerToggleNotification, object: nil)
                    return
                }
                if let idx = self.subworkers.firstIndex(where: { $0.name == name }) {
                    self.subworkers[idx].enabled = true
                    self.recalculateCounts()
                }
                self.lastError = nil
                NotificationCenter.default.post(name: Self.subworkerToggleNotification, object: nil)
                Task { await self.fetchStatus() }
            }
        }.resume()
    }

    func disableSubworker(_ name: String) {
        guard let url = URL(string: "\(baseURL)/disable/\(name)") else { return }
        AppLog.d("Disabling subworker: \(name)")
        pendingToggles.insert(name)
        // Optimistic: flip immediately so UI moves agent to Inactive list without waiting.
        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].enabled = false
            recalculateCounts()
        }
        var request = EliaAuth.authorize(url)
        request.httpMethod = "POST"

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingToggles.remove(name)
                if let error {
                    AppLog.d("Disable error: \(error.localizedDescription)")
                    self.lastError = "Disable failed: \(error.localizedDescription)"
                    if let idx = self.subworkers.firstIndex(where: { $0.name == name }) {
                        self.subworkers[idx].enabled = true
                        self.recalculateCounts()
                    }
                    NotificationCenter.default.post(name: Self.subworkerToggleNotification, object: nil)
                    return
                }
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    AppLog.d("Disable HTTP \(http.statusCode)")
                    self.lastError = "Disable failed: HTTP \(http.statusCode)"
                    if let idx = self.subworkers.firstIndex(where: { $0.name == name }) {
                        self.subworkers[idx].enabled = true
                        self.recalculateCounts()
                    }
                    NotificationCenter.default.post(name: Self.subworkerToggleNotification, object: nil)
                    return
                }
                if let idx = self.subworkers.firstIndex(where: { $0.name == name }) {
                    self.subworkers[idx].enabled = false
                    self.recalculateCounts()
                }
                NotificationCenter.default.post(name: Self.subworkerToggleNotification, object: nil)
                self.lastError = nil
                Task { await self.fetchStatus() }
            }
        }.resume()
    }

    func fetchLogs(for name: String, lines: Int = 50) async -> [String] {
        guard let url = URL(string: "\(baseURL)/logs/\(name)?lines=\(lines)") else { return [] }
        AppLog.d("Fetching logs for \(name)")

        do {
            let (data, _) = try await session.data(for: EliaAuth.authorize(url))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let logLines = json["lines"] as? [String] else { return [] }
            AppLog.d("Got \(logLines.count) log lines for \(name)")
            return logLines
        } catch {
            AppLog.d("Log fetch error: \(error.localizedDescription)")
            return []
        }
    }

// MARK: - Model Selection

    /// Plan §2.3 reader: accepts BOTH the legacy bare-string shape
    /// `{agent: "provider/model"}` and the new object shape
    /// `{agent: {model, variant}}`. Unknown shapes are skipped, never crash.
    func loadModelSelections() {
        guard let data = FileManager.default.contents(atPath: SubworkerModels.selectionsPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            modelSelections = [:]
            return
        }
        var models: [String: String] = [:]
        var variants: [String: String] = [:]
        for (agent, value) in json {
            if let model = value as? String {
                models[agent] = model
            } else if let obj = value as? [String: Any] {
                if let model = obj["model"] as? String { models[agent] = model }
                if let variant = obj["variant"] as? String { variants[agent] = variant }
            }
        }
        modelSelections = models
        // Only overwrite variant state when the file actually carries variants;
        // a legacy bare-string file must not wipe in-memory variant state.
        if !variants.isEmpty {
            for (agent, variant) in variants { modelVariants[agent] = variant }
        }
    }

    /// Plan §2.2: the server bumps `models_version` on every roster flip
    /// (GET /status + status_update). A bump means the /models snapshot we
    /// hold is stale → refetch, which re-fires modelsLoadedNotification so
    /// open menus rebuild live. No polling loop: this only runs on payloads
    /// the app already receives. Absent key (old server) → no-op.
    private func noteModelsVersion(from json: [String: Any]) {
        let version: Int? = {
            if let v = json["models_version"] as? Int { return v }
            if let v = json["models_version"] as? NSNumber { return v.intValue }
            return nil
        }()
        guard let version else { return }
        guard let last = lastSeenModelsVersion else {
            lastSeenModelsVersion = version
            return
        }
        guard version > last else { return }
        lastSeenModelsVersion = version
        AppLog.d("models_version bumped \(last) → \(version), refetching /models")
        fetchModels()
    }

    private var modelsFetchInFlight = false
    private var lastModelsFetchAt: Date?

    /// Refetch when the last good fetch is older than `seconds`. Called when the model
    /// menu opens, so a roster cached while the engine was restarting self-heals instead
    /// of staying stuck on the Zen-only list forever.
    func refreshModelsIfStale(olderThan seconds: TimeInterval = 30) {
        if modelsFetchInFlight { return }
        if let last = lastModelsFetchAt, Date().timeIntervalSince(last) < seconds { return }
        fetchModels()
    }

    func fetchModels() {
        guard let url = URL(string: "\(baseURL)/models") else { return }
        modelsFetchInFlight = true
        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { [weak self] data, _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.modelsFetchInFlight = false
                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let raw = json["models"] as? [[String: Any]] else { return }

                let options: [ModelOption] = raw.compactMap { m -> ModelOption? in
                    guard let id = m["id"] as? String else { return nil }
                    // Drop deprecated rows so the menu stays clean (opencode-TUI style).
                    guard (m["deprecated"] as? Bool ?? false) == false else { return nil }
                    return ModelOption(
                        id: id,
                        name: m["name"] as? String ?? id,
                        provider: m["provider"] as? String ?? "",
                        variants: m["variants"] as? [String] ?? [],
                        isNew: false,
                        isDeprecated: false
                    )
                }

                let favoriteProvider = "opencode"
                let favorites = options.filter { $0.provider == favoriteProvider }
                let rest = options.filter { $0.provider != favoriteProvider }
                self.availableModels = favorites + rest
                self.lastModelsFetchAt = Date()
                AppLog.d("Fetched \(options.count) models")
                NotificationCenter.default.post(name: Self.modelsLoadedNotification, object: nil)
            }
        }.resume()
    }

    func currentModel(for name: String) -> String {
        if let m = modelSelections[name], !m.isEmpty { return m }
        return subworkers.first(where: { $0.name == name })?.model ?? SubworkerModels.defaultModel
    }

    func currentVariant(for name: String) -> String {
        if let v = modelVariants[name], !v.isEmpty { return v }
        return subworkers.first(where: { $0.name == name })?.variant ?? ""
    }

    func setModel(_ modelID: String, variant: String, for name: String, providerBaseURL: String? = nil) {
        var updated = modelSelections
        updated[name] = modelID
        modelSelections = updated

        var updatedVariants = modelVariants
        updatedVariants[name] = variant
        modelVariants = updatedVariants

        if let idx = subworkers.firstIndex(where: { $0.name == name }) {
            subworkers[idx].model = modelID
            subworkers[idx].variant = variant.isEmpty ? nil : variant
        }

        // Plan §2.3 writer: persist {agent: {model, variant}} so the thinking
        // level survives restarts. Built from the full in-memory maps so one
        // save keeps every agent's selection, not just the edited one.
        var fileShape: [String: [String: String]] = [:]
        for (agent, model) in updated {
            fileShape[agent] = ["model": model, "variant": updatedVariants[agent] ?? ""]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fileShape, options: [.prettyPrinted, .sortedKeys]) else {
            lastError = "Model selection: invalid payload"
            return
        }
        do {
            try data.write(to: URL(fileURLWithPath: SubworkerModels.selectionsPath), options: .atomic)
            AppLog.d("Model for \(name) set to \(modelID) (\(variant))")
        } catch {
            AppLog.d("Model save error: \(error.localizedDescription)")
            lastError = "Model save failed: \(error.localizedDescription)"
        }
        pushModelToServer(modelID, variant: variant, for: name, providerBaseURL: providerBaseURL)
    }

    private func pushModelToServer(
        _ modelID: String,
        variant: String,
        for name: String,
        providerBaseURL: String? = nil
    ) {
        guard let url = URL(string: "\(baseURL)/status/\(name)") else { return }
        var request = EliaAuth.authorize(url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["model": modelID]
        if !variant.isEmpty { payload["variant"] = variant }
        // BunControl needs the address to create the provider entry. Without it a
        // local model persists in subworkers.json but the engine rejects the first
        // prompt with "model not found for provider ollama".
        if let providerBaseURL, !providerBaseURL.isEmpty {
            payload["provider_base_url"] = providerBaseURL
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                if let error {
                    self?.lastError = "Model sync failed: \(error.localizedDescription)"
                } else if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    var detail: String?
                    if let data,
                       let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        detail = body["detail"] as? String
                    }
                    self?.lastError = detail.map { "Model sync failed: \($0)" }
                        ?? "Model sync failed: HTTP \(http.statusCode)"
                } else if let data,
                          let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let registration = body["provider_registration"] as? [String: Any],
                          let registrationError = registration["error"] as? String {
                    // The PUT succeeded but the engine config could not be written.
                    // Keep the message visible instead of calling the selection good.
                    self?.lastError = "Model registration failed: \(registrationError)"
                } else {
                    self?.lastError = nil
                }
            }
        }.resume()
    }

    // MARK: - Services & API keys

    static let providersLoadedNotification = Notification.Name("EliaTopBarProvidersLoaded")

    /// Refresh the service catalogue + stored keys from the bridge `GET /providers`.
    func fetchProviders() {
        guard let url = URL(string: "\(baseURL)/providers") else { return }
        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { [weak self] data, _, _ in
            Task { @MainActor [weak self] in
                guard let self, let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let raw = json["services"] as? [[String: Any]] else { return }
                self.providers = raw.compactMap { s -> ServiceInfo? in
                    guard let id = s["id"] as? String else { return nil }
                    let keys: [ServiceKey] = (s["keys"] as? [[String: Any]] ?? []).compactMap { k in
                        guard let hash = k["hash"] as? String else { return nil }
                        return ServiceKey(
                            hash: hash,
                            mask: k["mask"] as? String ?? hash,
                            label: k["label"] as? String ?? "",
                            active: k["active"] as? Bool ?? false
                        )
                    }
                    return ServiceInfo(
                        id: id,
                        name: s["name"] as? String ?? id,
                        connected: s["connected"] as? Bool ?? false,
                        hasKey: s["has_key"] as? Bool ?? false,
                        modelsCount: s["models_count"] as? Int ?? 0,
                        activeKey: s["active_key"] as? String,
                        keys: keys
                    )
                }
                NotificationCenter.default.post(name: Self.providersLoadedNotification, object: nil)
            }
        }.resume()
    }

    /// One write against the bridge `/providers/{id}/…` key routes, then a refresh.
    /// `path` is relative to `…/providers/{id}/` — "key", "keys", "keys/<hash>",
    /// "keys/<hash>/active".
    private func serviceRequest(_ id: String, method: String, path: String, body: [String: Any]? = nil) {
        guard let url = URL(string: "\(baseURL)/providers/\(id)/\(path)") else { return }
        var request = EliaAuth.authorize(url)
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let error {
                    self.lastError = "Service update failed: \(error.localizedDescription)"
                } else if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    var detail: String?
                    if let data, let b = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        detail = b["detail"] as? String
                    }
                    self.lastError = detail.map { "Service update failed: \($0)" }
                        ?? "Service update failed: HTTP \(http.statusCode)"
                } else {
                    self.lastError = nil
                }
                self.fetchProviders()
            }
        }.resume()
    }

    func addProviderKey(_ id: String, key: String, label: String) {
        serviceRequest(id, method: "POST", path: "keys", body: ["apiKey": key, "label": label])
    }

    func activateProviderKey(_ id: String, hash: String) {
        serviceRequest(id, method: "PUT", path: "keys/\(hash)/active")
    }

    func deleteProviderKey(_ id: String, hash: String) {
        serviceRequest(id, method: "DELETE", path: "keys/\(hash)")
    }

    func clearProviderKeys(_ id: String) {
        serviceRequest(id, method: "DELETE", path: "key")
    }

    // MARK: - Main Agent

    func fetchMainAgent() {
        guard let url = URL(string: "\(baseURL)/main-agent") else { return }
        URLSession.shared.dataTask(with: EliaAuth.authorize(url)) { [weak self] data, _, _ in
            Task { @MainActor [weak self] in
                guard let self, let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let name = json["name"] as? String, !name.isEmpty else { return }
                if name != self.mainAgentName {
                    self.mainAgentName = name
                }
            }
        }.resume()
    }

    func setMainAgent(_ name: String) {
        guard let url = URL(string: "\(baseURL)/main-agent") else { return }
        var request = EliaAuth.authorize(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["name": name])

        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            Task { @MainActor [weak self] in
                if let error {
                    self?.lastError = "Main agent set failed: \(error.localizedDescription)"
                } else if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    self?.lastError = "Main agent set failed: HTTP \(http.statusCode)"
                } else {
                    self?.mainAgentName = name
                }
            }
        }.resume()
    }

    // MARK: - Next Run Helpers

    private static let isoParser: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parseNextRun(_ string: String?) -> Date? {
        guard let string else { return nil }
        return isoParser.date(from: string)
    }

    func nextRunDate(for sw: SubworkerInfo, now: Date = Date()) -> Date? {
        if let date = Self.parseNextRun(sw.nextRun), date > now { return date }
        guard sw.enabled else { return nil }
        let calendar = Calendar.current
        if sw.scheduleType == "interval", let hours = sw.scheduleHours, !hours.isEmpty {
            let minute = sw.scheduleMinute ?? 0
            for hour in hours.sorted() {
                if let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now), candidate > now {
                    if let days = sw.scheduleDays, !days.isEmpty {
                        let w = calendar.component(.weekday, from: candidate) - 1
                        if !days.contains(w) { continue }
                    }
                    return candidate
                }
            }
            var dayOffset = 1
            while dayOffset < 8 {
                guard let day = calendar.date(byAdding: .day, value: dayOffset, to: now) else { break }
                if let days = sw.scheduleDays, !days.isEmpty {
                    let w = calendar.component(.weekday, from: day) - 1
                    if !days.contains(w) { dayOffset += 1; continue }
                }
                if let h = hours.sorted().first, let cand = calendar.date(bySettingHour: h, minute: minute, second: 0, of: day) { return cand }
                dayOffset += 1
            }
            return nil
        }
        if sw.scheduleType == "every", let every = sw.scheduleEvery, every > 0 {
            let hours = sw.scheduleHours
            let minuteCandidates: [Int] = {
                if every >= 60 && every % 60 == 0 { return [0] }
                if 60 % every == 0 {
                    return stride(from: 0, to: 60, by: every).map { Int($0) }
                }
                var r: [Int] = []; var m = 0; while m < 60 { r.append(m); m += every }; return r
            }()
            var cursor = now.addingTimeInterval(60)
            for _ in 0..<(48*60) {
                let comps = calendar.dateComponents([.hour, .minute], from: cursor)
                guard let h = comps.hour, let m = comps.minute else { break }
                let minuteMatch = minuteCandidates.contains(m)
                let hourMatch = hours == nil || hours!.isEmpty || hours!.contains(h)
                let dayMatch: Bool = {
                    guard let days = sw.scheduleDays, !days.isEmpty else { return true }
                    let w = calendar.component(.weekday, from: cursor) - 1
                    return days.contains(w)
                }()
                if minuteMatch && hourMatch && dayMatch {
                    if let cand = calendar.date(bySettingHour: h, minute: m, second: 0, of: cursor), cand > now { return cand }
                }
                cursor = cursor.addingTimeInterval(60)
            }
            return nil
        }
        return nil
    }

    /// Minutes under 2h ("45m"), hours beyond ("3h"), "due" when overdue.
    static func countdownLabel(until date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let seconds = Int(date.timeIntervalSince(now))
        if seconds <= 0 { return "due" }
        if seconds < 60 { return "<1m" }
        let minutes = seconds / 60
        if minutes < 120 { return "\(minutes)m" }
        return "\(minutes / 60)h"
    }

    // MARK: - Helpers

    private func recalculateCounts() {
        let running = subworkers.filter(\.running).count
        let enabled = subworkers.filter(\.enabled).count
        // Same-value assignment still re-publishes, so guard both counters.
        if running != runningCount { runningCount = running }
        if enabled != totalEnabled { totalEnabled = enabled }
        AppLog.d("Counts: \(runningCount) running / \(totalEnabled) enabled")
    }

    /// Running agents in stable list order (server/subworkers.json order):
    /// new agents append at the end, finished ones drop out, nothing reshuffles.
    /// Other fleetOrderMode values (runs_desc/runs_asc/latest_msg/alpha) still resort on demand.
    func sortedRunningNames() -> [String] {
        let running = subworkers.filter(\.running)
        switch fleetOrderMode {
        case "runs_desc":
            return running.sorted { runCounts[$0.name, default: 0] > runCounts[$1.name, default: 0] }.map(\.name)
        case "runs_asc":
            return running.sorted { runCounts[$0.name, default: 0] < runCounts[$1.name, default: 0] }.map(\.name)
        case "latest_msg":
            return running.sorted { (lastActivity[$0.name] ?? .distantPast) > (lastActivity[$1.name] ?? .distantPast) }.map(\.name)
        case "alpha":
            return running.map(\.name).sorted()
        default:
            return running.map(\.name)
        }
    }

    /// Most recent known session moment: live streaming activity or last completion.
    func recency(_ name: String) -> Date {
        let stream = lastActivity[name] ?? .distantPast
        let completed = subworkers.first(where: { $0.name == name })?.lastCompleted ?? .distantPast
        return max(stream, completed)
    }
}

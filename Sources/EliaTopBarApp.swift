import SwiftUI
import AppKit
import Combine
import ServiceManagement
import UserNotifications
import EliaTopBarKit

@main
struct EliaTopBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

final class SubworkerHoverHandler: NSObject {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?

    func mouseEntered(with event: NSEvent) {
        onEnter?()
    }

    func mouseExited(with event: NSEvent) {
        onExit?()
    }
}

/// Menu-bar toast. One shape for every long action: a spinner while it runs,
/// then an emoji verdict with the reason. `elapsedFrom` is set only while the
/// action is running, so the counter ticks as proof of progress rather than
/// freezing on a panel that looks hung.
private struct TopbarToastView: View {
    let emoji: String
    let message: String
    var spinning: Bool = false
    var elapsedFrom: Date?

    private var elapsedText: String {
        guard let elapsedFrom else { return "" }
        let s = max(0, Int(Date().timeIntervalSince(elapsedFrom)))
        return String(format: " %ds", s)
    }

    var body: some View {
        HStack(spacing: 8) {
            if spinning {
                ProgressView().controlSize(.small)
            } else {
                Text(emoji).font(.system(size: 13))
            }
            Text(message + elapsedText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 2)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var scheduleWindow: NSWindow?
    private var localModelWindow: NSWindow?
    private var devinWindow: NSWindow?
    private var colimaManager: ColimaManager!
    private var opencodeServerManager: OpenCodeServerManager!
    private var subworkerManager: SubworkerManager!
    /// The voice feature: capture → Whisper → wake phrase → subworker.
    private var voiceRouter: VoiceCommandRouter!
    private var cancellables = Set<AnyCancellable>()
    private var logPopover: NSPopover?
    /// Nil-ing an NSHostingController can skip SwiftUI onDisappear, so we hold
    /// the view to release its timers explicitly on every close path.
    private var logPopoverView: LogPopoverView?
    private var mainMenu: NSMenu?
    private var topbarSettingsWindow: NSWindow?
    /// Hit-test geometry for the merged icon: photos zone + banner zone.
    private var iconPhotosStartX: CGFloat = 0
    // X of the primary base inside the composed icon (0 when fleet is right
    // of / absent; fleetWidth when fleet photos sit left). The animated ring
    // overlay must be drawn here, not at x=0.
    private var iconBaseStartX: CGFloat = 0
    private var iconCellWidth: CGFloat = 0
    private var iconPhotoCount: Int = 0
    private var iconPhotoNames: [String] = []
    private var subworkerLogPopover: NSPopover?
    private var subworkerLogPopoverView: LogPopoverView?
    private var subworkerLogPopoverName: String?
    /// Invisible 1pt anchor panel for notch-centered log popovers. MUST stay
    /// alive + ordered in while the popover is shown (see showLogPopoverBelowNotch).
    private var notchLogAnchorPanel: NSPanel?
    private var tunnelProgressController: TunnelProgressPanelController?
    private var tunnelStatusCache: [String: Any]?
    private var tunnelStatusInFlight = false
    private var tunnelPollTimer: Timer?
    private var previousRunningNames: Set<String> = []
    private var seenFirstSubworkerSnapshot = false
    private var menuRebuildThrottleWorkItem: DispatchWorkItem?
    private var statusItemWatchdog: Timer?
    private var statusItemDispatchWatchdog: DispatchSourceTimer?
    private var countdownRefreshTimer: Timer?
    private var countdownIdleTimer: Timer?
    private static let tunnelActiveInterval: TimeInterval = 30.0
    private var lastMenuHash: Int = 0
    private var isMenuOpen = false
    private weak var openModelMenu: NSMenu?
    private var openModelAgent: String?
    /// The Services submenu currently open, so a key change rebuilds it in place.
    private weak var openServicesMenu: NSMenu?
    static let servicesMenuID = "──elia-services──"
    private var topbarToastPanel: NSPanel?
    private var toastHideWorkItem: DispatchWorkItem?
    // MARK: - Overflow → notch island (LEFT of camera)
    private var isOverflowed = false
    private var overflowOcclusionObserver: NSObjectProtocol?
    private var overflowPollTimer: Timer?
    private var overflowDebounceWork: DispatchWorkItem?
    private var lastOverflowNotifyAt: Date = .distantPast
    private var agentIconsPlacement: String {
        get {
            let v = UserDefaults.standard.string(forKey: "agentIconsPlacement")
            return (v == nil || v!.isEmpty) ? "left" : v!
        }
        set { UserDefaults.standard.set(newValue, forKey: "agentIconsPlacement") }
    }
    private var useNotchIsland: Bool {
        agentIconsPlacement == "left" || (agentIconsPlacement == "auto" && isOverflowed)
    }

    private func logDrop(_ msg: String) {
        BoundedLogWriter.sharedDrop.log(msg)
        AppLog.d(msg)
    }

    private func detectNewlyRunningAgents() {
        let running = Set(subworkerManager.subworkers.filter(\.running).map(\.name))
        logDrop("detect running=\(running) prev=\(previousRunningNames) isFirst=\(!seenFirstSubworkerSnapshot) duration=\(effectiveRunPopupDuration) max=\(maxConcurrentDrops) windowNil=\(statusItem.button?.window==nil) panels=\(RunPopupController.shared.panelCount)")
        defer {
            previousRunningNames = running
            seenFirstSubworkerSnapshot = true
        }
        let isFirst = !seenFirstSubworkerSnapshot
        if isFirst {
            return
        }
        let duration = effectiveRunPopupDuration
        guard duration > 0 else { return }
        let newly = running.subtracting(previousRunningNames)
            .filter { !RunPopupController.shared.hasPanel(for: $0) }
            // Enabling an agent flips it to running, which used to fire the drop
            // popup saying "agent is done". That reads wrong for a toggle: the
            // run has only just been requested. The menu shows an in-flight row
            // for it instead.
            .filter { !self.suppressDropFor.contains($0) }
        guard !newly.isEmpty else { return }
        let dropX = menuBarAnchorX()
        let limited = Array(newly.sorted().prefix(maxConcurrentDrops - RunPopupController.shared.panelCount))
         guard !limited.isEmpty else { return }
         for name in limited {
             RunPopupController.shared.show(for: name, dropX: dropX, duration: duration, baseURL: subworkerManager.currentBaseURL, openedForRunStart: true)
         }
     }
     @objc private func handleRunPopupEnabledChanged() {
         let running = Set(subworkerManager.subworkers.filter(\.running).map(\.name))
        guard !running.isEmpty else { return }
        let duration = effectiveRunPopupDuration
        guard duration > 0 else { return }
        let dropX = menuBarAnchorX()
        let available = maxConcurrentDrops - RunPopupController.shared.panelCount
        guard available > 0 else { return }
        let limited = Array(running.filter { !RunPopupController.shared.hasPanel(for: $0) }.sorted().prefix(available))
         for name in limited {
             RunPopupController.shared.show(for: name, dropX: dropX, duration: duration, baseURL: subworkerManager.currentBaseURL, openedForRunStart: true)
         }
     }
     @objc private func handleShowMiniBubble(_ note: Notification) {
        guard let name = note.userInfo?["name"] as? String else { return }
        let dropX = menuBarAnchorX()
         let dur = effectiveRunPopupDuration == 0 ? 10 : effectiveRunPopupDuration
         RunPopupController.shared.show(for: name, dropX: dropX, duration: dur, baseURL: subworkerManager.currentBaseURL, disableAutoClose: true)
     }
     @objc private func handleCloseLogViewer() { closeAllLogPopovers() }
    @objc private func handleOpenTopbarSettings() {
        if let w = topbarSettingsWindow { w.close() }
        DispatchQueue.main.async { [weak self] in self?.openTopbarSettings(NSMenuItem()) }
    }

    /// Held only while something needs live updates. Held 24/7 from
    /// launch this was the top battery consumer macOS energy diagnostics flagged.
    private var appNapActivity: NSObjectProtocol?

    private func anyLiveUIVisible() -> Bool {
        isMenuOpen
            || RunPopupController.shared.panelCount > 0
            || logPopover?.isShown == true
            || subworkerLogPopover?.isShown == true
            || (topbarSettingsWindow?.isVisible ?? false)
            || (scheduleWindow?.isVisible ?? false)
            || (localModelWindow?.isVisible ?? false)
            || (devinWindow?.isVisible ?? false)
            || (tunnelProgressController != nil)
            || subworkerManager.runningCount > 0
    }

    private func updateNapAssertion() {
        if anyLiveUIVisible() {
            guard appNapActivity == nil else { return }
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled],
                reason: "EliaTopBar status-bar live updates"
            )
        } else if let activity = appNapActivity {
            ProcessInfo.processInfo.endActivity(activity)
            appNapActivity = nil
        }
    }

    /// App Nap throttles timers while we hold no assertion, so refresh the
    /// status item the moment the user comes back to the app.
    func applicationDidBecomeActive(_ notification: Notification) {
        updateNapAssertion()
        ensureStatusItemAlive()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installExceptionTrap()

        colimaManager = ColimaManager()
        opencodeServerManager = OpenCodeServerManager()
        opencodeServerManager.onOutcome = { [weak self] outcome in
            // The spinner has to become an emoji the moment the action settles,
            // otherwise the panel sits on "Starting…" long after the server is up.
            guard let self else { return }
            let verb = outcome.action == .start ? "started" : "stopped"
            self.showTopbarToast(
                emoji: outcome.ok ? "✅" : "❌",
                message: outcome.ok ? "Rust Server \(verb) — \(outcome.message)" : outcome.message,
                spinning: false,
                // A failure stays up long enough to read the reason; a success
                // only needs to confirm.
                autoHideAfter: outcome.ok ? 2.5 : 6.0
            )
            // The bridge is now listening on a port the WebSocket was already
            // failing to reach, so reconnect through the same path the
            // 🔄 Reconnect item uses. Without it the menu keeps reading
            // "Disconnected" with an empty agent list until something else
            // happens to retry — and Start looks like it half-worked.
            if outcome.ok, outcome.action == .start {
                self.reconnectServer()
            }
        }
        subworkerManager = SubworkerManager()
        setupVoiceRouter()

        // LSUIElement apps do not always receive `application(_:open:)` for
        // URL events. Register the Apple Event handler explicitly, so
        // `elia://` links reach the voice router.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        // Touch the bridge singleton at launch. Its health poll starts in init(),
        // and until something referenced it the timer never ran, so the server
        // state stayed .stopped and Stop stayed greyed out while the server was
        // actually up. Opening the menu was the only thing that started it.
        SubworkerServerManager.shared.refresh()

        // Restore persisted server URL
        if let savedURL = UserDefaults.standard.string(forKey: "subworkerServerURL") {
            subworkerManager.updateBaseURL(savedURL)
        }
        subworkerManager.start()
        subworkerManager.fetchModels()

        // Local trigger endpoint for the macOS popup daemon: a "confirm" click
        // has to go through the same path as the menu, otherwise a Devin agent
        // would be triggered on the Bun bridge instead of `devin acp`.
        TriggerServer.shared.onTrigger = { [weak self] name, prompt, respond in
            guard let self else {
                respond(false, "EliaTopBar is shutting down")
                return
            }
            let roster = self.subworkerManager.subworkers
            if !roster.isEmpty, !roster.contains(where: { $0.name == name }) {
                respond(false, "unknown agent '\(name)'")
                return
            }
            let routed = DevinRunner.shared.isEnabled ? "devin" : "bun"
            self.subworkerManager.triggerSubworker(name, prompt: prompt) { ok, detail in
                respond(ok, ok ? routed : detail)
            }
        }
        TriggerServer.shared.start()
        NotificationCenter.default.addObserver(self, selector: #selector(handleRunPopupEnabledChanged), name: .eliaRunPopupEnabledChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleShowMiniBubble(_:)), name: .eliaShowMiniBubble, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleCloseLogViewer), name: .eliaCloseLogViewer, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleOpenTopbarSettings), name: .eliaOpenTopbarSettings, object: nil)

        setupStatusItem()
        setupMenu()
        installWakeObservers()

        Publishers.MergeMany(
            colimaManager.$instances.map { _ in () }.eraseToAnyPublisher(),
            colimaManager.$loadState.map { _ in () }.eraseToAnyPublisher(),
            colimaManager.$actionError.map { _ in () }.eraseToAnyPublisher(),
            opencodeServerManager.$status.map { _ in () }.eraseToAnyPublisher(),
            opencodeServerManager.$version.map { _ in () }.eraseToAnyPublisher(),
            opencodeServerManager.$otherServers.map { _ in () }.eraseToAnyPublisher(),
            opencodeServerManager.$actionError.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$wsConnected.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$runningCount.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$wsError.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$lastError.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$subworkers.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$serverHealth.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$isLoading.map { _ in () }.eraseToAnyPublisher(),
            subworkerManager.$statusError.map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] _ in
            guard let self else { return }
            self.updateStatusIcon()
            self.throttledSetupMenu()
            self.reconcileSubworkerStatusItems()
            self.refreshNotchIsland()
            // Drop was never firing: defined but never called. Real agent runs
            // arrive here via $subworkers/$runningCount — Test button bypasses this.
            self.detectNewlyRunningAgents()
        }
        .store(in: &cancellables)

        NotificationCenter.default.addObserver(forName: SubworkerManager.subworkerToggleNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resetMenuHashAndRebuild()
        }
        NotificationCenter.default.addObserver(forName: SubworkerManager.modelsLoadedNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let menu = self.openModelMenu, let agent = self.openModelAgent else { return }
            self.populateModelMenu(menu, agentName: agent)
        }
        NotificationCenter.default.addObserver(forName: SubworkerManager.providersLoadedNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let menu = self.openServicesMenu else { return }
            self.populateServicesMenu(menu)
        }

        // Cloudflare tunnel status — keep the menu line fresh (30s cadence).
        refreshTunnelStatus()
        let t = Timer.scheduledTimer(withTimeInterval: Self.tunnelActiveInterval, repeats: true) { [weak self] _ in
            self?.refreshTunnelStatus()
        }
        RunLoop.main.add(t, forMode: .common)
        tunnelPollTimer = t
        startStatusItemWatchdog()
        startOverflowMonitor()
        startCountdownRefresh()

        if SelfTest.burst > 0 { runBurstTest(); return }
        if SelfTest.cycles > 0 { runSelfTest() }
        if SelfTest.modelMenuCheck { runModelMenuCheck() }
        // Hold the key dialog open so an external `screencapture` can prove its width.
        if let service = ProcessInfo.processInfo.environment["ELIATOPBAR_SELFTEST_KEYPOPUP"], !service.isEmpty {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.promptForAPIKey(serviceID: service) }
        }
    }

    /// End-to-end check for the model submenu (ELIATOPBAR_SELFTEST_MODELMENU).
    /// Drives the two entry points AppKit itself uses — `menuNeedsUpdate` when
    /// the submenu opens, `sendAction` when an item is clicked — because the
    /// status item is a LSUIElement extra that GUI automation cannot reach.
    private func runModelMenuCheck() {
        NSApp.setActivationPolicy(.accessory)

        var agent = "elia"
        var modelMenu: NSMenu?
        // The roster arrives over the bridge; wait for it so the real agent
        // hierarchy is exercised, not a synthetic menu.
        for _ in 0..<12 {
            if let loaded = subworkerManager.subworkers.first?.name { agent = loaded }
            setupMenu()
            if let menu = mainMenu, let found = findModelMenu(agent: agent, in: menu) {
                modelMenu = found
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        }

        guard let modelMenu else {
            print("MODELMENU FAIL no model submenu for \(agent) (subworkers=\(subworkerManager.subworkers.count))")
            fflush(stdout)
            exit(1)
        }

        menuNeedsUpdate(modelMenu)
        let titles = modelMenu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        print("MODELMENU agent=\(agent) items=\(titles.count)")
        let providerSet = Set(subworkerManager.availableModels.map { $0.provider })
        print("MODELMENU providers=\(providerSet.sorted().joined(separator: ",")) availableModels=\(subworkerManager.availableModels.count)")
        for (index, title) in titles.prefix(8).enumerated() { print("  [\(index)] \(title)") }

        let nonSeparators = modelMenu.items.filter { !$0.isSeparatorItem }
        let firstTitle = nonSeparators.first?.title ?? ""
        let topIsServices = firstTitle.contains("Services")
        let localItem = nonSeparators.first { $0.title.contains("Local model") }

        var clicked = false
        if let localItem, let action = localItem.action {
            clicked = NSApp.sendAction(action, to: localItem.target, from: localItem)
        }

        RunLoop.main.run(until: Date().addingTimeInterval(3.0))
        let window = localModelWindow
        print("MODELMENU top=\(topIsServices ? "PASS" : "FAIL") hasLocal=\(localItem != nil ? "PASS" : "FAIL") first=\(firstTitle)")
        print("MODELMENU click=\(clicked ? "PASS" : "FAIL") window=\(window.map { "visible=\($0.isVisible) frame=\($0.frame)" } ?? "nil")")
        print("MODELMENU windowID=\(windowNumber(titled: "Local Model").map(String.init) ?? "nil")")

        // ── Services submenu proof: the multi-key provider list ──
        if let root = mainMenu, let services = findMenu(id: Self.servicesMenuID, in: root) {
            menuNeedsUpdate(services)
            for _ in 0..<12 where subworkerManager.providers.isEmpty {
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            }
            menuNeedsUpdate(services)
            let serviceTitles = services.items.map { $0.isSeparatorItem ? "---" : $0.title }
            print("SERVICESMENU providers=\(subworkerManager.providers.count) items=\(serviceTitles.count)")
            for (index, title) in serviceTitles.prefix(6).enumerated() { print("  [s\(index)] \(title)") }
        } else {
            print("SERVICESMENU FAIL no services submenu")
        }
        fflush(stdout)

        // Held open so an external `screencapture -l <id>` can prove the render.
        let hold = SelfTest.holdSeconds > 0 ? SelfTest.holdSeconds : 6
        RunLoop.main.run(until: Date().addingTimeInterval(hold))
        exit(topIsServices && localItem != nil && clicked && window != nil ? 0 : 1)
    }

    private func findModelMenu(agent: String, in menu: NSMenu) -> NSMenu? {
        for item in menu.items {
            guard let submenu = item.submenu else { continue }
            if submenu.identifier?.rawValue == agent { return submenu }
            if let found = findModelMenu(agent: agent, in: submenu) { return found }
        }
        return nil
    }

    private func findMenu(id: String, in menu: NSMenu) -> NSMenu? {
        for item in menu.items {
            guard let submenu = item.submenu else { continue }
            if submenu.identifier?.rawValue == id { return submenu }
            if let found = findMenu(id: id, in: submenu) { return found }
        }
        return nil
    }

    private func windowNumber(titled title: String) -> Int? {
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return infos.first { ($0[kCGWindowName as String] as? String) == title }?[kCGWindowNumber as String] as? Int
    }

    private var burstPanelProbe: SelfTest.WeakBox?

    private func runBurstTest() {
        let baseURL = subworkerManager.currentBaseURL
        let names = subworkerManager.subworkers.map(\.name)
        let n = SelfTest.burst
        SelfTest.runBurst(count: n, repeats: SelfTest.burstRepeats,
                          openAll: { [weak self] in
                              guard let self else { return }
                              let dropX = self.menuBarAnchorX()
                              for i in 0..<n {
                                  let name = names.isEmpty ? "burst-\(i)" : names[i % names.count]
                                  RunPopupController.shared.show(for: name, dropX: dropX, duration: 30, baseURL: baseURL, showSessionSelector: false, disableAutoClose: true)
                              }
                              self.burstPanelProbe = SelfTest.WeakBox(RunPopupController.shared.anyPanelForTest)
                          },
                          closeAll: { RunPopupController.shared.closeAllUnlocked() },
                          probe: { [weak self] in
                              guard let self else { return "" }
                              let alive = self.burstPanelProbe?.value != nil
                              return self.selftestProbe() + " probeAlive=\(alive)"
                          })
    }

    private func runSelfTest() {
        let baseURL = subworkerManager.currentBaseURL
        let agents = subworkerManager.subworkers.map(\.name)
        // Distinct name per cycle so a reused panel is forced to show the NEW agent:
        // if SwiftUI kept @State across the reused NSHostingView's rootView
        // swap, the header would still read the previous cycle's agent.
        let name = { (i: Int) in agents.isEmpty ? "selftest-agent-\(i)" : (agents[i % agents.count]) }
        SelfTest.run(cycles: SelfTest.cycles,
                     openPopup: { [weak self] i in
                         guard let self else { return }
                         self.RunPopupController_runShow(name(i), baseURL: baseURL)
                     },
                     closePopup: { RunPopupController.shared.closeAllUnlocked() },
                     openLog: { [weak self] i in
                         self?.showSubworkerLogPopover(for: name(i), button: self?.statusItem.button)
                     },
                     closeLog: { [weak self] in self?.closeAllLogPopovers() },
                     probe: { [weak self] in self?.selftestProbe() ?? "" })
    }

    private func selftestProbe() -> String {
        let ls = LivestreamStore.shared
        let panels = RunPopupController.shared.panelCount
        let windows = NSApp.windows.count
        return "subStreams=\(ls.subagentStreams.count) streams=\(ls.streams.count) panels=\(panels) pooled=\(RunPopupController.shared.pooledPanelCount) windows=\(windows) bind=[\(RunPopupController.shared.verifyBindings())] grok=\(GrokStyles.cacheSizes()) md=\(MarkdownView.cacheSize())"
    }

    @MainActor
    private func RunPopupController_runShow(_ name: String, baseURL: String) {
        // duration must be > 0: show() aborts on 0, which silently made every
        // popup cycle in this harness a no-op.
        RunPopupController.shared.show(for: name, dropX: menuBarAnchorX(), duration: 30, baseURL: baseURL, showSessionSelector: true, disableAutoClose: true)
    }

    /// Logs the exact AppKit complaint on the next NSException before death.
    /// Swift cannot catch ObjC exceptions, so without this the reason string
    /// is lost (release builds are silent). See docs/CRASH_PLAN_2026-09-17.md.
    private func installExceptionTrap() {
        NSSetUncaughtExceptionHandler { exc in
            let body = "EXC \(exc.name.rawValue): \(exc.reason ?? "-")\n\(exc.callStackSymbols.prefix(25).joined(separator: "\n"))\n"
            let url = URL(fileURLWithPath: "/tmp/EliaTopBar-exceptions.log")
            if let data = body.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: url.path),
                   let h = try? FileHandle(forWritingTo: url) {
                    h.seekToEndOfFile(); h.write(data); try? h.close()
                } else { try? data.write(to: url) }
            }
        }
    }

    // MARK: - Wake / Display / Network heal

    private func installWakeObservers() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(handleSystemWake(_:)), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(handleSystemWake(_:)), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(handleSystemWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleBecomeActive(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleDisplayChange(_:)), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(handleSystemWake(_:)), name: .init("com.apple.system.clockChanged"), object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleNetworkPathChange(_:)), name: SubworkerManager.networkPathChangedNotification, object: nil)
    }

    @objc private func handleDisplayChange(_ note: Notification) {
        AppLog.d("Display change: \(note.name.rawValue) — re-asserting statusItem")
        ensureStatusItemAlive()
        throttledSetupMenu()
        updateStatusIcon()
        evaluateOverflow()
    }

    private func startOverflowMonitor() {
        if let w = statusItem.button?.window {
            overflowOcclusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: w, queue: .main
            ) { [weak self] _ in self?.overflowOcclusionFired() }
        }
        overflowPollTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.evaluateOverflow()
        }
        RunLoop.main.add(t, forMode: .common)
        overflowPollTimer = t
        evaluateOverflow()
    }

    private func overflowOcclusionFired() {
        overflowDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.evaluateOverflow() }
        overflowDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func evaluateOverflow() {
        guard statusItem.button?.window != nil else { return }
        if overflowOcclusionObserver == nil, let w = statusItem.button?.window {
            overflowOcclusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: w, queue: .main
            ) { [weak self] _ in self?.overflowOcclusionFired() }
        }
        var hidden = false
        if statusItem.isVisible, let win = statusItem.button?.window {
            hidden = !win.occlusionState.contains(.visible)
            if !hidden, win.frame.height < 24, win.frame.origin.y < 0 { hidden = true }
        }
        if hidden != isOverflowed { setOverflowed(hidden) }
        refreshNotchIsland()
    }

    private func setOverflowed(_ hidden: Bool) {
        isOverflowed = hidden
        logDrop("overflow changed hidden=\(hidden) placement=\(agentIconsPlacement)")
        throttledSetupMenu()
        refreshNotchIsland()
        guard hidden else { return }
        if Date().timeIntervalSince(lastOverflowNotifyAt) < 3600 { return }
        lastOverflowNotifyAt = Date()
        notifyOverflow()
    }

    private func notifyOverflow() {
        let n = subworkerManager.subworkers.filter(\.running).count
        let content = UNMutableNotificationContent()
        content.title = "EliaTopBar icons hidden"
        content.body = "Menu bar is full — \(n) agent(s) moved LEFT of the notch."
        let req = UNNotificationRequest(identifier: "elia-topbar-overflow", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private func notchCenterX() -> CGFloat {
        guard let screen = NSScreen.main else { return menuBarAnchorX() }
        return screen.frame.midX
    }

    private func refreshNotchIsland() {
        let agents = subworkerManager.subworkers.map {
            NotchIslandAgent(name: $0.name, running: $0.running, hasError: $0.lastError != nil, photo: ProfilePhotos.shared.photo(for: $0.name))
        }
        let server = NotchIslandServerState(
            wsConnected: subworkerManager.wsConnected,
            serverHealthy: subworkerManager.serverHealth?.healthStatus == "healthy",
            colimaRunning: colimaManager.hasRunningInstance
        )
        if useNotchIsland {
            NotchIslandController.shared.show(
                agents: agents,
                server: server,
                onAgentClick: { [weak self] name in self?.openAgentFromIsland(name) },
                onPrimaryClick: { [weak self] in self?.openMainMenuFromIsland() }
            )
        } else {
            NotchIslandController.shared.hide()
        }
        syncPrimaryVisibility()
    }

    private func syncPrimaryVisibility() {
        if statusItem.isVisible == useNotchIsland {
            statusItem.isVisible = !useNotchIsland
        }
    }

    private func openMainMenuFromIsland() {
        if mainMenu == nil || (mainMenu?.numberOfItems ?? 0) == 0 { setupMenu() }
        guard let menu = mainMenu,
              let pt = NotchIslandController.shared.primaryMenuPoint() else { return }
        closeAllLogPopovers()
        RunPopupController.shared.closeAllUnlocked()
        isMenuOpen = true
        countdownIdleTimer?.invalidate(); countdownIdleTimer = nil
        startCountdownRefresh()
        updateNapAssertion()
        menu.popUp(positioning: nil, at: pt, in: nil)
    }

    private func openAgentFromIsland(_ name: String) {
        logClick("islandAgent name=\(name) hasPanel=\(RunPopupController.shared.hasPanel(for: name)) openLog=\(subworkerLogPopoverName ?? "nil") viewer=\(viewerPreferredUI)")
        if RunPopupController.shared.hasPanel(for: name) {
            RunPopupController.shared.retract(for: name)
            logClick("branch=island-retract-toggle name=\(name)")
            return
        }
        if subworkerLogPopover?.isShown == true && subworkerLogPopoverName == name {
            closeAllLogPopovers()
            logClick("branch=island-popover-toggle name=\(name)")
            return
        }
        if viewerPreferredUI == "miniBubble" {
            NotificationCenter.default.post(
                name: .eliaShowMiniBubble, object: nil, userInfo: ["name": name]
            )
        } else {
            showSubworkerLogPopover(for: name, button: statusItem.button)
        }
    }

    @objc private func handleSystemWake(_ note: Notification) {
        AppLog.d("System wake/sleep event: \(note.name.rawValue) — healing status item + WS")
        healAfterWake()
    }

    @objc private func handleBecomeActive(_ note: Notification) {
        ensureStatusItemAlive()
        watchdogCheck()
    }

    @objc private func handleNetworkPathChange(_ note: Notification) {
        AppLog.d("Network path changed — healing statusItem")
        ensureStatusItemAlive()
        watchdogCheck()
        throttledSetupMenu()
    }

    private func healAfterWake() {
        ensureStatusItemAlive()
        rescheduleTunnelPoll()
        startCountdownRefresh()
        subworkerManager.forceReconnect()
        refreshTunnelStatus()
        colimaManager.refreshInstances()
        setupMenu()
        updateStatusIcon()
    }

    private func rescheduleTunnelPoll() {
        tunnelPollTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            self?.refreshTunnelStatus()
        }
        RunLoop.main.add(t, forMode: .common)
        tunnelPollTimer = t
    }

    private func throttledSetupMenu() {
        if isMenuOpen || logPopover?.isShown == true || subworkerLogPopover?.isShown == true { return }
        // nextRun is a live countdown that changes every poll — including it here
        // rebuilt the whole 40-item menu every 5s (AppKit layout storm, 55% CPU).
        // Countdown labels already refresh on the 30s countdown timer.
        //
        // The bridge and the engine are polled independently of the subworker
        // roster, so their state has to be part of the key. Leaving them out
        // froze the Start/Stop enablement at whatever it was during the last
        // rebuild, which showed a healthy server with Stop greyed out.
        let bridge = SubworkerServerManager.shared
        let engine = self.opencodeServerManager
        let serverHash = "\(bridge.status):\(bridge.port):\(bridge.actionError ?? ""):\(bridge.repoPath)"
        let engineHash = "\(engine?.status.label ?? "none"):\(engine?.port ?? 0):\(engine?.actionError ?? ""):\(engine?.otherServers.count ?? 0)"
        let currentHash = subworkerManager.subworkers.map { "\($0.name):\($0.enabled):\($0.running):\(subworkerManager.wsConnected):\(subworkerManager.hasError):\(subworkerManager.statusError ?? ""):\(subworkerManager.serverHealth?.healthStatus ?? "")" }.joined().hashValue
            ^ colimaManager.instances.count
            ^ serverHash.hashValue
            ^ engineHash.hashValue
        if currentHash == lastMenuHash && mainMenu != nil && (mainMenu?.numberOfItems ?? 0) > 0 { return }
        lastMenuHash = currentHash
        menuRebuildThrottleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.setupMenu() }
        menuRebuildThrottleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func resetMenuHashAndRebuild() {
        lastMenuHash = 0
        menuRebuildThrottleWorkItem?.cancel()
        setupMenu()
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        updateNapAssertion()
        if openModelMenu === menu {
            openModelMenu = nil
            openModelAgent = nil
        }
        if openServicesMenu === menu {
            openServicesMenu = nil
        }
        // Release the menu so the next click routes through mainItemClicked
        // again (a lingering statusItem.menu bypasses the button action,
        // which left log popovers stuck open).
        if statusItem.menu === menu { statusItem.menu = nil }
        throttledSetupMenu()
    }

    private func startCountdownRefresh() {
        countdownRefreshTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) { [weak self] _ in
            guard let self, !self.isMenuOpen, self.logPopover?.isShown != true, self.subworkerLogPopover?.isShown != true else { return }
            self.purgeStaleErrors()
            self.lastMenuHash = 0
            self.setupMenu()
            // Back off while nothing is on screen: an idle menu bar does not
            // need a full menu rebuild twice a minute.
            self.countdownRefreshTimer?.invalidate()
            let idle = Timer.scheduledTimer(withTimeInterval: 300.0, repeats: false) { [weak self] _ in
                self?.startCountdownRefresh()
            }
            RunLoop.main.add(idle, forMode: .common)
            self.countdownIdleTimer = idle
        }
        RunLoop.main.add(t, forMode: .common)
        countdownRefreshTimer = t
    }

    private func startStatusItemWatchdog() {
        // Keep RunLoop timer as secondary, but primary is DispatchSource (not coalesced by App Nap).
        statusItemWatchdog?.invalidate()
        statusItemWatchdog = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in self?.watchdogCheck() }
        RunLoop.main.add(statusItemWatchdog!, forMode: .common)

        statusItemDispatchWatchdog?.cancel()
        let src = DispatchSource.makeTimerSource(queue: .main)
        src.schedule(deadline: .now() + 60, repeating: 60, leeway: .seconds(2))
        src.setEventHandler { [weak self] in self?.watchdogCheck() }
        src.resume()
        statusItemDispatchWatchdog = src

        // Enable health.log by default for this hardening build — user can still opt-out via defaults write.
        if UserDefaults.standard.object(forKey: "topbarHealthLog") == nil {
            UserDefaults.standard.set(true, forKey: "topbarHealthLog")
        }
    }

    private func watchdogCheck() {
        let buttonNil = statusItem.button == nil
        let windowNil = statusItem.button?.window == nil
        let superviewNil = statusItem.button?.superview == nil
        let menuEmpty = mainMenu == nil || (mainMenu?.numberOfItems ?? 0) == 0
        let targetWrong = statusItem.button?.target !== self
        let actionWrong = statusItem.button?.action != #selector(mainItemClicked(_:))
        let shouldHeal = buttonNil || windowNil || superviewNil || menuEmpty || targetWrong || actionWrong
        if shouldHeal {
            AppLog.d("watchdog: heal buttonNil=\(buttonNil) windowNil=\(windowNil) superviewNil=\(superviewNil) menuEmpty=\(menuEmpty) targetWrong=\(targetWrong) actionWrong=\(actionWrong)")
            // Always write health.log when topbarHealthLog is true (now default true). Also log via AppLog.d for unified stream.
            if UserDefaults.standard.bool(forKey: "topbarHealthLog") {
                let path = NSString(string: "~/Library/Logs/EliaTopBar/health.log").expandingTildeInPath
                try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                let line = "\(Date()): watchdog heal buttonNil=\(buttonNil) windowNil=\(windowNil) superviewNil=\(superviewNil) menuEmpty=\(menuEmpty) targetWrong=\(targetWrong) actionWrong=\(actionWrong) ws=\(subworkerManager.wsConnected) subs=\(subworkerManager.subworkers.count) running=\(subworkerManager.runningCount) hasError=\(subworkerManager.hasError) statusError=\(subworkerManager.statusError ?? "-") lastError=\(subworkerManager.lastError ?? "-")\n"
                BoundedLogWriter.sharedHealth.log(line)
            }
            ensureStatusItemAlive()
            setupMenu()
        }
    }

    /// Re-assert the NSStatusItem button target/action. macOS can invalidate the
    /// button's window/action after display reconfiguration, sleep/wake, or a
    /// status-bar rebuild — when that happens clicks are silently swallowed.
    private func ensureStatusItemAlive() {
        let buttonWasNil = statusItem.button == nil
        let windowWasNil = statusItem.button?.window == nil
        if buttonWasNil || windowWasNil {
            AppLog.d("statusItem invalid — button nil=\(buttonWasNil) window nil=\(windowWasNil) — recreating")
            NSStatusBar.system.removeStatusItem(statusItem)
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        }
        guard let button = statusItem.button else { return }
        let needsReinstall = button.target !== self || button.action != #selector(mainItemClicked(_:))
        if needsReinstall {
            AppLog.d("Reinstalling statusItem button target/action (was target=\(String(describing: button.target)) action=\(String(describing: button.action)))")
        }
        button.target = self
        button.action = #selector(mainItemClicked(_:))
        button.sendAction(on: [.leftMouseUp, .leftMouseDown])
        // Re-apply icon in case the backing store was purged.
        updateStatusIcon()
        syncPrimaryVisibility()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(mainItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .leftMouseDown])
        }
        startIconPulseObserver()
        updateStatusIcon()
    }

    private var runningIconTimer: Timer?
    private var runningPhase: Double = 0
    // Skips redundant menu-bar repaints: composing the icon runs CoreText +
    // fleet-photo blending, so identical states reuse the current NSImage.
    private var lastIconKey = ""
    private var lastComposeLogSig = ""
    // Static layer cache for the animated primary icon: banner + badge text +
    // fleet photos composited once per content change; each frame only blits
    // the ring overlay on top instead of re-running CoreText and photo decode.
    private var lastStaticKey = ""
    private var cachedStaticIcon: NSImage?
    private var primaryStyle: String { UserDefaults.standard.string(forKey: "primaryIconStyle") ?? "default" }
    private var effectiveRunPopupDuration: TimeInterval {
        let base = UserDefaults.standard.object(forKey: "runPopupDuration") as? Double ?? 10
        if base == 0 { return 0 }
        if UserDefaults.standard.bool(forKey: "runPopupCustomEnabled") {
            return UserDefaults.standard.object(forKey: "runPopupCustomDuration") as? Double ?? 15
        }
        return base
    }
    private var maxConcurrentDrops: Int { min(max(1, UserDefaults.standard.object(forKey: "runPopupMaxConcurrent") as? Int ?? 10), 10) }
    private func menuBarAnchorX() -> CGFloat {
        if useNotchIsland {
            if let x = NotchIslandController.shared.notchCenterX() { return x }
            if let screen = NSScreen.main { return screen.frame.midX }
        }
        if let screen = NSScreen.main {
            if let midX = statusItem.button?.window?.frame.midX, midX > screen.frame.minX + 200 {
                return midX
            }
            return screen.frame.maxX - 140
        }
        return statusItem.button?.window?.frame.midX ?? 900
    }

    private func ensureRunningAnimation() {
        updateNapAssertion()
        let shouldAnimate = (subworkerManager.runningCount > 0 && primaryStyle != "default")
        if shouldAnimate && runningIconTimer == nil {
            // Frames are cheap now (cached static + one ring blit), so 15fps
            // stays smooth without the old full-recompose cost per tick.
            runningIconTimer = Timer.scheduledTimer(withTimeInterval: 1.0/15.0, repeats: true) { [weak self] _ in
                self?.runningPhase += 0.173
                self?.updateStatusIcon()
            }
            RunLoop.main.add(runningIconTimer!, forMode: .common)
        } else if !shouldAnimate {
            runningIconTimer?.invalidate(); runningIconTimer = nil
        }
    }

    // MARK: - Dynamic Icon

    private static let runningBannerIcon: NSImage? = {
        guard let path = Bundle.main.path(forResource: "icon_running_topbar", ofType: "png"),
              let image = NSImage(contentsOfFile: path) else { return nil }
        image.isTemplate = false
        return image
    }()

    private static let serverDownBannerIcon: NSImage? = {
        guard let path = Bundle.main.path(forResource: "icon_not_running_server", ofType: "png"),
              let image = NSImage(contentsOfFile: path) else { return nil }
        image.isTemplate = false
        return image
    }()

    // Content key shared by the paint cache and the click handler: the handler
    // recomposes when its key disagrees so hit-test geometry always matches
    // the inputs the icon was (or will be) composed from — never stale cache.
    private func iconContentKey(runningNames: [String], barHeight: CGFloat) -> String {
        let defs = UserDefaults.standard
        let errorNames = subworkerManager.subworkers.filter { $0.lastError != nil }.map(\.name).sorted().joined(separator: ",")
        return "\(subworkerManager.wsConnected)|\(subworkerManager.runningCount)|\(subworkerManager.serverHealth?.healthStatus ?? "-")|\(primaryStyle)|\(Int((runningPhase * 10).rounded()))|\(runningNames.joined(separator: ","))|\(errorNames)|\(colimaManager.hasRunningInstance)|\(colimaManager.instances.contains { $0.status.isTransitioning })|\(barHeight)|\(defs.string(forKey: "fleetPhotosSide") ?? "left")|\(defs.object(forKey: "fleetLeftPad") as? Double ?? 3)|\(defs.string(forKey: "dropPhotoShape") ?? "round")"
    }

    private func currentFleetNames() -> [String] {
        if useNotchIsland { return [] }
        var names = subworkerManager.sortedRunningNames()
        let now = Date()
        for sw in subworkerManager.subworkers where sw.lastError != nil && !names.contains(sw.name) {
            // Pin only recent errors (<10 min, same window as purgeStaleErrors) so
            // idle red dots expire instead of sticking in the menu bar forever.
            if let at = sw.lastErrorAt, now.timeIntervalSince(at) > 600 { continue }
            names.append(sw.name)
        }
        return names
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }
        ensureRunningAnimation()
        AppLog.d("icon entry self=\(ObjectIdentifier(self)) item=\(ObjectIdentifier(statusItem)) count=\(iconPhotoCount) names=\(iconPhotoNames)")

        let barHeight = max(NSStatusBar.system.thickness, 20)
        let runningNames = currentFleetNames()
        // Content key for the paint cache: quantized phase keeps animating while
        // duplicate fires inside one bucket skip the full CoreText/fleet compose.
        let iconKey = iconContentKey(runningNames: runningNames, barHeight: barHeight)
        if iconKey == lastIconKey { return }
        lastIconKey = iconKey
        let composeSig = "\(runningNames.count)|\(subworkerManager.runningCount)|\(subworkerManager.wsConnected)|\(subworkerManager.serverHealth?.healthStatus ?? "nil")|\(ObjectIdentifier(self))"
        if composeSig != lastComposeLogSig {
            lastComposeLogSig = composeSig
            logClick("compose self=\(ObjectIdentifier(self)) names=\(runningNames) swRunning=\(subworkerManager.runningCount) ws=\(subworkerManager.wsConnected) health=\(subworkerManager.serverHealth?.healthStatus ?? "nil")")
        }
        AppLog.d("icon compose swRunning=\(subworkerManager.runningCount) names=\(runningNames) health=\(subworkerManager.serverHealth?.healthStatus ?? "-") ws=\(subworkerManager.wsConnected) arrRunning=\(subworkerManager.subworkers.filter(\.running).map(\.name))")

        iconPhotoCount = 0
        iconPhotoNames = []

        let hasRunning = colimaManager.hasRunningInstance
        let hasTransitioning = colimaManager.instances.contains { $0.status.isTransitioning }

        let swDisconnected = !subworkerManager.wsConnected
        let swRunning = subworkerManager.runningCount

        if swDisconnected {
            AppLog.d("icon fallback disconnected ws=\(subworkerManager.wsConnected) lastError=\(subworkerManager.lastError ?? "-") statusError=\(subworkerManager.statusError ?? "-") running=\(swRunning) fleet=\(runningNames.count) photosBefore=\(iconPhotoCount)")
            let symbolName = "circle.slash"
            let config = NSImage.SymbolConfiguration(pointSize: barHeight * 0.58, weight: .medium)
            guard let baseImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) else { return }
            button.image = tintedSymbol(baseImage, color: .systemRed)
            iconPhotoCount = 0
            iconPhotoNames = []
            return
        }

        // Elia system healthy → custom brain banner or animated primary when running
        if subworkerManager.serverHealth?.healthStatus == "healthy" {
            let style = primaryStyle
            if swRunning > 0 && style != "default" {
                let errSig = subworkerManager.subworkers.filter { $0.lastError != nil }.map(\.name).sorted().joined(separator: ",")
                let staticKey = "\(swDisconnected)|\(swRunning)|\(subworkerManager.serverHealth?.healthStatus ?? "-")|\(style)|\(runningNames.joined(separator: ","))|\(errSig)|\(hasRunning)|\(hasTransitioning)|\(barHeight)|\(UserDefaults.standard.string(forKey: "fleetPhotosSide") ?? "left")|\(UserDefaults.standard.object(forKey: "fleetLeftPad") as? Double ?? 3)|\(UserDefaults.standard.string(forKey: "dropPhotoShape") ?? "round")"
                if staticKey != lastStaticKey || cachedStaticIcon == nil {
                    iconBaseStartX = 0
                    var base = badgeImage(base: GrokStyles.bannerBase(style: style, barHeight: barHeight), count: swRunning, barHeight: barHeight)
                    if !runningNames.isEmpty {
                        base = appendFleetPhotos(to: base, names: runningNames, barHeight: barHeight)
                    }
                    cachedStaticIcon = base
                    lastStaticKey = staticKey
                }
                guard let stat = cachedStaticIcon else {
                    // Unreachable in normal flow (built above), but never leave
                    // a reset-geometry call imageless: compose inline instead.
                    AppLog.d("icon static cache miss — inline fallback compose")
                    var fb = badgeImage(base: GrokStyles.bannerBase(style: style, barHeight: barHeight), count: swRunning, barHeight: barHeight)
                    if !runningNames.isEmpty {
                        fb = appendFleetPhotos(to: fb, names: runningNames, barHeight: barHeight)
                    }
                    button.image = fb
                    return
                }
                let size = barHeight * 0.92
                let frame = stat.copy() as! NSImage
                frame.lockFocus()
                GrokStyles.ringOverlay(style: style, barHeight: barHeight, phase: runningPhase).draw(
                    in: NSRect(x: iconBaseStartX, y: (frame.size.height - size) / 2, width: size, height: size),
                    from: NSRect(origin: .zero, size: NSSize(width: size, height: size)),
                    operation: .sourceOver, fraction: 1.0)
                frame.unlockFocus()
                button.image = frame
                return
            }
            if let banner = Self.runningBannerIcon?.copy() as? NSImage {
                banner.size = NSSize(width: barHeight * 0.92, height: barHeight * 0.92)
                var base: NSImage
                if swRunning > 0 {
                    base = badgeImage(base: banner, count: swRunning, barHeight: barHeight)
                } else {
                    base = banner
                }
                if !runningNames.isEmpty {
                    base = appendFleetPhotos(to: base, names: runningNames, barHeight: barHeight)
                }
                button.image = base
                return
            }
        }

        // Docker up but OpenCode server unreachable → red X banner.
        if hasRunning, let xBanner = Self.serverDownBannerIcon?.copy() as? NSImage {
            xBanner.size = NSSize(width: barHeight * 0.92, height: barHeight * 0.92)
            button.image = xBanner
            iconPhotoCount = 0
            iconPhotoNames = []
            return
        }

        let symbolName: String
        let tintColor: NSColor
        var badgeCount: Int?

        if swRunning > 0 {
            symbolName = "circle.fill"
            tintColor = .systemGreen
            badgeCount = swRunning
        } else if hasTransitioning {
            symbolName = "shippingbox.and.arrow.backward.fill"
            tintColor = .labelColor
        } else if hasRunning {
            symbolName = "shippingbox.fill"
            tintColor = .labelColor
        } else {
            symbolName = "circle"
            tintColor = .systemGray
        }

        let glyphSize = barHeight * 0.58
        let config = NSImage.SymbolConfiguration(pointSize: glyphSize, weight: .medium)
        guard let baseImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return }

        let tinted = tintedSymbol(baseImage, color: tintColor)

        if let count = badgeCount {
            var composed = badgeImage(base: tinted, count: count, barHeight: barHeight)
            if !runningNames.isEmpty {
                composed = appendFleetPhotos(to: composed, names: runningNames, barHeight: barHeight)
            }
            button.image = composed
        } else {
            tinted.isTemplate = (tintColor == .labelColor)
            button.image = tinted
            iconPhotoCount = 0
            iconPhotoNames = []
        }
    }

    private func tintedSymbol(_ image: NSImage, color: NSColor) -> NSImage {
        let tinted = image.copy() as! NSImage
        tinted.lockFocus()
        color.setFill()
        NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        tinted.isTemplate = false
        return tinted
    }

    private func badgeImage(base: NSImage, count: Int, barHeight: CGFloat) -> NSImage {
        let badgeFont = NSFont.systemFont(ofSize: barHeight * 0.40, weight: .bold)
        let text = "\(count)"
        let textSize = text.size(withAttributes: [.font: badgeFont])
        let width = base.size.width + 3 + textSize.width
        let image = NSImage(size: NSSize(width: width, height: barHeight), flipped: false) { rect in
            let baseRect = NSRect(
                x: 0,
                y: (rect.height - base.size.height) / 2,
                width: base.size.width,
                height: base.size.height
            )
            base.draw(in: baseRect)
            let textRect = NSRect(
                x: base.size.width + 3,
                y: (rect.height - textSize.height) / 2,
                width: textSize.width,
                height: textSize.height
            )
            text.draw(at: textRect.origin, withAttributes: [.font: badgeFont, .foregroundColor: NSColor.labelColor])
            return true
        }
        return image
    }

    // MARK: - Menu Construction

    private func setupMenu() {
        AppLog.d("setupMenu: button nil=\(statusItem.button == nil) window nil=\(statusItem.button?.window == nil) menuItems=\(mainMenu?.numberOfItems ?? -1) ws=\(subworkerManager.wsConnected) subs=\(subworkerManager.subworkers.count)")
        ensureStatusItemAlive()
        statusItem.menu = nil
        let menu = NSMenu()
        menu.delegate = self

        // ── Services & API keys — first item, so the key manager is one click away
        addServicesSubmenu(to: menu)
        menu.addItem(NSMenuItem.separator())

        if let actionError = colimaManager.actionError {
            let errorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            errorItem.attributedTitle = emojiAwareTitle("⚠ \(truncatedMenuText(actionError))", color: .secondaryLabelColor)
            errorItem.isEnabled = false
            errorItem.toolTip = actionError
            menu.addItem(errorItem)
            menu.addItem(NSMenuItem.separator())
        }

        if isOverflowed {
            let warnItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            warnItem.attributedTitle = emojiAwareTitle("⚠️ Icons hidden — agents moved LEFT of notch", color: .systemOrange)
            warnItem.isEnabled = false
            menu.addItem(warnItem)
            menu.addItem(NSMenuItem.separator())
        }

        switch colimaManager.loadState {
        case .loading where colimaManager.instances.isEmpty:
            let loadingItem = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
            loadingItem.isEnabled = false
            menu.addItem(loadingItem)
        case .error(let message):
            menu.addItem(errorMenuItem(text: "Error: \(message)"))
        case .loaded, .loading:
            addInstanceItems(to: menu)
        }

        addManualRunSubworkerItem(to: menu)

        // ── Subworker Server ──
        addSubworkerServerSection(to: menu)

        // ── Active Agents ──
        addSubworkerItems(to: menu)

        menu.addItem(NSMenuItem.separator())

        // ── Server Connection Settings (submenu — keeps the main dropdown clean)
        addServerConnectionSubmenu(to: menu)

        menu.addItem(NSMenuItem.separator())

        // Topbar settings
        let settingsItem = NSMenuItem(title: "⚙️ Topbar Settings…", action: #selector(openTopbarSettings(_:)), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // A quick microphone check, without opening the settings.
        let micTestItem = NSMenuItem(title: "🎤 Test the microphone", action: #selector(testMicrophone), keyEquivalent: "")
        micTestItem.target = self
        micTestItem.isHidden = !AudioSettings.enabled
        menu.addItem(micTestItem)

        let launchItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = launchAtLoginEnabled ? .on : .off
        menu.addItem(launchItem)

        // Quit
        let quitItem = NSMenuItem(title: "Quit EliaTopBar", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        mainMenu = menu
    }

    // MARK: - Server Connection Submenu

    /// Both folders the app drives live here: the subworker API repo and the
    /// OpenCode Rust engine. Neither is a compile-time constant any more.
    private func addServerPathMenuItems(to menu: NSMenu) {
        let oc = opencodeServerManager!
        let sw = SubworkerServerManager.shared

        let ocRow = NSMenuItem(title: "", action: #selector(setOpenCodeRepoPath), keyEquivalent: "")
        ocRow.attributedTitle = emojiAwareTitle("🦀 Rust repo: \(Self.abbreviate(oc.checkoutPath))", color: .labelColor)
        ocRow.target = self
        menu.addItem(ocRow)

        let ocBinRow = NSMenuItem(title: "", action: #selector(setOpenCodeBinaryPath), keyEquivalent: "")
        ocBinRow.attributedTitle = emojiAwareTitle("🦀 Rust binary: \(Self.abbreviate(oc.binaryDescription))", color: .labelColor)
        ocBinRow.target = self
        menu.addItem(ocBinRow)

        let swRow = NSMenuItem(title: "", action: #selector(setSubworkerRepoPath), keyEquivalent: "")
        swRow.attributedTitle = emojiAwareTitle("📁 Subworker repo: \(Self.abbreviate(sw.repoPath))", color: .labelColor)
        swRow.target = self
        menu.addItem(swRow)
    }

    private static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let shown = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        return shown.count > 46 ? "…" + String(shown.suffix(44)) : shown
    }

    private func promptForPath(title: String, message: String, current: String,
                               onSave: @escaping (String) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let field = NSTextField(string: current)
        field.frame = NSRect(x: 0, y: 0, width: 440, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Auto-detect")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            onSave((value as NSString).expandingTildeInPath)
        case .alertThirdButtonReturn:
            onSave("")
        default:
            return
        }
        resetMenuHashAndRebuild()
    }

    @objc private func setOpenCodeRepoPath() {
        let oc = opencodeServerManager!
        promptForPath(title: "OpenCode Rust repo path",
                      message: "Folder containing the Rust engine checkout. The binary is looked for at target/release/opencode inside it.",
                      current: oc.checkoutPath) { oc.checkoutPath = $0 }
    }

    @objc private func setOpenCodeBinaryPath() {
        let oc = opencodeServerManager!
        let detected = OpenCodeServerManager.discoverInstalledBinary() ?? ""
        promptForPath(title: "OpenCode Rust binary path",
                      message: detected.isEmpty
                        ? "Leave empty to search the repo and your PATH. Auto-detect clears this override."
                        : "Detected: \(Self.abbreviate(detected))",
                      current: oc.binaryPathOverride ?? detected) { oc.binaryPathOverride = $0.isEmpty ? nil : $0 }
    }

    private func addServerConnectionSubmenu(to menu: NSMenu) {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        // Refresh
        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshStatus), keyEquivalent: "r")
        refreshItem.target = self
        submenu.addItem(refreshItem)

        submenu.addItem(NSMenuItem.separator())

        // Server URL preference
        addServerURLMenuItems(to: submenu)

        submenu.addItem(NSMenuItem.separator())

        addServerPathMenuItems(to: submenu)

        submenu.addItem(NSMenuItem.separator())

        // Remote domain via Cloudflare Tunnel — requires local network
        addTunnelMenuItems(to: submenu)

        let parentItem = NSMenuItem(title: "🔌 Server Connection Settings", action: nil, keyEquivalent: "")
        parentItem.submenu = submenu
        menu.addItem(parentItem)
    }

    // MARK: - Subworker Server Section

    private func addSubworkerServerSection(to menu: NSMenu) {
        menu.addItem(NSMenuItem.separator())

        let headerEmoji: String
        if subworkerManager.wsConnected && subworkerManager.runningCount > 0 && !subworkerManager.hasError {
            headerEmoji = "🚀"
        } else if subworkerManager.wsConnected {
            headerEmoji = "●"
        } else {
            headerEmoji = "🔴"
        }
        let headerItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        headerItem.attributedTitle = emojiAwareTitle("\(headerEmoji) Subworker Server", color: .secondaryLabelColor)
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let statusText: String
        if subworkerManager.isLoading {
            statusText = "  Connecting…"
        } else if subworkerManager.wsConnected {
            statusText = "  Connected │ \(subworkerManager.runningCount) running / \(subworkerManager.totalEnabled)"
        } else {
            statusText = "  Disconnected"
        }
        let statusItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)

        if subworkerManager.isLoading {
            menu.addItem(loadingMenuItem(text: "Loading status…"))
        } else if let statusError = subworkerManager.statusError {
            menu.addItem(errorMenuItem(text: "Error: \(statusError)"))
        }

        if let health = subworkerManager.serverHealth {
            let stateEmoji = health.healthStatus == "healthy" ? "✅" : "❌"
            var healthText = "  \(stateEmoji) Server: \(health.healthStatus)"
            if let pid = health.pid {
                healthText += " (PID \(pid))"
            }
            let healthItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            healthItem.attributedTitle = emojiAwareTitle(healthText, color: .secondaryLabelColor)
            healthItem.isEnabled = false
            menu.addItem(healthItem)
        } else if !subworkerManager.isLoading {
            let noHealthItem = NSMenuItem(title: "  Server health unavailable", action: nil, keyEquivalent: "")
            noHealthItem.isEnabled = false
            menu.addItem(noHealthItem)
        }

        if let error = subworkerManager.lastError {
            let parts = error.components(separatedBy: ": ")
            let agentName = parts.first ?? "agent"
            let parent = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            parent.attributedTitle = emojiAwareTitle("  ⚠ Last error: \(truncatedMenuText(agentName, limit: 24))", color: .secondaryLabelColor)
            parent.toolTip = error
            let detail = NSMenu()
            detail.autoenablesItems = false
            let fullItem = NSMenuItem(title: truncatedMenuText(error, limit: 100), action: nil, keyEquivalent: "")
            fullItem.isEnabled = false
            fullItem.toolTip = error
            detail.addItem(fullItem)
            let copyItem = NSMenuItem(title: "", action: #selector(copyErrorText(_:)), keyEquivalent: "")
            copyItem.attributedTitle = emojiAwareTitle("📋 Copy error", color: .labelColor)
            copyItem.target = self
            copyItem.representedObject = error
            detail.addItem(copyItem)
            parent.submenu = detail
            menu.addItem(parent)
        }

if !subworkerManager.wsConnected {
            let reconnectItem = NSMenuItem(title: "", action: #selector(reconnectServer), keyEquivalent: "")
            reconnectItem.attributedTitle = emojiAwareTitle("🔄 Reconnect", color: .labelColor)
            reconnectItem.target = self
            menu.addItem(reconnectItem)
        }

        menu.addItem(NSMenuItem.separator())
        addSubworkerServerControlItems(to: menu)
    }

    /// Start/stop for the subworker server itself, driven by the repo's own
    /// `start.sh` / `stop.sh`. Without this the app could only connect to a
    /// server something else had to launch first.
    private func addSubworkerServerControlItems(to menu: NSMenu) {
        let manager = SubworkerServerManager.shared

        if !manager.repoExists {
            let missing = disabledItem("📁 Subworker repo not found")
            menu.addItem(missing)
            let fix = NSMenuItem(title: "⚙️ Set Subworker Repo Path…", action: #selector(setSubworkerRepoPath), keyEquivalent: "")
            fix.target = self
            menu.addItem(fix)
            return
        }

        let folderName = (manager.repoPath as NSString).lastPathComponent
        let portInfo = disabledItem("📁 \(folderName)  ·  port \(manager.port)")
        portInfo.toolTip = "\(manager.repoPath)\nStarted by \(manager.startScript)"
        menu.addItem(portInfo)

        if manager.status.isBusy {
            let elapsed = manager.elapsed
            let seconds = elapsed < 10 ? String(format: "%.1fs", elapsed) : "\(Int(elapsed))s"
            let busy = disabledItem("⏳ \(manager.status.label) \(seconds) — cancel with Stop")
            menu.addItem(busy)
        } else {
            let start = NSMenuItem(title: "▶ Start Subworker Server", action: #selector(startSubworkerServer), keyEquivalent: "")
            start.target = self
            start.isEnabled = manager.status != .running
            menu.addItem(start)

            let stop = NSMenuItem(title: "■ Stop Subworker Server", action: #selector(stopSubworkerServer), keyEquivalent: "")
            stop.target = self
            stop.isEnabled = manager.status == .running || manager.status == .unhealthy
            menu.addItem(stop)
        }

        let status = disabledItem("   Status: \(manager.status.label)")
        menu.addItem(status)

        if let error = manager.actionError {
            let errorItem = errorMenuItem(text: error)
            errorItem.toolTip = "Tail of \(manager.repoPath)/control/data/server.log"
            menu.addItem(errorItem)
        }

        let path = NSMenuItem(title: "⚙️ Set Subworker Repo Path…", action: #selector(setSubworkerRepoPath), keyEquivalent: "")
        path.target = self
        menu.addItem(path)
    }

    @objc private func startSubworkerServer() {
        SubworkerServerManager.shared.start()
    }

    @objc private func stopSubworkerServer() {
        SubworkerServerManager.shared.stop()
    }

    @objc private func setSubworkerRepoPath() {
        let manager = SubworkerServerManager.shared
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Subworker server repo path"
        alert.informativeText = "The folder containing start.sh and stop.sh. Port and auth token are read from it automatically."
        let field = NSTextField(string: manager.repoPath)
        field.frame = NSRect(x: 0, y: 0, width: 420, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let path = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        manager.repoPath = (path as NSString).expandingTildeInPath
        resetMenuHashAndRebuild()
    }

    // MARK: - Subworker List

    private func addSubworkerItems(to menu: NSMenu) {
        menu.addItem(NSMenuItem.separator())

        if subworkerManager.isLoading {
            let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            header.attributedTitle = emojiAwareTitle("🤖 Active Agents", color: .secondaryLabelColor)
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(loadingMenuItem(text: "Loading subworkers…"))
            return
        }
        if let statusError = subworkerManager.statusError {
            let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            header.attributedTitle = emojiAwareTitle("🤖 Active Agents", color: .secondaryLabelColor)
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(errorMenuItem(text: "Error: \(statusError)"))
            if subworkerManager.subworkers.isEmpty { return }
        }
        guard !subworkerManager.subworkers.isEmpty else {
            let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            header.attributedTitle = emojiAwareTitle("🤖 Active Agents", color: .secondaryLabelColor)
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(disabledItem("No subworkers"))
            return
        }

        let now = Date()
        // Stable server list order in both lists: no reshuffling.
        let active = subworkerManager.subworkers
            .filter { $0.enabled }
        let inactive = subworkerManager.subworkers
            .filter { !$0.enabled }

        if !active.isEmpty {
            let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            header.attributedTitle = emojiAwareTitle("🤖 Active Agents (\(active.count))", color: .secondaryLabelColor)
            header.isEnabled = false
            menu.addItem(header)

            for sw in active {
                menu.addItem(buildSubworkerMenuItem(for: sw, now: now))
            }
        }

        if !inactive.isEmpty {
            menu.addItem(NSMenuItem.separator())
            let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            header.attributedTitle = emojiAwareTitle("💤 Inactive Agents (\(inactive.count))", color: .secondaryLabelColor)
            header.isEnabled = false
            menu.addItem(header)

            for sw in inactive {
                menu.addItem(buildSubworkerMenuItem(for: sw, now: now))
            }
        }
    }

    private func buildSubworkerMenuItem(for sw: SubworkerInfo, now: Date) -> NSMenuItem {
        let instanceMenu = buildSubworkerSubmenu(for: sw)

        let dot: String
        let color: NSColor
        if sw.lastError != nil {
            dot = "💥"; color = .systemRed
        } else if sw.running {
            dot = "⚡"; color = .systemGreen
        } else if sw.enabled {
            dot = "●"; color = .systemGreen.withAlphaComponent(0.5)
        } else {
            dot = "○"; color = .systemGray
        }

        let justCompletedDocs = sw.name.lowercased().contains("doc")
            && sw.lastCompleted != nil
            && now.timeIntervalSince(sw.lastCompleted!) < 120
        let justCompletedAny = sw.lastCompleted != nil
            && now.timeIntervalSince(sw.lastCompleted!) < 120

        let isMain = sw.name == subworkerManager.mainAgentName

        let statusText: String
        if sw.lastError != nil {
            statusText = "Error"
        } else if justCompletedDocs {
            statusText = "📝 Done"
        } else if sw.running {
            statusText = "Running"
        } else if justCompletedAny {
            statusText = "✅ Done"
        } else if sw.enabled {
            statusText = "Idle"
        } else {
            statusText = "Disabled"
        }

        let displayName = isMain ? "\(sw.name) ★" : sw.name
        let nextCountdown = sw.enabled
            ? SubworkerManager.countdownLabel(until: subworkerManager.nextRunDate(for: sw, now: now), now: now)
            : nil
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.attributedTitle = buildAttributedItem(
            dot: dot,
            name: displayName,
            status: statusText,
            color: color,
            badge: nextCountdown.map { "⏱ \($0)" }
        )
        item.submenu = instanceMenu

        if let photo = ProfilePhotos.shared.circularPhoto(for: sw.name, size: 16) {
            item.image = photo
        }

        return item
    }

    private func buildSubworkerSubmenu(for sw: SubworkerInfo) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        if let photo = ProfilePhotos.shared.circularPhoto(for: sw.name, size: 120) {
            let containerWidth: CGFloat = 240
            let container = NSView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: 120))
            let photoView = NSImageView(image: photo)
            photoView.frame = NSRect(x: (containerWidth - 120) / 2, y: 0, width: 120, height: 120)
            photoView.imageScaling = .scaleProportionallyUpOrDown
            photoView.autoresizingMask = [.minXMargin, .maxXMargin]
            container.addSubview(photoView)
            let photoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            photoItem.view = container
            submenu.addItem(photoItem)
            submenu.addItem(NSMenuItem.separator())
        }

        let statusEmoji = sw.running ? "⚡" : (sw.enabled ? "⏸️" : "⛔")
        let statusItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusItem.attributedTitle = emojiAwareTitle("Status: \(statusEmoji) \(sw.running ? "Running" : (sw.enabled ? "Idle" : "Disabled"))", color: .secondaryLabelColor)
        statusItem.isEnabled = false
        submenu.addItem(statusItem)

        // ── Main Agent ──
        if sw.name == subworkerManager.mainAgentName {
            let mainItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            mainItem.attributedTitle = emojiAwareTitle("★ MAIN AGENT — workspace: ~/EliaAI", color: .systemYellow)
            mainItem.isEnabled = false
            submenu.addItem(mainItem)

            let unsetItem = NSMenuItem(title: "", action: #selector(toggleMainAgent(_:)), keyEquivalent: "")
            unsetItem.attributedTitle = emojiAwareTitle("✕ Unset as Main Agent (fallback: elia)", color: .labelColor)
            unsetItem.target = self
            unsetItem.representedObject = ["name": sw.name, "action": "unset"]
            submenu.addItem(unsetItem)
        } else {
            let setItem = NSMenuItem(title: "", action: #selector(toggleMainAgent(_:)), keyEquivalent: "")
            setItem.attributedTitle = emojiAwareTitle("★ Set as Main Agent (workspace: ~/EliaAI)", color: .labelColor)
            setItem.target = self
            setItem.representedObject = ["name": sw.name, "action": "set"]
            submenu.addItem(setItem)
        }

        if let nextDate = subworkerManager.nextRunDate(for: sw) {
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "EEE HH:mm"
            let countdown = SubworkerManager.countdownLabel(until: nextDate)
            let when = countdown == "due" ? "due now" : "in \(countdown ?? "?")"
            let nextItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            nextItem.attributedTitle = emojiAwareTitle("🕐 Next Run: \(timeFormatter.string(from: nextDate)) (\(when))", color: .secondaryLabelColor)
            nextItem.isEnabled = false
            submenu.addItem(nextItem)
        }

        if let schedule = sw.scheduleType {
            let schedItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            schedItem.attributedTitle = emojiAwareTitle("📅 Schedule: \(schedule)", color: .secondaryLabelColor)
            schedItem.isEnabled = false
            submenu.addItem(schedItem)
        }

        let editSchedItem = NSMenuItem(title: "", action: #selector(openScheduleEditor(_:)), keyEquivalent: "")
        editSchedItem.attributedTitle = emojiAwareTitle("🗓 Edit Schedule…", color: .labelColor)
        editSchedItem.target = self
        editSchedItem.representedObject = sw.name
        submenu.addItem(editSchedItem)

        if let error = sw.lastError {
            let errItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            errItem.attributedTitle = emojiAwareTitle("❌ Error: \(truncatedMenuText(error, limit: 80))", color: .secondaryLabelColor)
            errItem.isEnabled = false
            errItem.toolTip = error
            submenu.addItem(errItem)
            let copyItem = NSMenuItem(title: "", action: #selector(copyErrorText(_:)), keyEquivalent: "")
            copyItem.attributedTitle = emojiAwareTitle("📋 Copy error", color: .labelColor)
            copyItem.target = self
            copyItem.representedObject = error
            submenu.addItem(copyItem)
        }

        if let completed = sw.lastCompleted {
            let elapsed = Date().timeIntervalSince(completed)
            let timeAgo = elapsed < 60 ? "\(Int(elapsed))s ago" : "\(Int(elapsed / 60))m ago"
            let completedItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            completedItem.attributedTitle = emojiAwareTitle("✅ Last Run: \(timeAgo)", color: .secondaryLabelColor)
            completedItem.isEnabled = false
            submenu.addItem(completedItem)
        }

        submenu.addItem(NSMenuItem.separator())

        let logItem = NSMenuItem(title: "", action: #selector(showLogs(_:)), keyEquivalent: "")
        logItem.attributedTitle = emojiAwareTitle("📋 View Logs…", color: .labelColor)
        logItem.target = self
        logItem.representedObject = sw.name
        submenu.addItem(logItem)

        let triggerItem = NSMenuItem(title: "", action: #selector(triggerSubworker(_:)), keyEquivalent: "")
        triggerItem.attributedTitle = emojiAwareTitle("⚡ Trigger Now", color: .labelColor)
        triggerItem.target = self
        triggerItem.representedObject = sw.name
        submenu.addItem(triggerItem)

        submenu.addItem(NSMenuItem.separator())

        if subworkerManager.pendingToggles.contains(sw.name) {
            let verb = sw.enabled ? "Enabling" : "Disabling"
            submenu.addItem(loadingMenuItem(text: "\(verb) \(sw.name)…"))
        } else if sw.enabled {
            let disableItem = NSMenuItem(title: "", action: #selector(disableSubworker(_:)), keyEquivalent: "")
            disableItem.attributedTitle = emojiAwareTitle("⏸️ Disable", color: .labelColor)
            disableItem.target = self
            disableItem.representedObject = sw.name
            submenu.addItem(disableItem)
        } else {
            let enableItem = NSMenuItem(title: "", action: #selector(enableSubworker(_:)), keyEquivalent: "")
            enableItem.attributedTitle = emojiAwareTitle("▶️ Enable", color: .labelColor)
            enableItem.target = self
            enableItem.representedObject = sw.name
            submenu.addItem(enableItem)
        }

        // ── Model ──
        submenu.addItem(NSMenuItem.separator())

        let currentModel = subworkerManager.currentModel(for: sw.name)
        let currentVariant = subworkerManager.currentVariant(for: sw.name)
        // A Devin CLI selection owns the agent's effective model: the CLI's
        // own config is the source of truth, the saved label is cosmetic.
        var modelLabel: String
        if let devinLabel = devinDisplayModel() {
            modelLabel = devinLabel
        } else {
            modelLabel = SubworkerModels.displayName(for: currentModel)
            if !currentVariant.isEmpty { modelLabel += " (\(currentVariant))" }
        }
        let modelHeader = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        modelHeader.attributedTitle = emojiAwareTitle("🧠 Model: \(modelLabel)", color: .secondaryLabelColor)
        modelHeader.isEnabled = false
        submenu.addItem(modelHeader)

        // Options populate lazily via NSMenuDelegate (catalog has 500+ entries).
        let modelSubmenu = NSMenu()
        modelSubmenu.autoenablesItems = false
        modelSubmenu.delegate = self
        modelSubmenu.identifier = NSUserInterfaceItemIdentifier(sw.name)
        let modelItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        modelItem.attributedTitle = emojiAwareTitle("🧠 Change Model…", color: .labelColor)
        modelItem.submenu = modelSubmenu
        submenu.addItem(modelItem)

        // ── Profile Photo ──
        submenu.addItem(NSMenuItem.separator())

        let hasPhoto = ProfilePhotos.shared.hasPhoto(for: sw.name)
        if hasPhoto {
            let removePhotoItem = NSMenuItem(title: "", action: #selector(removeProfilePhoto(_:)), keyEquivalent: "")
            removePhotoItem.attributedTitle = emojiAwareTitle("🗑 Remove Profile Photo", color: .systemRed)
            removePhotoItem.target = self
            removePhotoItem.representedObject = sw.name
            submenu.addItem(removePhotoItem)
        }

        let setPhotoItem = NSMenuItem(title: "", action: #selector(setProfilePhoto(_:)), keyEquivalent: "")
        setPhotoItem.attributedTitle = emojiAwareTitle(hasPhoto ? "📷 Change Profile Photo…" : "📷 Set Profile Photo…", color: .labelColor)
        setPhotoItem.target = self
        setPhotoItem.representedObject = sw.name
        submenu.addItem(setPhotoItem)

        return submenu
    }

    private func buildAttributedItem(dot: String, name: String, status: String, color: NSColor, badge: String? = nil) -> NSAttributedString {
        let result = NSMutableAttributedString()

        let dotIsEmoji = !(dot == "●" || dot == "○")
        result.append(NSAttributedString(string: "\(dot) ", attributes: [
            .foregroundColor: color,
            .font: dotIsEmoji ? NSFont.systemFont(ofSize: 10) : NSFont.menuFont(ofSize: 0)
        ]))

        // Name (truncated)
        let displayName = name.count > 22 ? String(name.prefix(20)) + "…" : name
        result.append(NSAttributedString(string: displayName, attributes: [
            .foregroundColor: NSColor.labelColor,
            .font: NSFont.menuFont(ofSize: 0)
        ]))

        // Right-aligned status with tab
        let statusAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.secondaryLabelColor,
            .font: NSFont.menuFont(ofSize: 0)
        ]
        let padding = String(repeating: " ", count: max(1, 24 - displayName.count))
        result.append(NSAttributedString(string: "\(padding)\(status)", attributes: statusAttrs))

        if let badge {
            let badgePad = String(repeating: " ", count: max(1, 10 - status.count))
            result.append(NSAttributedString(string: "\(badgePad)\(badge)", attributes: [
                .foregroundColor: NSColor.systemTeal,
                .font: NSFont.menuFont(ofSize: 0)
            ]))
        }

        return result
    }

    private func emojiAwareTitle(_ text: String, emojiSize: CGFloat = 10, color: NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let plainFont = NSFont.menuFont(ofSize: 0)
        let emojiFont = NSFont.systemFont(ofSize: emojiSize)

        for character in text {
            let isEmoji = character.unicodeScalars.first?.properties.isEmoji ?? false
            result.append(NSAttributedString(string: String(character), attributes: [
                .foregroundColor: color,
                .font: isEmoji ? emojiFont : plainFont
            ]))
        }
        return result
    }

    // MARK: - Log Popover

    /// Shows a log popover centered below the notch island (status item is
    /// hidden in island mode, so button-anchored show falls back to the
    /// bottom of the screen). Returns true when the popover was shown, false
    /// when no anchor and no button existed so the caller can try the button path.
    private func showLogPopoverBelowNotch(_ popover: NSPopover, contentWidth: CGFloat) -> Bool {
        guard let anchor = NotchIslandController.shared.logViewerAnchorPoint()
            ?? NSScreen.main.map({ NSPoint(x: $0.frame.midX, y: $0.frame.maxY - 32) }),
              NSScreen.main != nil else {
            if let button = statusItem.button {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                clampPopoverInsideScreen(popover)
                return true
            }
            return false
        }
        if !useNotchIsland, let button = statusItem.button, button.window != nil {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            clampPopoverInsideScreen(popover)
            return true
        }
        // Each notch popover needs its own live anchor: drop the previous one.
        notchLogAnchorPanel?.orderOut(nil)
        notchLogAnchorPanel = nil

        // NSPopover requires an anchor view: host a 1pt view in an invisible
        // panel at the notch point, show relative to it, then center the
        // popover window below the notch on the next runloop. The panel MUST
        // stay alive + ordered in while the popover is shown — ordering it out
        // (or deallocating it) drops the anchor and AppKit re-seats the
        // popover at the bottom of the screen. Retired in
        // closeAllLogPopovers / popoverDidClose.
        let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        let anchorPanel = NSPanel(
            contentRect: NSRect(x: anchor.x, y: anchor.y, width: 1, height: 1),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        anchorPanel.isOpaque = false
        anchorPanel.backgroundColor = .clear
        anchorPanel.hasShadow = false
        anchorPanel.ignoresMouseEvents = true
        anchorPanel.level = .statusBar
        anchorPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        anchorPanel.contentView?.addSubview(anchorView)
        anchorPanel.orderFront(nil)
        notchLogAnchorPanel = anchorPanel
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        let anchorX = anchor.x
        let anchorY = anchor.y
        DispatchQueue.main.async {
            if let win = popover.contentViewController?.view.window,
               let scr = win.screen ?? NSScreen.main {
                var frame = win.frame
                let w = frame.width > 0 ? frame.width : contentWidth
                frame.origin.x = anchorX - w / 2
                frame.origin.y = anchorY - frame.height - 8
                let vf = scr.visibleFrame
                frame.origin.x = max(vf.minX + 8, min(frame.origin.x, vf.maxX - w - 8))
                frame.origin.y = max(vf.minY + 8, min(frame.origin.y, vf.maxY - frame.height - 8))
                win.setFrame(frame, display: true)
            }
            // NOTE: anchor panel stays ordered in until the popover closes.
        }
        clampPopoverInsideScreen(popover)
        return true
    }

    private func clampPopoverInsideScreen(_ popover: NSPopover) {
        DispatchQueue.main.async { [weak popover] in
            guard let popover, popover.isShown,
                  let win = popover.contentViewController?.view.window,
                  let screen = win.screen ?? NSScreen.main else { return }
            let margin: CGFloat = 8
            var frame = win.frame
            let maxRight = screen.visibleFrame.maxX - margin
            let minLeft = screen.visibleFrame.minX + margin
            if frame.maxX > maxRight { frame.origin.x = maxRight - frame.width }
            if frame.minX < minLeft { frame.origin.x = minLeft }
            if frame != win.frame { win.setFrame(frame, display: true) }
        }
    }

    private func closeAllLogPopovers() {
        if let popover = logPopover, popover.isShown { popover.close() }
        logPopoverView?.releaseResources(); logPopoverView = nil
        logPopover?.contentViewController = nil
        if let popover = subworkerLogPopover, popover.isShown { popover.close() }
        subworkerLogPopoverView?.releaseResources(); subworkerLogPopoverView = nil
        subworkerLogPopover?.contentViewController = nil
        subworkerLogPopoverName = nil
        notchLogAnchorPanel?.orderOut(nil)
        notchLogAnchorPanel = nil
        updateNapAssertion()
    }

    /// Retires the notch anchor panel, but only when no log popover is on
    /// screen — didClose for a replaced popover must not pull the anchor of
    /// the popover that just opened.
    private func retireNotchLogAnchorIfIdle() {
        guard subworkerLogPopover?.isShown != true, logPopover?.isShown != true else { return }
        notchLogAnchorPanel?.orderOut(nil)
        notchLogAnchorPanel = nil
    }

    private var viewerPreferredUI: String { UserDefaults.standard.string(forKey: "viewerPreferredUI") ?? "logViewer" }
    /// Permanent click-path audit (release-safe): 3 lines per click, mirrors
    /// RunPopupController.logPopup precedent. Diagnoses dot-click routing.
    private func logClick(_ msg: String) {
        BoundedLogWriter.sharedClick.log(msg)
    }
    @objc private func showLogs(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        if viewerPreferredUI == "miniBubble" {
             closeAllLogPopovers(); let dropX = menuBarAnchorX(); RunPopupController.shared.show(for: name, dropX: dropX, duration: effectiveRunPopupDuration, baseURL: subworkerManager.currentBaseURL, showSessionSelector: true, disableAutoClose: true); return
        }
        closeAllLogPopovers()

        let popover = NSPopover()
        popover.contentSize = NSSize(width: 500, height: 400)
        popover.behavior = .semitransient
        popover.delegate = self

        let logView = LogPopoverView(subworkerName: name, baseURL: subworkerManager.currentBaseURL)
        logPopoverView = logView
        popover.contentViewController = NSHostingController(rootView: logView)

        logPopover = popover
        if useNotchIsland {
            if showLogPopoverBelowNotch(popover, contentWidth: 500) { return }
        }
        if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            clampPopoverInsideScreen(popover)
        }
    }

    @objc private func mainItemClicked(_ sender: NSStatusBarButton) {
        AppLog.d("mainItemClicked self=\(ObjectIdentifier(self)) senderTarget=\(String(describing: sender.target)) — button click received buttonNil=\(statusItem.button == nil) windowNil=\(statusItem.button?.window == nil) menuItems=\(mainMenu?.numberOfItems ?? -1)")
        // Toggle only when that agent's viewer is actually on screen; a stale
        // name alone must never swallow the click (self-healing toggle).
        let wasOpenName = (subworkerLogPopover?.isShown == true) ? subworkerLogPopoverName : nil
        // A primary click always dismisses open LogViewers — even when the
        // click itself bails out below (menu handled by AppKit) or opens the
        // main menu further down. Close is idempotent.
        closeAllLogPopovers()

        if NSApp.currentEvent?.type == .leftMouseDown { return }
        logClick("entry viewer=\(viewerPreferredUI) wasOpen=\(wasOpenName ?? "nil") popShown=\(subworkerLogPopover?.isShown ?? false)")
        logClick("state subs=\(subworkerManager.subworkers.count) runningCount=\(subworkerManager.runningCount) ws=\(subworkerManager.wsConnected) health=\(subworkerManager.serverHealth?.healthStatus ?? "nil") statusErr=\(subworkerManager.statusError ?? "nil") arrRunning=\(subworkerManager.subworkers.filter(\.running).map(\.name)) colimaRun=\(colimaManager.hasRunningInstance)")
        watchdogCheck()
        ensureStatusItemAlive()
        if mainMenu == nil || (mainMenu?.numberOfItems ?? 0) == 0 {
            AppLog.d("mainMenu was nil/empty at click — rebuilding synchronously")
            setupMenu()
            lastMenuHash = subworkerManager.subworkers.map { "\($0.name):\($0.enabled):\($0.running):\(subworkerManager.wsConnected):\(subworkerManager.hasError):\(subworkerManager.statusError ?? "")" }.joined().hashValue ^ colimaManager.instances.count
            menuRebuildThrottleWorkItem?.cancel()
        }
        let mouse = NSApp.currentEvent?.locationInWindow ?? sender.bounds.origin
        let point = sender.convert(mouse, from: nil)
        logClick("geom x=\(point.x) count=\(iconPhotoCount) startX=\(iconPhotosStartX) cellW=\(iconCellWidth) names=\(iconPhotoNames) boundsW=\(sender.bounds.width) side=\(UserDefaults.standard.string(forKey: "fleetPhotosSide") ?? "left")")
        // Freshness gate: recompose when cached hit-test geometry lags current
        // inputs (poll/timer interleavings), so clicks always test live state.
        let hitNames = currentFleetNames()
        let hitBarHeight = max(NSStatusBar.system.thickness, 20)
        if iconContentKey(runningNames: hitNames, barHeight: hitBarHeight) != lastIconKey {
            AppLog.d("click stale geometry — recomposing before hit-test")
            updateStatusIcon()
        }
        AppLog.d("click geometry x=\(point.x) count=\(iconPhotoCount) startX=\(iconPhotosStartX) cellW=\(iconCellWidth) names=\(iconPhotoNames) boundsW=\(sender.bounds.width)")

        // Hit-test from live data, not the cached vars: the cache can lag
        // poll/timer interleavings (dots painted, vars still empty) which
        // sent every dot-click to the menu fallback. Geometry mirrors
        // appendFleetPhotos exactly (left: pad-based; right: bounds-based).
        let freshCount = hitNames.count
        let freshCell = hitBarHeight - 2
        let freshPad: CGFloat = CGFloat(UserDefaults.standard.object(forKey: "fleetLeftPad") as? Double ?? 3)
        let freshSide = UserDefaults.standard.string(forKey: "fleetPhotosSide") ?? "left"
        let freshStartX: CGFloat = freshSide == "right"
            ? sender.bounds.width - CGFloat(freshCount) * freshCell
            : freshPad
        iconPhotoCount = freshCount
        iconPhotoNames = hitNames
        iconPhotosStartX = freshStartX
        iconCellWidth = freshCell
        logClick("freshHit count=\(freshCount) startX=\(freshStartX) cellW=\(freshCell) x=\(point.x)")
        if freshCount > 0, point.x >= freshStartX,
           point.x < freshStartX + CGFloat(freshCount) * freshCell {
            let idx = min(max(Int((point.x - freshStartX) / freshCell), 0), freshCount - 1)
            if idx < hitNames.count {
                let name = hitNames[idx]
                AppLog.d("agentDot click name=\(name) idx=\(idx) count=\(iconPhotoCount) startX=\(iconPhotosStartX) cellW=\(iconCellWidth) x=\(point.x) viewer=\(viewerPreferredUI)")
                logClick("dot name=\(name) idx=\(idx) hasPanel=\(RunPopupController.shared.hasPanel(for: name)) wasOpen=\(wasOpenName ?? "nil") viewer=\(viewerPreferredUI)")
                if RunPopupController.shared.hasPanel(for: name) {
                    RunPopupController.shared.retract(for: name)
                    logClick("branch=retract-toggle name=\(name)")
                    return
                }
                if wasOpenName == name {
                    logClick("branch=popover-toggle name=\(name)")
                    return
                }
                 if viewerPreferredUI == "miniBubble" {
                     let dropX = menuBarAnchorX(); RunPopupController.shared.show(for: name, dropX: dropX, duration: effectiveRunPopupDuration, baseURL: subworkerManager.currentBaseURL, showSessionSelector: true, disableAutoClose: true); logClick("branch=runpopup-show name=\(name)"); return
                 }
                showSubworkerLogPopover(for: name, button: sender)
                logClick("branch=logviewer-popover name=\(name)")
                return
            }
        }
        let shouldCloseDrops = UserDefaults.standard.object(forKey: "closeDropsOnPrimaryClick") as? Bool ?? true
        if shouldCloseDrops && RunPopupController.shared.panelCount > 0 {
            AppLog.d("primaryClick closeAllUnlocked Drops count=\(RunPopupController.shared.panelCount)")
            RunPopupController.shared.closeAllUnlocked()
        }
        if let menu = mainMenu {
            logClick("branch=menu-fallback (geometry miss)")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
        } else {
            AppLog.d("mainMenu still nil — nothing to show")
            statusItem.menu = mainMenu
            statusItem.button?.performClick(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.statusItem.menu = nil }
        }
    }

    private func reconcileSubworkerStatusItems() {
        if let shown = subworkerLogPopoverName,
           !subworkerManager.subworkers.contains(where: { $0.name == shown }) {
            subworkerLogPopover?.performClose(nil)
            subworkerLogPopover = nil
            subworkerLogPopoverName = nil
        }
        purgeStaleErrors()
        updateStatusIcon()
    }

    /// Drops error badges older than 10 min so the menu/icons always reflect
    /// the latest server state. Runs on the 30 s timer too, because the
    /// publish-driven sink can go quiet for hours (equality guards suppress
    /// no-change publishes) and otherwise the purge would starve.
    private func purgeStaleErrors() {
        // Never mutate @Published state synchronously inside its own Combine sink:
        // that re-publishes on the same runloop turn and recursed until stack-guard
        // overflow (EXC_BAD_ACCESS, 50k-frame cycle via Published.withMutation).
        // Collect here, clear on the next turn — each pass then terminates.
        let now = Date()
        let stale = subworkerManager.subworkers.indices.filter { i in
            !subworkerManager.subworkers[i].running
                && subworkerManager.subworkers[i].lastErrorAt.map({ now.timeIntervalSince($0) > 600 }) == true
        }
        if !stale.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for i in stale where i < self.subworkerManager.subworkers.indices.count {
                    self.subworkerManager.subworkers[i].lastError = nil
                    self.subworkerManager.subworkers[i].lastErrorAt = nil
                }
                self.lastIconKey = ""
                self.updateStatusIcon()
            }
        }
    }

    /// Draw running-agent photos flush against the banner; stuck together.
    private func appendFleetPhotos(to base: NSImage, names: [String], barHeight: CGFloat) -> NSImage {
        let cell = barHeight - 2
        let gap: CGFloat = 1
        let badges: [(photo: NSImage?, monogram: String, color: NSColor, hasError: Bool)] = names.map { name in
            let sw = subworkerManager.subworkers.first(where: { $0.name == name })
            let color = sw.map { subworkerColor(for: $0) } ?? .systemGreen
            // Raw photo, not `circularPhoto`: a pre-cropped circle clipped by a
            // rounded rect keeps transparent corners, so the badge stayed round
            // no matter what shape was selected. The clip below shapes it.
            return (ProfilePhotos.shared.photo(for: name),
                    monogram(for: name),
                    color,
                    sw?.lastError != nil)
        }
        iconCellWidth = cell
        let side = UserDefaults.standard.string(forKey: "fleetPhotosSide") ?? "left"
        let storedPad = UserDefaults.standard.object(forKey: "fleetLeftPad") as? Double
        let pad: CGFloat = CGFloat(storedPad ?? 3)
        let fleetWidth = pad + CGFloat(names.count) * cell + gap
        if side == "right" {
            iconPhotosStartX = base.size.width + pad
        } else {
            iconPhotosStartX = pad
        }
        iconPhotoCount = names.count
        iconPhotoNames = names

        let total: CGFloat = side == "right"
            ? iconPhotosStartX + CGFloat(names.count) * cell
            : fleetWidth + base.size.width
        let isSquare = (UserDefaults.standard.string(forKey: "dropPhotoShape") ?? "round") == "square"
        let composed = NSImage(size: NSSize(width: total, height: max(base.size.height, barHeight)))
        composed.lockFocus()
        for (i, badge) in badges.enumerated() {
            let rect = NSRect(x: iconPhotosStartX + CGFloat(i) * cell, y: 0, width: cell, height: barHeight)
            let diameter = rect.height * 0.86
            let dotRect = NSRect(x: rect.midX - diameter / 2,
                                 y: (rect.height - diameter) / 2,
                                 width: diameter,
                                 height: diameter)
            let dotRadius: CGFloat = isSquare ? diameter * 0.27 : diameter / 2
            let dotPath = NSBezierPath(roundedRect: dotRect, xRadius: dotRadius, yRadius: dotRadius)
            badge.color.setFill()
            dotPath.fill()

            NSGraphicsContext.saveGraphicsState()
            let photoRect = dotRect.insetBy(dx: 1, dy: 1)
            // Same radius as the dot behind it: a square badge with a round
            // photo inside reads as a rendering bug.
            let photoRadius: CGFloat = isSquare ? photoRect.width * 0.27 : photoRect.width / 2
            NSBezierPath(roundedRect: photoRect, xRadius: photoRadius, yRadius: photoRadius).addClip()
            if let photo = badge.photo {
                let scale = max(photoRect.width / photo.size.width, photoRect.height / photo.size.height)
                photo.draw(in: NSRect(
                    x: photoRect.midX - photo.size.width * scale / 2,
                    y: photoRect.midY - photo.size.height * scale / 2,
                    width: photo.size.width * scale,
                    height: photo.size.height * scale
                ), from: .zero, operation: .sourceOver, fraction: 1.0)
            } else {
                let font = NSFont.systemFont(ofSize: diameter * 0.4, weight: .bold)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
                let str = NSAttributedString(string: badge.monogram, attributes: attrs)
                let tsz = str.size()
                str.draw(at: NSPoint(x: dotRect.midX - tsz.width / 2, y: dotRect.midY - tsz.height / 2))
            }
            NSGraphicsContext.restoreGraphicsState()
            if badge.hasError {
                let badgeR = diameter * 0.30
                let badgeRect = NSRect(
                    x: dotRect.maxX - badgeR * 1.9,
                    y: dotRect.maxY - badgeR * 1.9,
                    width: badgeR * 2,
                    height: badgeR * 2
                )
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: badgeRect).fill()
                NSColor.white.setStroke()
                NSBezierPath(ovalIn: badgeRect).stroke()
                let font = NSFont.systemFont(ofSize: badgeR * 1.1, weight: .black)
                let str = NSAttributedString(string: "!", attributes: [.font: font, .foregroundColor: NSColor.white])
                let tsz = str.size()
                str.draw(at: NSPoint(x: badgeRect.midX - tsz.width / 2, y: badgeRect.midY - tsz.height / 2))
            }
        }
        let baseX: CGFloat = side == "right" ? 0 : fleetWidth
        iconBaseStartX = baseX
        base.draw(at: NSPoint(x: baseX, y: (barHeight - base.size.height) / 2),
                  from: .zero, operation: .sourceOver, fraction: 1.0)
        composed.unlockFocus()
        return composed
    }

    private func subworkerIconWithBorder(photo: NSImage, color: NSColor) -> NSImage {
        let barHeight = max(NSStatusBar.system.thickness, 20)
        let size = NSSize(width: barHeight, height: barHeight)
        let diameter = barHeight * 0.98
        return NSImage(size: size, flipped: false) { rect in
            let dotRect = NSRect(
                x: (rect.width - diameter) / 2,
                y: (rect.height - diameter) / 2,
                width: diameter,
                height: diameter
            )
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()

            let photoInset: CGFloat = 1
            let photoRect = dotRect.insetBy(dx: photoInset, dy: photoInset)
            let clipPath = NSBezierPath(ovalIn: photoRect)
            clipPath.addClip()

            let imageSize = photo.size
            let scaleW = photoRect.width / imageSize.width
            let scaleH = photoRect.height / imageSize.height
            let scale = max(scaleW, scaleH)
            let drawW = imageSize.width * scale
            let drawH = imageSize.height * scale
            let drawRect = NSRect(
                x: photoRect.midX - drawW / 2,
                y: photoRect.midY - drawH / 2,
                width: drawW,
                height: drawH
            )
            photo.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
    }

    private func subworkerColor(for sw: SubworkerInfo) -> NSColor {
        sw.lastError != nil ? .systemRed : .systemGreen
    }

    private func monogram(for name: String) -> String {
        let parts = name.split(separator: "-").map(String.init)
        let initials = parts.prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
        if initials.count == 2 { return initials }
        let firstWord = parts.first ?? name
        return String(firstWord.prefix(2)).uppercased()
    }

    private func subworkerIcon(monogram: String, color: NSColor) -> NSImage {
        let barHeight = max(NSStatusBar.system.thickness, 20)
        let size = NSSize(width: barHeight, height: barHeight)
        return NSImage(size: size, flipped: false) { rect in
            let diameter = rect.height * 0.98
            let dotRect = NSRect(
                x: (rect.width - diameter) / 2,
                y: (rect.height - diameter) / 2,
                width: diameter,
                height: diameter
            )
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            let font = NSFont.systemFont(ofSize: diameter * 0.44, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let textSize = monogram.size(withAttributes: attrs)
            monogram.draw(
                at: NSPoint(x: dotRect.midX - textSize.width / 2, y: dotRect.midY - textSize.height / 2),
                withAttributes: attrs
            )
            return true
        }
    }

    private func showSubworkerLogPopover(for name: String, button: NSButton?) {
        if viewerPreferredUI == "miniBubble" {
            let dropX = menuBarAnchorX(); RunPopupController.shared.show(for: name, dropX: dropX, duration: effectiveRunPopupDuration, baseURL: subworkerManager.currentBaseURL, showSessionSelector: true); return
        }
if let popover = subworkerLogPopover {
            if subworkerLogPopoverName == name && popover.isShown {
                return
            }
            popover.close()
            subworkerLogPopoverView?.releaseResources(); subworkerLogPopoverView = nil
            popover.contentViewController = nil
            subworkerLogPopoverName = nil
        }
        // Reuse one NSPopover. Building a fresh one per open leaked a ~7 MB
        // CoreAnimation IOSurface every presentation (measured: 404 MB of
        // 436 MB footprint was IOSurface after 60 cycles) with window and heap
        // counts flat — it was the per-presentation backing store, not objects.
        let popover = subworkerLogPopover ?? {
            let p = NSPopover()
            p.contentSize = NSSize(width: 520, height: 400)
            p.behavior = .semitransient
            p.delegate = self
            return p
        }()
        let sv = LogPopoverView(subworkerName: name, baseURL: subworkerManager.currentBaseURL)
        subworkerLogPopoverView = sv
        popover.contentViewController = NSHostingController(rootView: sv)
        subworkerLogPopover = popover
        subworkerLogPopoverName = name
        NSApp.activate(ignoringOtherApps: true)
        if useNotchIsland {
            if showLogPopoverBelowNotch(popover, contentWidth: 520) { return }
            guard let button else {
                subworkerLogPopover = nil
                subworkerLogPopoverName = nil
                return
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            clampPopoverInsideScreen(popover)
            return
        }
        guard let button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        clampPopoverInsideScreen(popover)
    }

    // MARK: - Subworker Actions

    @objc private func triggerSubworker(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        subworkerManager.triggerSubworker(name)
    }

    /// Agents enabled from this menu, kept until they stop reporting running. Their
    /// transitions must not raise the drop popup.
    @Published private var suppressDropFor: Set<String> = []

    @objc private func enableSubworker(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        suppressDropFor.insert(name)
        subworkerManager.enableSubworker(name)
        updateStatusIcon()
        forceMenuRebuild()
    }

    @objc private func disableSubworker(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        suppressDropFor.remove(name)
        subworkerManager.disableSubworker(name)
        updateStatusIcon()
        forceMenuRebuild()
    }

    private func forceMenuRebuild() {
        menuRebuildThrottleWorkItem?.cancel()
        menuRebuildThrottleWorkItem = nil
        lastMenuHash = subworkerManager.subworkers.map { "\($0.name):\($0.enabled):\($0.running)" }.joined().hashValue ^ colimaManager.instances.count
        setupMenu()
        updateStatusIcon()
    }

    @objc private func setSubworkerModel(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let name = info["name"],
              let modelID = info["model"] else { return }
        let variant = info["variant"] ?? ""
        subworkerManager.setModel(modelID, variant: variant, for: name)
        // Picking an opencode model is an explicit "leave Devin": the CLI's
        // global `agent.model` otherwise keeps routing every run to Devin and
        // the header keeps saying Devin no matter what was just chosen.
        clearDevinSelection()
        setupMenu()
    }

    /// Drop the Devin CLI selection so `DevinRunner.isEnabled` turns false and
    /// the agent falls back to its opencode model. The UserDefaults pair is
    /// only a label cache; leaving it behind made the menu keep showing Devin
    /// after the CLI config had already been cleared.
    private func clearDevinSelection() {
        try? DevinConfig.clearModel()
        UserDefaults.standard.removeObject(forKey: "devin.model")
        UserDefaults.standard.removeObject(forKey: "devin.modelLabel")
    }

    @objc private func toggleMainAgent(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let name = info["name"],
              let action = info["action"] else { return }
        if action == "set" {
            subworkerManager.setMainAgent(name)
        } else {
            subworkerManager.setMainAgent("elia")
        }
        setupMenu()
    }

    @objc private func reconnectServer() {
        subworkerManager.start()
    }

    @objc private func cleanRamAndIdle(_ sender: NSMenuItem) {
        sender.isEnabled = false
        let original = sender.attributedTitle
        sender.attributedTitle = emojiAwareTitle("🧹 Cleaning…", color: .secondaryLabelColor)
        AppLog.d("Manual RAM cleanup triggered")
        showTopbarToast(emoji: "🧹", message: "Cleaning RAM + Idle Cleaner…", spinning: true)

        // The Rust server does not go through the Docker control plane, so there
        // is no /server/cleanup to call for it — clean natively instead.
        if opencodeServerManager.isHealthy || !opencodeServerManager.otherServers.isEmpty {
            opencodeServerManager.clean { [weak self] result in
                guard let self else { return }
                sender.isEnabled = true
                sender.attributedTitle = original
                self.hideTopbarToast()
                switch result {
                case .success(let summary):
                    self.showCleanupAlert(title: "Cleanup done", message: summary)
                case .failure(let error):
                    self.showCleanupAlert(title: "Cleanup failed", message: error.localizedDescription)
                }
                self.refreshStatus()
            }
            return
        }

        Task { @MainActor [weak self] in
            defer {
                sender.isEnabled = true
                sender.attributedTitle = original
                self?.hideTopbarToast()
            }
            guard let self else { return }
            guard let url = URL(string: "\(self.subworkerManager.currentBaseURL)/server/cleanup") else { return }
            var request = EliaAuth.authorize(url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["restart_opencode": true, "run_idle_cleaner": true])
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["ok"] as? Bool) == true else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    self.showCleanupAlert(title: "Cleanup failed", message: "HTTP \(code). See logs for details.")
                    return
                }
                let message: String
                var detail = ""
                if let freed = json["freed_mb"] as? Int,
                   let before = json["rss_before_mb"] as? Int,
                   let after = json["rss_after_mb"] as? Int {
                    message = "Freed \(freed) MB (RSS \(before)→\(after)) + idle cleaned."
                } else {
                    message = "Cleanup done (RSS unreadable) + idle cleaned."
                }
                if let oldPid = json["old_pid"] as? Int, let newPid = json["new_pid"] as? Int {
                    detail += "opencode pid \(oldPid) → \(newPid)\n"
                }
                if let steps = json["steps"] as? [[String: Any]] {
                    for step in steps {
                        let name = step["name"] as? String ?? "?"
                        let ok = (step["ok"] as? Bool) ?? false
                        let info = step["detail"] as? String ?? ""
                        let ms = step["duration_ms"] as? Int ?? 0
                        detail += "\(ok ? "✅" : "❌") \(name) — \(info) (\(ms)ms)\n"
                    }
                }
                if let procs = json["processes"] as? [[String: Any]], !procs.isEmpty {
                    detail += "\nCleaned processes:\n"
                    for proc in procs.prefix(20) {
                        let pid = proc["pid"] as? Int ?? 0
                        let label = proc["label"] as? String ?? "?"
                        detail += "  • pid \(pid) [\(label)]\n"
                    }
                    if procs.count > 20 {
                        detail += "  … +\(procs.count - 20) more\n"
                    }
                } else {
                    detail += "\nNo stale processes found — nothing to kill."
                }
                if let ms = json["duration_ms"] as? Int {
                    detail += "\nTotal: \(ms)ms"
                }
                AppLog.d("cleanup done: \(message)")
                self.showCleanupDetailAlert(title: "RAM Cleanup Done", message: message, detail: detail)
                await self.subworkerManager.fetchServerHealth()
                await self.subworkerManager.fetchStatus()
            } catch {
                self.showCleanupAlert(title: "Cleanup failed", message: error.localizedDescription)
            }
        }
    }

    private func showCleanupDetailAlert(title: String, message: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        scroll.hasVerticalScroller = true
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        textView.string = detail
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.isEditable = false
        textView.backgroundColor = .clear
        scroll.documentView = textView
        alert.accessoryView = scroll
        alert.runModal()
    }

    private func showCleanupAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func showTopbarToast(emoji: String, message: String, spinning: Bool, autoHideAfter: TimeInterval? = nil) {
        guard let screen = NSScreen.main else { return }
        toastHideWorkItem?.cancel()

        // Reuse the existing panel when one is up: swapping contentView mid-flight
        // keeps the fade and avoids stacking a second toast on the first.
        let width: CGFloat = 320
        let x = menuBarAnchorX() - width / 2
        let clampedX = max(screen.frame.minX + 8, min(x, screen.frame.maxX - width - 8))
        let panel: NSPanel
        if let existing = topbarToastPanel {
            panel = existing
        } else {
            let y = screen.frame.maxY - NSStatusBar.system.thickness - 52 - 8
            panel = NSPanel(contentRect: NSRect(x: clampedX, y: y, width: width, height: 44),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isMovableByWindowBackground = false
            panel.alphaValue = 0
            topbarToastPanel = panel
        }

        let hosting = NSHostingView(rootView: TopbarToastView(
            emoji: emoji, message: message, spinning: spinning, elapsedFrom: spinning ? Date() : nil
        ))
        panel.contentView = hosting
        // The verdict can be a long reason, so the height follows the text instead
        // of clipping it into a 44pt strip.
        let height = max(44, hosting.fittingSize.height + 8)
        let y = screen.frame.maxY - NSStatusBar.system.thickness - height - 8
        panel.setFrame(NSRect(x: clampedX, y: y, width: width, height: height), display: true)

        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().alphaValue = 1
        })

        if let autoHideAfter {
            let item = DispatchWorkItem { [weak self] in self?.hideTopbarToast() }
            toastHideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHideAfter, execute: item)
        }
    }

    private func hideTopbarToast() {
        toastHideWorkItem?.cancel()
        toastHideWorkItem = nil
        guard let p = topbarToastPanel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            p.animator().alphaValue = 0
        }, completionHandler: { p.orderOut(nil); self.topbarToastPanel = nil })
    }

    @objc private func setProfilePhoto(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }

        let panel = NSOpenPanel()
        panel.title = "Profile Photo for \(name)"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        guard panel.runModal() == .OK, let url = panel.url else { return }

        if ProfilePhotos.shared.setPhoto(for: name, sourceURL: url) {
            lastIconKey = ""
            lastStaticKey = ""
            cachedStaticIcon = nil
            updateStatusIcon()
            reconcileSubworkerStatusItems()
            setupMenu()
        }
    }

    @objc private func removeProfilePhoto(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        ProfilePhotos.shared.removePhoto(for: name)
        lastIconKey = ""
        lastStaticKey = ""
        cachedStaticIcon = nil
        updateStatusIcon()
        reconcileSubworkerStatusItems()
        setupMenu()
    }

    /// Local-model popup: custom base URL plus Ollama auto-detection. Sits
    /// outside the bridge roster because the engine's model catalog only lists
    /// hosted providers.
    @objc private func openLocalModelEditor(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }

        let rootView = LocalModelView(
            agentName: name,
            currentModel: subworkerManager.currentModel(for: name),
            onClose: { [weak self] in self?.localModelWindow?.close() },
            onApply: { [weak self] server, model in
                guard let self else { return }
                let modelID = "\(server.providerID)/\(model.id)"
                self.subworkerManager.setModel(
                    modelID,
                    variant: "",
                    for: name,
                    providerBaseURL: server.baseURL
                )
                self.clearDevinSelection()
                self.showTopbarToast(emoji: "🖥️", message: "\(name) → \(modelID)", spinning: false, autoHideAfter: 5)
                self.localModelWindow?.close()
                self.setupMenu()
            }
        )

        if let window = localModelWindow {
            let host = NSHostingView(rootView: rootView)
            window.contentView = host
            window.setContentSize(host.fittingSize)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 572, height: 460),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Local Model"
        let host = NSHostingView(rootView: rootView)
        window.contentView = host
        // The view owns its height; a fixed window size left a dead band
        // between the caption and the footer.
        window.setContentSize(host.fittingSize)
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        localModelWindow = window
    }

    /// "Devin — <label>" when the Devin CLI has a model configured, nil when
    /// the agent should display its opencode roster model. The CLI config is
    /// authoritative; the saved UserDefaults pair is only a label cache.
    private func devinDisplayModel() -> String? {
        // The CLI config is authoritative: no UserDefaults fallback, or a
        // stale label outlives the selection and the menu keeps showing Devin
        // after the user switched the agent back to an opencode model.
        guard let uid = DevinConfig.currentModel(), !uid.isEmpty else { return nil }
        let savedUID = UserDefaults.standard.string(forKey: "devin.model")
        let label = (savedUID == uid)
            ? UserDefaults.standard.string(forKey: "devin.modelLabel")
            : nil
        return "Devin — \(label ?? uid)"
    }

    /// Devin CLI model picker. Sits next to the local-model entry: shows the
    /// logged-in `devin` account and its last-known quota, and Apply writes
    /// the chosen model straight into ~/.config/devin/config.json. Account
    /// switching stays a manual `devin-reset` operation — never exposed here.
    @objc private func openDevinChooser(_ sender: NSMenuItem) {
        guard let agentName = sender.representedObject as? String else { return }

        let rootView = DevinAccountModelView(
            agentName: agentName,
            currentModel: subworkerManager.currentModel(for: agentName),
            onClose: { [weak self] in
                guard let win = self?.devinWindow else { return }
                win.contentView = nil
                DispatchQueue.main.async { win.close() }
            },
            onApply: { [weak self] account, variant in
                guard let self else { return }
                UserDefaults.standard.set(variant.modelUID, forKey: "devin.model")
                UserDefaults.standard.set(variant.label, forKey: "devin.modelLabel")
                UserDefaults.standard.set(account.email, forKey: "devin.account")

                // Devin is managed directly: the model goes into the CLI's
                // own config (~/.config/devin/config.json → agent.model), so
                // the next `devin` session uses it. BunControl/opencode is
                // not involved — it has no devin-cli provider anyway.
                do {
                    try DevinConfig.applyModel(variant.modelUID)
                    self.showTopbarToast(emoji: "🧠",
                        message: "Devin CLI → \(variant.label)", spinning: false, autoHideAfter: 5)
                } catch {
                    self.showTopbarToast(emoji: "⚠️",
                        message: "Saved, but config write failed: \(error.localizedDescription)",
                        spinning: false, autoHideAfter: 6)
                }
                // Closing the NSWindow synchronously inside the Apply callback
                // crashed AppKit: _postWindowNeedsUpdateConstraints fired while
                // the SwiftUI hosting view was still mid-layout. Tear the view
                // down first, then close on the next runloop tick.
                if let win = self.devinWindow {
                    win.contentView = nil
                    DispatchQueue.main.async { win.close() }
                }
                self.setupMenu()
            }
        )

        if let window = devinWindow {
            let host = NSHostingView(rootView: rootView)
            window.contentView = host
            window.setContentSize(host.fittingSize)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 660),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Devin CLI"
        let host = NSHostingView(rootView: rootView)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        devinWindow = window
    }

    @objc private func openScheduleEditor(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let rootView = SchedulePopoverView(
            agentName: name,
            manager: subworkerManager,
            onClose: { [weak self] in self?.scheduleWindow?.close() }
        )
        if let window = scheduleWindow {
            window.title = "Schedule — \(name)"
            window.contentView = NSHostingView(rootView: rootView)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 404, height: 640),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Schedule — \(name)"
        window.contentView = NSHostingView(rootView: rootView)
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        scheduleWindow = window
    }

    /// Wires the voice router to the bridge and arms the trigger.
    ///
    /// The roster comes from the live subworker list, not a hardcoded list:
    /// a wake phrase that names an agent the bridge does not know would
    /// 404 on the trigger.
    private func setupVoiceRouter() {
        let router = VoiceCommandRouter.shared
        router.rosterProvider = { [weak self] in
            guard let self else { return [] }
            var names = self.subworkerManager.subworkers.map(\.name)
            let main = self.subworkerManager.mainAgentName
            if !main.isEmpty, !names.contains(main) {
                names.insert(main, at: 0)
            }
            return names
        }
        router.triggerHandler = { [weak self] agent, prompt in
            self?.subworkerManager.triggerSubworker(agent, prompt: prompt)
        }
        router.repoPathProvider = { SubworkerServerManager.configuredRepoPath }
        router.serverConnectedProvider = { [weak self] in
            guard let self else { return false }
            return self.subworkerManager.wsConnected && self.subworkerManager.statusError == nil
        }
        // Picking an agent in the panel shows the run animation, so the
        // user sees which agent the command is going to.
        router.pickerSelectHandler = { [weak self] agent in
            guard let self else { return }
            let dropX = self.menuBarAnchorX()
            RunPopupController.shared.show(for: agent,
                                           dropX: dropX,
                                           duration: 5,
                                           baseURL: self.subworkerManager.currentBaseURL,
                                           disableAutoClose: false)
        }
        voiceRouter = router
        router.applySettings()
        // The panel only opens when the voice flow needs it — after a
        // finished transcription. The roster is kept in sync so the panel
        // is never stale when it does open.
        subworkerManager.$subworkers
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                VoiceAgentPickerController.shared.setRoster(self.subworkerManager.subworkers.map(\.name))
            }
            .store(in: &cancellables)
    }

    /// `elia://voice?text=…` — the route the OS-owned dictation uses.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            voiceRouter?.handle(url: url)
        }
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor,
                                         withReplyEvent reply: NSAppleEventDescriptor) {
        let urlString = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue
        AppLog.important("handleGetURLEvent url=\(urlString ?? "<nil>")")
        guard let urlString, let url = URL(string: urlString) else { return }
        voiceRouter?.handle(url: url)
    }

    /// Record a few seconds and transcribe them, without firing any agent.
    @objc private func testMicrophone() {
        guard AudioSettings.enabled else { return }
        voiceRouter?.runMicTest { [weak self] result in
            let text = result ?? "nothing was heard"
            Task { @MainActor [weak self] in
                self?.showTopbarToast(emoji: result == nil ? "❌" : "🎤",
                                       message: text,
                                       spinning: false,
                                       autoHideAfter: 6.0)
            }
        }
    }

    @objc private func openTopbarSettings(_ sender: NSMenuItem) {        if let w = topbarSettingsWindow { w.close() }
        let contentView = NSHostingView(rootView: TopbarSettingsView(
            iconProvider: { [weak self] in self?.statusItem.button?.image },
            onRefresh: { [weak self] in
                self?.updateStatusIcon()
                self?.setupMenu()
            },
            onTestRunPopup: { [weak self] in
                guard let self else { return }
                let dropX = self.menuBarAnchorX()
                let name = self.subworkerManager.subworkers.first?.name ?? "test-agent"
                 let dur = self.effectiveRunPopupDuration
                  RunPopupController.shared.show(for: name, dropX: dropX, duration: dur == 0 ? 10 : dur, baseURL: subworkerManager.currentBaseURL, disableAutoClose: true)
             },
            onOrderChange: { [weak self] mode in
                self?.subworkerManager.fleetOrderMode = mode
                self?.updateStatusIcon()
            },
            onVoiceSettingsChanged: { [weak self] in
                self?.voiceRouter?.applySettings()
            }
        ))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 460, height: 380)
        window.isReleasedWhenClosed = false
        window.title = "Topbar Settings"
        window.contentView = contentView
        window.center()
        window.level = .floating
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        topbarSettingsWindow = window
    }

    private func startIconPulseObserver() {
        NotificationCenter.default.addObserver(forName: .eliaPulseMainIcon, object: nil, queue: .main) { [weak self] _ in
            guard let button = self?.statusItem.button else { return }
            var delay = 0.0
            for _ in 0..<4 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { button.alphaValue = 0.15 }
                delay += 0.25
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { button.alphaValue = 1.0 }
                delay += 0.25
            }
        }
    }

    // MARK: - Server URL Preference

    private func addServerURLMenuItems(to menu: NSMenu) {
        let currentURL = UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656"
        let urlDisplayItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        urlDisplayItem.attributedTitle = emojiAwareTitle("🔗 Server: \(currentURL)", color: .secondaryLabelColor)
        urlDisplayItem.isEnabled = false
        menu.addItem(urlDisplayItem)

        let urlItem = NSMenuItem(title: "", action: #selector(changeServerURL), keyEquivalent: "")
        urlItem.attributedTitle = emojiAwareTitle("🔗 Change Server URL…", color: .labelColor)
        urlItem.target = self
        menu.addItem(urlItem)

        let authItem = NSMenuItem(title: "", action: #selector(setAuthToken), keyEquivalent: "")
        let hasCustomToken = !(UserDefaults.standard.string(forKey: "eliaAuthToken") ?? "").isEmpty
        authItem.attributedTitle = emojiAwareTitle(hasCustomToken ? "🔑 Auth Token: custom" : "🔑 Auth Token: default", color: .secondaryLabelColor)
        authItem.target = self
        menu.addItem(authItem)
    }

    @objc private func setAuthToken() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Auth Token"
        alert.informativeText = "Leave empty to use the built-in default token."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: UserDefaults.standard.string(forKey: "eliaAuthToken") ?? "")
        field.placeholderString = "ELIA_AUTH_TOKEN"
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        UserDefaults.standard.set(field.stringValue.trimmingCharacters(in: .whitespaces), forKey: "eliaAuthToken")
        subworkerManager.updateBaseURL(subworkerManager.currentBaseURL)
    }

    @objc private func changeServerURL() {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "Subworker Server URL"
        alert.informativeText = "Enter the FastAPI server base URL."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(string: UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656")
        field.placeholderString = "http://localhost:5656"
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let url = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty else { return }

        UserDefaults.standard.set(url, forKey: "subworkerServerURL")
        subworkerManager.updateBaseURL(url)
    }

    private func addTunnelMenuItems(to menu: NSMenu) {
        let current = UserDefaults.standard.string(forKey: "tunnelDomain") ?? ""
        let title = current.isEmpty ? "🌐 Setup Remote Domain…" : "🌐 Remote Domain: \(current)"
        let domainItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        domainItem.attributedTitle = emojiAwareTitle(title, color: .secondaryLabelColor)
        domainItem.isEnabled = false
        menu.addItem(domainItem)
        if !current.isEmpty {
            menu.addItem(tunnelStatusMenuItem())
        }
        let setupItem = NSMenuItem(title: "", action: #selector(setupTunnel), keyEquivalent: "")
        let label = current.isEmpty ? "🌐 Setup Remote Domain…" : "🌐 Change Remote Domain…"
        setupItem.attributedTitle = emojiAwareTitle(label, color: .labelColor)
        setupItem.target = self
        menu.addItem(setupItem)
        if !current.isEmpty {
            let resetItem = NSMenuItem(title: "", action: #selector(resetTunnel), keyEquivalent: "")
            resetItem.attributedTitle = emojiAwareTitle("🌐 Reset Remote Domain…", color: .systemRed)
            resetItem.target = self
            menu.addItem(resetItem)
        }
    }

    private func tunnelStatusMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.isEnabled = false

        guard let cache = tunnelStatusCache else {
            item.attributedTitle = emojiAwareTitle("🌐 Tunnel: checking…", color: .secondaryLabelColor)
            return item
        }

        let running = cache["cloudflared_running"] as? Bool ?? false
        let publicOk = cache["public_ok"] as? Bool ?? false
        let step = cache["step"] as? String ?? ""
        let lastError = cache["last_error"] as? String

        if step == "error", let lastError, !lastError.isEmpty {
            item.attributedTitle = emojiAwareTitle("🔴 Tunnel error — \(lastError)", color: .systemRed)
            item.toolTip = lastError
        } else if publicOk {
            item.attributedTitle = emojiAwareTitle("🟢 Tunnel live — reachable everywhere", color: .systemGreen)
        } else if running {
            item.attributedTitle = emojiAwareTitle("🟠 Connector up — verifying access…", color: .systemOrange)
        } else {
            item.attributedTitle = emojiAwareTitle("🔴 Connector stopped", color: .systemRed)
        }
        return item
    }

    private func refreshTunnelStatus() {
        guard UserDefaults.standard.string(forKey: "tunnelDomain") != nil,
              !tunnelStatusInFlight else { return }
        // This only feeds a menu line. With no menu and no popup on screen it
        // is a network round-trip nobody can see, so skip it while idle.
        guard isMenuOpen || tunnelStatusCache == nil else { return }
        tunnelStatusInFlight = true
        let baseURL = UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656"
        guard let url = URL(string: "\(baseURL)/tunnel/status") else {
            tunnelStatusInFlight = false
            return
        }
        var req = EliaAuth.authorize(url)
        req.httpMethod = "GET"
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.tunnelStatusInFlight = false
                guard let data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                let changed = self.tunnelStatusCache.map { prev in
                    prev["step"] as? String != json["step"] as? String
                        || prev["cloudflared_running"] as? Bool != json["cloudflared_running"] as? Bool
                        || prev["public_ok"] as? Bool != json["public_ok"] as? Bool
                        || (prev["last_error"] as? String ?? "") != (json["last_error"] as? String ?? "")
                } ?? true
                guard changed else { return }
                self.tunnelStatusCache = json
                self.setupMenu()
            }
        }.resume()
    }

    @objc private func resetTunnel() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Reset Cloudflare?"
        alert.informativeText = "This permanently deletes the DNS record and the tunnel on Cloudflare and stops the connector. The server goes back to LAN-only until setup runs again."
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let baseURL = UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656"
        guard let url = URL(string: "\(baseURL)/tunnel/remove") else { return }
        var req = EliaAuth.authorize(url)
        req.httpMethod = "POST"
        URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in
            DispatchQueue.main.async {
                UserDefaults.standard.removeObject(forKey: "tunnelDomain")
                self?.setupMenu()
                let done = NSAlert()
                done.messageText = "Cloudflare reset"
                done.informativeText = "The domain was removed from Cloudflare and the connector stopped."
                done.runModal()
            }
        }.resume()
    }

    @objc private func setupTunnel() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Remote Domain (Cloudflare Tunnel)"
        alert.informativeText = "Enter your domain (e.g. your-domain.com) and your Cloudflare API Token (Zone:DNS Edit + Account:Tunnel Edit). The server will create the tunnel on your Mac (local network required)."
        alert.addButton(withTitle: "Setup Tunnel")
        alert.addButton(withTitle: "Cancel")
        let domainField = NSTextField(string: UserDefaults.standard.string(forKey: "tunnelDomain") ?? "")
        domainField.placeholderString = "your-domain.com"
        domainField.frame = NSRect(x: 0, y: 48, width: 320, height: 24)
        let tokenField = NSTextField(string: UserDefaults.standard.string(forKey: "cfApiToken") ?? "")
        tokenField.placeholderString = "Cloudflare API Token (or Global API Key cfk_...)"
        tokenField.frame = NSRect(x: 0, y: 24, width: 320, height: 24)
        let emailField = NSTextField(string: UserDefaults.standard.string(forKey: "cfEmail") ?? "wael.bousfira@gmail.com")
        emailField.placeholderString = "Cloudflare Email (only for Global API Key)"
        emailField.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        container.addSubview(domainField)
        container.addSubview(tokenField)
        container.addSubview(emailField)
        alert.accessoryView = container
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let domain = domainField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = emailField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !domain.isEmpty, !token.isEmpty else { return }
        UserDefaults.standard.set(domain, forKey: "tunnelDomain")
        UserDefaults.standard.set(token, forKey: "cfApiToken")
        if !email.isEmpty { UserDefaults.standard.set(email, forKey: "cfEmail") }
        let baseURL = UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656"
        guard let url = URL(string: "\(baseURL)/tunnel/setup") else { return }
        var req = EliaAuth.authorize(url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Auto-detect Global API Key (cfk_ or 37 hex) vs Bearer token
        let isGlobal = token.hasPrefix("cfk_") || token.count == 37
        if isGlobal && !email.isEmpty {
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["domain": domain, "global_key": token, "email": email])
        } else {
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["domain": domain, "api_token": token])
        }
        URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    let err = NSAlert()
                    err.messageText = "Tunnel Setup Failed"
                    err.informativeText = "Could not reach the server: \(error.localizedDescription)"
                    err.runModal()
                    return
                }
                var status: String?
                var message: String?
                if let data,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    status = obj["status"] as? String
                    message = (obj["message"] as? String)
                        ?? (obj["detail"] as? String)
                        ?? (obj["last_error"] as? String)
                }
                if status == "error" {
                    let err = NSAlert()
                    err.messageText = "Tunnel Setup Failed"
                    err.informativeText = message ?? "The server reported an error while starting tunnel setup."
                    err.runModal()
                    return
                }
                let controller = TunnelProgressPanelController(domain: domain)
                controller.onClose = { [weak self] in self?.tunnelProgressController = nil }
                controller.show()
                self.tunnelProgressController = controller
            }
        }.resume()
    }

    // MARK: - Existing Colima Methods

    private func addManualRunSubworkerItem(to menu: NSMenu) {
        menu.addItem(NSMenuItem.separator())

        let submenu = NSMenu()
        submenu.autoenablesItems = false

        if subworkerManager.isLoading {
            submenu.addItem(loadingMenuItem(text: "Loading subworkers…"))
        } else if let statusError = subworkerManager.statusError {
            submenu.addItem(errorMenuItem(text: "Error: \(statusError)"))
        } else if subworkerManager.subworkers.isEmpty {
            submenu.addItem(disabledItem("No subworkers"))
        } else {
            for sw in subworkerManager.subworkers {
                let item = NSMenuItem(title: "", action: #selector(triggerSubworker(_:)), keyEquivalent: "")
                item.attributedTitle = emojiAwareTitle("⚡ \(sw.name)", color: .labelColor)
                item.target = self
                item.representedObject = sw.name
                submenu.addItem(item)
            }
        }

        let manualItem = NSMenuItem(title: "Manual Run Subworker", action: nil, keyEquivalent: "")
        manualItem.submenu = submenu
        menu.addItem(manualItem)
    }

    private func loadingMenuItem(text: String) -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let spinner = NSProgressIndicator(frame: NSRect(x: 10, y: 4, width: 16, height: 16))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        container.addSubview(spinner)
        let label = NSTextField(labelWithString: text)
        label.frame = NSRect(x: 34, y: 2, width: 180, height: 20)
        label.font = NSFont.menuFont(ofSize: 0)
        label.textColor = .secondaryLabelColor
        label.drawsBackground = false
        label.isBezeled = false
        container.addSubview(label)
        item.view = container
        return item
    }

    private func errorMenuItem(text: String, limit: Int = 64) -> NSMenuItem {
        let item = NSMenuItem(title: truncatedMenuText(text, limit: limit), action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.toolTip = text
        return item
    }

    private func truncatedMenuText(_ text: String, limit: Int = 64) -> String {
        let singleLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    @objc private func copyErrorText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func disabledItem(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    private func addInstanceItems(to menu: NSMenu) {
        if colimaManager.instances.isEmpty {
            let noInstancesItem = NSMenuItem(title: "No instances found", action: nil, keyEquivalent: "")
            noInstancesItem.isEnabled = false
            menu.addItem(noInstancesItem)
        } else {
            // Add each instance
            for (index, instance) in colimaManager.instances.enumerated() {
                let instanceMenu = NSMenu()
                instanceMenu.autoenablesItems = false

                // Info items
                let statusInfo = NSMenuItem(title: "Status: \(instance.status.rawValue)", action: nil, keyEquivalent: "")
                statusInfo.isEnabled = false
                instanceMenu.addItem(statusInfo)

                let archInfo = NSMenuItem(title: "Arch: \(instance.arch)", action: nil, keyEquivalent: "")
                archInfo.isEnabled = false
                instanceMenu.addItem(archInfo)

                let cpuInfo = NSMenuItem(title: "CPUs: \(instance.cpus)", action: nil, keyEquivalent: "")
                cpuInfo.isEnabled = false
                instanceMenu.addItem(cpuInfo)

                let memInfo = NSMenuItem(title: "Memory: \(instance.memoryFormatted)", action: nil, keyEquivalent: "")
                memInfo.isEnabled = false
                instanceMenu.addItem(memInfo)

                let diskInfo = NSMenuItem(title: "Disk: \(instance.diskFormatted)", action: nil, keyEquivalent: "")
                diskInfo.isEnabled = false
                instanceMenu.addItem(diskInfo)

                instanceMenu.addItem(NSMenuItem.separator())

                // Start/Stop actions. Labelled with what they act on: the Rust server block
                // lives in this same submenu, so a bare "Start" gave two identical
                // buttons and no way to tell which one starts what.
                if instance.status.isStopped {
                    let startItem = NSMenuItem(title: "▶ Start Colima", action: #selector(startInstance(_:)), keyEquivalent: "")
                    startItem.target = self
                    startItem.representedObject = instance.name
                    instanceMenu.addItem(startItem)
                } else if instance.status.isRunning {
                    let stopItem = NSMenuItem(title: "■ Stop Colima", action: #selector(stopInstance(_:)), keyEquivalent: "")
                    stopItem.target = self
                    stopItem.representedObject = instance.name
                    instanceMenu.addItem(stopItem)

                    let restartItem = NSMenuItem(title: "↻ Restart Colima", action: #selector(restartInstance(_:)), keyEquivalent: "")
                    restartItem.target = self
                    restartItem.representedObject = instance.name
                    instanceMenu.addItem(restartItem)

                    let shellItem = NSMenuItem(title: "🖥 Open Colima Shell", action: #selector(sshInstance(_:)), keyEquivalent: "")
                    shellItem.target = self
                    shellItem.representedObject = instance.name
                    instanceMenu.addItem(shellItem)
                } else {
                    let transitionItem = NSMenuItem(title: instance.status.rawValue, action: nil, keyEquivalent: "")
                    transitionItem.isEnabled = false
                    instanceMenu.addItem(transitionItem)
                }

                instanceMenu.addItem(NSMenuItem.separator())
                let deleteItem = NSMenuItem(title: "🗑 Delete Colima…", action: #selector(deleteInstance(_:)), keyEquivalent: "")
                deleteItem.target = self
                deleteItem.representedObject = instance.name
                deleteItem.isEnabled = !instance.status.isTransitioning
                instanceMenu.addItem(deleteItem)

                if index == 0 {
                    instanceMenu.addItem(NSMenuItem.separator())
                    addOpenCodeServerItems(to: instanceMenu)
                    instanceMenu.addItem(NSMenuItem.separator())
                    let cleanupItem = NSMenuItem(title: "", action: #selector(cleanRamAndIdle(_:)), keyEquivalent: "")
                    cleanupItem.attributedTitle = emojiAwareTitle("🧹 Clean RAM + Idle Cleaner", color: .labelColor)
                    cleanupItem.target = self
                    instanceMenu.addItem(cleanupItem)
                }

                let headerTitle: String
                if instance.name == "default" && instance.status.isRunning {
                    let serverHealthy = subworkerManager.serverHealth?.healthStatus == "healthy"
                    let rustHealthy = opencodeServerManager.isHealthy
                    headerTitle = (serverHealthy || rustHealthy)
                        ? "✅ ELIA SYSTEM IS WORKING"
                        : "⚠️ Docker Running — Server Down"
                } else if instance.name == "default" {
                    headerTitle = "○ Docker Engine"
                } else {
                    let statusIcon = instance.status.isRunning ? "●" : "○"
                    headerTitle = "\(statusIcon) \(instance.name)"
                }
                let instanceItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
                instanceItem.submenu = instanceMenu
                menu.addItem(instanceItem)
            }
        }
    }

    /// OpenCode Rust server block: the native replacement for the Docker-backed
    /// one. It is a plain process, so everything here is start/stop/status rather
    /// than instance management.
    private func addOpenCodeServerItems(to menu: NSMenu) {
        let manager = opencodeServerManager!

        let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        header.attributedTitle = emojiAwareTitle("🦀 OpenCode Rust Server", color: .labelColor)
        header.isEnabled = false
        menu.addItem(header)

        let statusInfo = NSMenuItem(title: "  Status: \(manager.status.label)", action: nil, keyEquivalent: "")
        statusInfo.isEnabled = false
        menu.addItem(statusInfo)

        let portInfo = NSMenuItem(title: "  Port: \(manager.port)", action: nil, keyEquivalent: "")
        portInfo.isEnabled = false
        menu.addItem(portInfo)

        let healthText: String
        if manager.isHealthy {
            healthText = "  Health: ✅ healthy\(manager.version.map { " (v\($0))" } ?? "")"
        } else if manager.status == .unhealthy {
            healthText = "  Health: ⚠️ not responding"
        } else {
            healthText = "  Health: —"
        }
        let healthInfo = NSMenuItem(title: healthText, action: nil, keyEquivalent: "")
        healthInfo.isEnabled = false
        menu.addItem(healthInfo)

        menu.addItem(NSMenuItem.separator())

        if manager.isBusy {
            let busy = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            // Elapsed time, so a slow start reads as progress rather than a hang.
            let elapsed = manager.startElapsed
            let seconds = elapsed < 10 ? String(format: "%.1fs", elapsed) : "\(Int(elapsed))s"
            busy.attributedTitle = emojiAwareTitle(
                "  ⏳ \(manager.status.label) \(seconds) — cancel with Stop",
                color: .secondaryLabelColor
            )
            busy.isEnabled = false
            menu.addItem(busy)
        } else if manager.status == .missingBinary {
            let missing = NSMenuItem(title: "  Not built — run ./install.sh", action: nil, keyEquivalent: "")
            missing.isEnabled = false
            menu.addItem(missing)
        } else {
            let startItem = NSMenuItem(title: "  ▶ Start Rust Server", action: #selector(startOpenCodeServer(_:)), keyEquivalent: "")
            startItem.target = self
            startItem.isEnabled = !manager.isHealthy
            menu.addItem(startItem)

            let stopItem = NSMenuItem(title: "  ■ Stop Rust Server", action: #selector(stopOpenCodeServer(_:)), keyEquivalent: "")
            stopItem.target = self
            stopItem.isEnabled = manager.isHealthy || manager.status == .unhealthy
            menu.addItem(stopItem)
        }

        // Duplicates are the failure mode worth surfacing: a second server binds
        // another port and the two silently fight over the session database.
        if !manager.otherServers.isEmpty {
            menu.addItem(NSMenuItem.separator())
            let dupHeader = NSMenuItem(title: "  ⚠️ Other servers detected (\(manager.otherServers.count))", action: nil, keyEquivalent: "")
            dupHeader.isEnabled = false
            menu.addItem(dupHeader)

            for server in manager.otherServers {
                let detail = NSMenuItem(title: "    pid \(server.pid) — \(server.displayPort)", action: nil, keyEquivalent: "")
                detail.isEnabled = false
                detail.toolTip = server.command
                menu.addItem(detail)
            }

            let killAll = NSMenuItem(title: "  🧹 Kill All Rust Servers", action: #selector(killAllOpenCodeServers(_:)), keyEquivalent: "")
            killAll.target = self
            menu.addItem(killAll)
        }

        if let error = manager.actionError, !error.isEmpty {
            menu.addItem(NSMenuItem.separator())
            let errorItem = NSMenuItem(title: "  ⚠ \(truncatedMenuText(error))", action: nil, keyEquivalent: "")
            errorItem.isEnabled = false
            errorItem.toolTip = error
            menu.addItem(errorItem)
        }
    }

    @objc private func startOpenCodeServer(_ sender: NSMenuItem) {
        showTopbarToast(emoji: "🦀", message: "Starting Rust Server…", spinning: true)
        opencodeServerManager.start()
    }

    @objc private func stopOpenCodeServer(_ sender: NSMenuItem) {
        showTopbarToast(emoji: "🦀", message: "Stopping Rust Server…", spinning: true)
        opencodeServerManager.stop()
    }

    @objc private func killAllOpenCodeServers(_ sender: NSMenuItem) {
        let servers = opencodeServerManager.otherServers
        guard !servers.isEmpty else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Kill \(servers.count) opencode server\(servers.count == 1 ? "" : "s")?"
        alert.informativeText = servers
            .map { "pid \($0.pid) — \($0.displayPort)" }
            .joined(separator: "\n")
            + "\n\nAny run in progress on those servers is lost."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Kill All")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            opencodeServerManager.stopAllDetected()
        }
    }

    @objc private func startInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }
        colimaManager.start(profile: profile)
    }

    @objc private func stopInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }
        colimaManager.stop(profile: profile)
    }

    @objc private func restartInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }
        colimaManager.restart(profile: profile)
    }

    @objc private func deleteInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Delete \"\(profile)\"?"
        alert.informativeText = "This permanently deletes the instance and all its data. This cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            colimaManager.delete(profile: profile)
        }
    }

    @objc private func sshInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }
        openShell(profile: profile)
    }

    /// Open the user's Terminal and run `colima ssh` for the profile.
    private func openShell(profile: String) {
        let command = "\(colimaManager.executablePath) ssh -p '\(profile)'"
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let source = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """

        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error = error {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Could not open a shell for \"\(profile)\""
            alert.informativeText = error[NSAppleScript.errorMessage] as? String
                ?? "Terminal could not be controlled. Grant automation access in System Settings › Privacy & Security › Automation."
            alert.runModal()
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Could not update Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        setupMenu()
    }

    @objc private func refreshStatus() {
        colimaManager.refreshInstances()
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - Lazy Model Menu Population

// Clears the viewer toggle when the user dismisses the popover by clicking
// away (.semitransient auto-close bypasses our code). Without this the stuck
// name makes every later dot-click early-return — both viewers go dead.
extension AppDelegate: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover else { return }
        if popover === subworkerLogPopover {
            subworkerLogPopoverView?.releaseResources(); subworkerLogPopoverView = nil
            popover.contentViewController = nil
            subworkerLogPopoverName = nil
        }
        if popover === logPopover {
            logPopoverView?.releaseResources(); logPopoverView = nil
            popover.contentViewController = nil
        }
        retireNotchLogAnchorIfIdle()
        updateNapAssertion()
    }
}

extension AppDelegate: NSMenuDelegate {    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let identifier = menu.identifier?.rawValue else { return }
        if identifier == Self.servicesMenuID {
            openServicesMenu = menu
            populateServicesMenu(menu)
            return
        }
        openModelMenu = menu
        openModelAgent = identifier
        populateModelMenu(menu, agentName: identifier)
    }

    private func populateModelMenu(_ menu: NSMenu, agentName: String) {
        menu.removeAllItems()

        // Services first: every API-key service sits at the top so a key can be set
        // without leaving the model menu.
        if subworkerManager.providers.isEmpty { subworkerManager.fetchProviders() }
        menu.addItem(makeServicesSubmenuItem())
        menu.addItem(NSMenuItem.separator())

        // Local model sits above the hosted roster on purpose: it is the only
        // entry that works without the bridge catalog, so it must stay listed
        // even while the roster is still loading.
        let localItem = NSMenuItem(title: "", action: #selector(openLocalModelEditor(_:)), keyEquivalent: "")
        localItem.attributedTitle = emojiAwareTitle("🖥️ Local model (custom base URL)…", color: .labelColor)
        localItem.target = self
        localItem.representedObject = agentName
        menu.addItem(localItem)

        // Devin chooser: same always-present rule — it does not depend on the
        // bridge roster either. The title carries the saved model when set.
        let devinTitle: String
        if let savedModel = UserDefaults.standard.string(forKey: "devin.model"),
           !savedModel.isEmpty {
            let savedAccount = UserDefaults.standard.string(forKey: "devin.account") ?? ""
            let local = savedAccount.split(separator: "@").first.map(String.init) ?? savedAccount
            devinTitle = "🧠 Devin CLI — \(local) · \(savedModel)…"
        } else {
            devinTitle = "🧠 Devin CLI — account & model…"
        }
        let devinItem = NSMenuItem(title: "", action: #selector(openDevinChooser(_:)), keyEquivalent: "")
        devinItem.attributedTitle = emojiAwareTitle(devinTitle, color: .labelColor)
        devinItem.target = self
        devinItem.representedObject = agentName
        menu.addItem(devinItem)
        menu.addItem(NSMenuItem.separator())

        let models = subworkerManager.availableModels
        guard !models.isEmpty else {
            // Kick a refresh so the next hover shows the catalog.
            subworkerManager.fetchModels()
            let item = NSMenuItem(title: "Loading models…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            return
        }
        // Self-heal: a roster cached while the engine was restarting (Zen-only) is
        // refreshed on the next open instead of staying stale.
        subworkerManager.refreshModelsIfStale()

        let currentModel = subworkerManager.currentModel(for: agentName)
        let currentVariant = subworkerManager.currentVariant(for: agentName)

        let groups = ProviderGrouping.ordered(models.map {
            ModelRow(id: $0.id, name: $0.name, provider: $0.provider)
        })
        for (index, group) in groups.enumerated() {
            // A disabled item, not a separator: a titled NSMenuItem.separator() renders
            // as a blank line on macOS, which made the groups look like one flat list.
            let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            header.attributedTitle = emojiAwareTitle("▸ \(group.provider)  (\(group.rows.count))",
                                                     color: .secondaryLabelColor)
            header.isEnabled = false
            menu.addItem(header)
            for m in group.rows {
                guard let model = models.first(where: { $0.id == m.id }) else { continue }
                menu.addItem(makeModelItem(model, agentName: agentName,
                                          currentModel: currentModel, currentVariant: currentVariant))
            }
            if index < groups.count - 1 { menu.addItem(NSMenuItem.separator()) }
        }
    }

    private func makeModelItem(_ m: ModelOption, agentName: String,
                               currentModel: String?, currentVariant: String) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let star = m.provider == "opencode" ? "⭐ " : ""
        // Plan §2.1: NEW badge for fresh roster ids; deprecated ids stay
        // listed one cycle, greyed + struck through. Old servers omit
        // both flags (default false) → titles render exactly as before.
        item.attributedTitle = emojiAwareTitle("\(star)\(m.name)  (\(m.provider))", color: .labelColor)
        if m.isDeprecated, let base = item.attributedTitle {
            let struck = NSMutableAttributedString(attributedString: base)
            struck.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: NSRange(location: 0, length: struck.length))
            item.attributedTitle = struck
        }
        item.state = m.id == currentModel ? .on : .off
        item.target = self
        item.representedObject = ["name": agentName, "model": m.id]

        if m.variants.isEmpty {
            item.action = #selector(setSubworkerModel(_:))
        } else {
            // Thinking levels — selection happens in the nested menu.
            let thinkMenu = NSMenu()
            thinkMenu.autoenablesItems = false

            let noneItem = NSMenuItem(title: "no extra thinking", action: #selector(setSubworkerModel(_:)), keyEquivalent: "")
            noneItem.state = (m.id == currentModel && currentVariant.isEmpty) ? .on : .off
            noneItem.target = self
            noneItem.representedObject = ["name": agentName, "model": m.id, "variant": ""]
            thinkMenu.addItem(noneItem)

            for v in m.variants {
                let vi = NSMenuItem(title: "thinking: \(v)", action: #selector(setSubworkerModel(_:)), keyEquivalent: "")
                vi.state = (m.id == currentModel && currentVariant == v) ? .on : .off
                vi.target = self
                vi.representedObject = ["name": agentName, "model": m.id, "variant": v]
                thinkMenu.addItem(vi)
            }

            item.submenu = thinkMenu
        }
        return item
    }

    // MARK: - Services & API keys submenu

    /// The Services entry, built fresh each time so the count is current. Used at the
    /// top of the main dropdown and at the top of every agent's model submenu.
    private func makeServicesSubmenuItem() -> NSMenuItem {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.delegate = self
        submenu.identifier = NSUserInterfaceItemIdentifier(Self.servicesMenuID)
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let count = subworkerManager.providers.count
        let suffix = count > 0 ? " (\(count))" : ""
        item.attributedTitle = emojiAwareTitle("🔑 Services & API keys\(suffix)…", color: .labelColor)
        item.submenu = submenu
        return item
    }

    private func addServicesSubmenu(to menu: NSMenu) {
        menu.addItem(makeServicesSubmenuItem())
    }

    private func populateServicesMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let services = subworkerManager.providers
        guard !services.isEmpty else {
            subworkerManager.fetchProviders()
            let loading = NSMenuItem(title: "Loading services…", action: nil, keyEquivalent: "")
            loading.isEnabled = false
            menu.addItem(loading)
            return
        }

        let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        header.attributedTitle = emojiAwareTitle("Services — multiple API keys per provider", color: .secondaryLabelColor)
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        // Keyed services first, then connected, then the rest (catalogue order otherwise).
        let ordered = services.sorted { a, b in
            if a.hasKey != b.hasKey { return a.hasKey }
            if a.connected != b.connected { return a.connected }
            return a.id < b.id
        }
        for service in ordered {
            menu.addItem(makeServiceItem(service))
        }
    }

    private func makeServiceItem(_ s: ServiceInfo) -> NSMenuItem {
        let count = s.keys.count
        let badge = count == 0 ? "no key" : "\(count) key\(count == 1 ? "" : "s")"
        let modelsSuffix = s.modelsCount > 0 ? " · \(s.modelsCount) models" : ""
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.attributedTitle = emojiAwareTitle("\(s.hasKey ? "✓" : "—") \(s.name)  [\(badge)\(modelsSuffix)]",
                                               color: s.hasKey ? .labelColor : .secondaryLabelColor)

        let sub = NSMenu()
        sub.autoenablesItems = false

        let addItem = NSMenuItem(title: "", action: #selector(addServiceKey(_:)), keyEquivalent: "")
        addItem.attributedTitle = emojiAwareTitle("➕ Add API key…", color: .labelColor)
        addItem.target = self
        addItem.representedObject = s.id
        sub.addItem(addItem)

        if !s.keys.isEmpty {
            sub.addItem(NSMenuItem.separator())
            for key in s.keys {
                let keyItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                let label = key.label.isEmpty ? key.mask : "\(key.label) \(key.mask)"
                keyItem.attributedTitle = emojiAwareTitle("\(key.active ? "●" : "○") \(label)",
                                                          color: key.active ? .labelColor : .secondaryLabelColor)
                let keySub = NSMenu()
                keySub.autoenablesItems = false
                if !key.active {
                    let useItem = NSMenuItem(title: "", action: #selector(activateServiceKey(_:)), keyEquivalent: "")
                    useItem.attributedTitle = emojiAwareTitle("✅ Use this key", color: .labelColor)
                    useItem.target = self
                    useItem.representedObject = ["service": s.id, "hash": key.hash]
                    keySub.addItem(useItem)
                }
                let delItem = NSMenuItem(title: "", action: #selector(deleteServiceKey(_:)), keyEquivalent: "")
                delItem.attributedTitle = emojiAwareTitle("➖ Remove this key", color: .systemRed)
                delItem.target = self
                delItem.representedObject = ["service": s.id, "hash": key.hash]
                keySub.addItem(delItem)
                keyItem.submenu = keySub
                sub.addItem(keyItem)
            }
            sub.addItem(NSMenuItem.separator())
            let clearItem = NSMenuItem(title: "", action: #selector(clearServiceKeys(_:)), keyEquivalent: "")
            clearItem.attributedTitle = emojiAwareTitle("➖ Remove all keys", color: .systemRed)
            clearItem.target = self
            clearItem.representedObject = s.id
            sub.addItem(clearItem)
        }
        item.submenu = sub
        return item
    }

    @objc private func addServiceKey(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        promptForAPIKey(serviceID: id)
    }

    @objc private func activateServiceKey(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let id = info["service"], let hash = info["hash"] else { return }
        subworkerManager.activateProviderKey(id, hash: hash)
    }

    @objc private func deleteServiceKey(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let id = info["service"], let hash = info["hash"] else { return }
        subworkerManager.deleteProviderKey(id, hash: hash)
    }

    @objc private func clearServiceKeys(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        subworkerManager.clearProviderKeys(id)
    }

    /// Prompt for one API key. The value goes straight to the bridge; the app never
    /// stores it. Add several keys on the same service — the active one is mirrored
    /// into the engine config.
    private func promptForAPIKey(serviceID: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "API key for \(serviceID)"
        alert.informativeText = "Stored in config-home/api-keys.json (0600, bridge side). "
            + "Add several keys on the same service; the active one is mirrored into the engine."

        // An NSAlert sizes itself to its accessoryView's frame. A plain container with
        // explicit subview frames gives the fields a real width; an NSStackView whose
        // arranged subviews carry no constraints collapsed them to a few points wide.
        let width: CGFloat = 560
        let fieldHeight: CGFloat = 26
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: fieldHeight * 2 + 8))

        let keyField = NSSecureTextField(frame: NSRect(x: 0, y: fieldHeight + 8, width: width, height: fieldHeight))
        keyField.placeholderString = "paste the API key"
        keyField.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        keyField.cell?.wraps = false
        keyField.cell?.isScrollable = true

        let labelField = NSTextField(frame: NSRect(x: 0, y: 0, width: width, height: fieldHeight))
        labelField.placeholderString = "label (optional)"
        labelField.cell?.wraps = false
        labelField.cell?.isScrollable = true

        container.addSubview(keyField)
        container.addSubview(labelField)
        alert.accessoryView = container
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let label = labelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        subworkerManager.addProviderKey(serviceID, key: key, label: label)
    }
}

final class TunnelProgressPanelController: NSObject, NSWindowDelegate {
    private struct StepDefinition {
        let key: String
        let title: String
    }

    private enum StepVisual {
        case pending
        case active
        case completed
        case error
    }

    private static let steps: [StepDefinition] = [
        StepDefinition(key: "verifying_token", title: "Verifying API token"),
        StepDefinition(key: "checking_zone", title: "Checking the domain zone"),
        StepDefinition(key: "creating_tunnel", title: "Creating the tunnel"),
        StepDefinition(key: "routing_dns", title: "Routing DNS"),
        StepDefinition(key: "starting_cloudflared", title: "Starting the connector"),
        StepDefinition(key: "verifying_public", title: "Verifying public access"),
    ]

    var onClose: (() -> Void)?

    private let domain: String
    private var panel: NSPanel?
    private var pollTimer: Timer?
    private let pollSession = URLSession(configuration: .ephemeral)
    private var lastActiveStepIndex: Int?
    private var consecutiveFailures = 0

    private var headlineLabel: NSTextField!
    private var bannerLabel: NSTextField!
    private var noteLabel: NSTextField!
    private var retryButton: NSButton!
    private var indicatorContainers: [NSView] = []
    private var rowLabels: [NSTextField] = []

    init(domain: String) {
        self.domain = domain
        super.init()
    }

    func show() {
        guard panel == nil else { return }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "Cloudflare Tunnel Setup"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let content = buildContentView()
        panel.contentView = content
        let fitting = content.fittingSize
        panel.setContentSize(NSSize(width: max(420, fitting.width), height: fitting.height))
        panel.center()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        render(states: Array(repeating: .pending, count: Self.steps.count),
               headline: "Setting up Cloudflare Tunnel…",
               errorText: nil,
               terminal: false)
        startPolling()
    }

    private func buildContentView() -> NSView {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))

        headlineLabel = NSTextField(labelWithString: "Setting up Cloudflare Tunnel…")
        headlineLabel.font = .boldSystemFont(ofSize: 14)
        headlineLabel.alignment = .center
        headlineLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let rowsStack = NSStackView(views: [])
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 8

        for step in Self.steps {
            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            container.widthAnchor.constraint(equalToConstant: 22).isActive = true
            container.heightAnchor.constraint(equalToConstant: 22).isActive = true

            let label = NSTextField(labelWithString: step.title)
            label.font = .systemFont(ofSize: 13)

            let row = NSStackView(views: [container, label])
            row.orientation = .horizontal
            row.spacing = 10
            row.alignment = .centerY

            indicatorContainers.append(container)
            rowLabels.append(label)
            rowsStack.addArrangedSubview(row)
        }

        bannerLabel = NSTextField(wrappingLabelWithString: "")
        bannerLabel.font = .systemFont(ofSize: 12)
        bannerLabel.textColor = .systemRed
        bannerLabel.maximumNumberOfLines = 0
        bannerLabel.alphaValue = 0
        bannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bannerLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bannerLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380).isActive = true

        noteLabel = NSTextField(labelWithString: "")
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = .secondaryLabelColor

        retryButton = NSButton(title: "Retry", target: self, action: #selector(retryClicked))
        retryButton.bezelStyle = .rounded
        retryButton.isHidden = true
        let closeButton = NSButton(title: "Close", target: self, action: #selector(closeClicked))
        closeButton.bezelStyle = .rounded
        closeButton.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, retryButton, closeButton])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 8
        buttonsRow.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let outer = NSStackView(views: [headlineLabel, rowsStack, bannerLabel, noteLabel, buttonsRow])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 12
        outer.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        outer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: content.topAnchor),
            outer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            outer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        return content
    }

    private func startPolling() {
        stopPolling()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.pollOnce()
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        pollOnce()
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func pollOnce() {
        let baseURL = UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656"
        guard let url = URL(string: "\(baseURL)/tunnel/status") else { return }
        let request = EliaAuth.authorize(url)
        pollSession.dataTask(with: request) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.consecutiveFailures += 1
                    self.noteLabel.stringValue = "Waiting for server… (\(self.consecutiveFailures))"
                    return
                }
                self.apply(statusJSON: obj)
            }
        }.resume()
    }

    private func apply(statusJSON obj: [String: Any]) {
        consecutiveFailures = 0
        noteLabel.stringValue = ""
        let step = obj["step"] as? String ?? "idle"

        if step == "done" {
            stopPolling()
            let liveDomain = (obj["domain"] as? String) ?? domain
            render(states: Array(repeating: .completed, count: Self.steps.count),
                   headline: "Tunnel is live — https://\(liveDomain)",
                   errorText: nil,
                   terminal: true)
            return
        }

        if step == "error" {
            stopPolling()
            let message = obj["last_error"] as? String ?? "The tunnel setup failed."
            render(states: statesThroughFailure(at: failureIndex()),
                   headline: "Tunnel Setup Failed",
                   errorText: message,
                   terminal: true)
            return
        }

        if let index = Self.steps.firstIndex(where: { $0.key == step }) {
            lastActiveStepIndex = index
            var states = Array(repeating: StepVisual.pending, count: Self.steps.count)
            for i in 0..<Self.steps.count {
                states[i] = i < index ? .completed : (i == index ? .active : .pending)
            }
            render(states: states,
                   headline: "Setting up Cloudflare Tunnel…",
                   errorText: nil,
                   terminal: false)
        } else {
            render(states: Array(repeating: .pending, count: Self.steps.count),
                   headline: "Setting up Cloudflare Tunnel…",
                   errorText: nil,
                   terminal: false)
        }
    }

    private func failureIndex() -> Int {
        lastActiveStepIndex ?? 0
    }

    private func statesThroughFailure(at index: Int) -> [StepVisual] {
        var states = Array(repeating: StepVisual.pending, count: Self.steps.count)
        for i in 0..<Self.steps.count {
            states[i] = i < index ? .completed : (i == index ? .error : .pending)
        }
        return states
    }

    private func render(states: [StepVisual], headline: String, errorText: String?, terminal: Bool) {
        headlineLabel.stringValue = headline
        for (index, container) in indicatorContainers.enumerated() where index < states.count {
            applyIndicator(to: container, state: states[index])
            rowLabels[index].textColor = textColor(for: states[index])
        }
        if let errorText {
            bannerLabel.stringValue = errorText
            bannerLabel.alphaValue = 1
        } else {
            bannerLabel.stringValue = ""
            bannerLabel.alphaValue = 0
        }
        retryButton.isHidden = !(terminal && errorText != nil)
    }

    private func textColor(for state: StepVisual) -> NSColor {
        switch state {
        case .pending: return .secondaryLabelColor
        case .active: return .labelColor
        case .completed: return .labelColor
        case .error: return .systemRed
        }
    }

    private func applyIndicator(to container: NSView, state: StepVisual) {
        container.subviews.forEach { $0.removeFromSuperview() }
        switch state {
        case .active:
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            spinner.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
            spinner.startAnimation(nil)
        case .pending:
            addSymbol("○", color: .secondaryLabelColor, to: container)
        case .completed:
            addSymbol("✓", color: .systemGreen, to: container)
        case .error:
            addSymbol("✗", color: .systemRed, to: container)
        }
    }

    private func addSymbol(_ symbol: String, color: NSColor, to container: NSView) {
        let label = NSTextField(labelWithString: symbol)
        label.font = .systemFont(ofSize: 13, weight: .bold)
        label.textColor = color
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
    }

    @objc private func retryClicked() {
        guard let savedDomain = UserDefaults.standard.string(forKey: "tunnelDomain"),
              let savedToken = UserDefaults.standard.string(forKey: "cfApiToken") else { return }
        lastActiveStepIndex = nil
        consecutiveFailures = 0
        render(states: Array(repeating: .pending, count: Self.steps.count),
               headline: "Setting up Cloudflare Tunnel…",
               errorText: nil,
               terminal: false)
        postSetup(domain: savedDomain, token: savedToken) { [weak self] in
            self?.startPolling()
        }
    }

    private func postSetup(domain: String, token: String, onSuccess: @escaping () -> Void) {
        let baseURL = UserDefaults.standard.string(forKey: "subworkerServerURL") ?? "http://localhost:5656"
        guard let url = URL(string: "\(baseURL)/tunnel/setup") else { return }
        var request = EliaAuth.authorize(url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let email = UserDefaults.standard.string(forKey: "cfEmail") ?? ""
        let isGlobal = token.hasPrefix("cfk_") || token.count == 37
        if isGlobal && !email.isEmpty {
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["domain": domain, "global_key": token, "email": email])
        } else {
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["domain": domain, "api_token": token])
        }
        pollSession.dataTask(with: request) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if let data,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   obj["status"] as? String == "error" {
                    self.stopPolling()
                    let message = (obj["message"] as? String)
                        ?? (obj["detail"] as? String)
                        ?? (obj["last_error"] as? String)
                        ?? "The tunnel setup failed."
                    self.render(states: self.statesThroughFailure(at: self.failureIndex()),
                                headline: "Tunnel Setup Failed",
                                errorText: message,
                                terminal: true)
                    return
                }
                onSuccess()
            }
        }.resume()
    }

    @objc private func closeClicked() {
        panel?.close()
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
        panel?.delegate = nil
        panel = nil
        onClose?()
    }
}

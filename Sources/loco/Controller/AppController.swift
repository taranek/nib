import Cocoa
import ApplicationServices
import NaturalLanguage
import Carbon.HIToolbox
import UniformTypeIdentifiers
import WebKit

// MARK: - Controller
//
// Wires everything together: watches the focused field, runs grammar checks
// through the local LLM (debounced + async), maps each flagged phrase to an
// on-screen rect, draws highlights, and drives the hover card + settings popover.

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private var window: OverlayWindow!
    private var view: OverlayView!
    private var popoverPanel: PopoverPanel!
    private var morphPanel: MorphPanel!
    private let browser = BrowserBridge()
    static let debug = ProcessInfo.processInfo.environment["LOCO_DEBUG"] != nil
    private var timer: Timer?
    private var appActivity: NSObjectProtocol?
    private var mouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var mouseUpMonitor: Any?
    private var mouseDownMonitor: Any?
    /// When the user last clicked in another app — perf diagnosis for how long
    /// an outside click takes to begin closing the card.
    private var lastOutsideMouseDown: Date?
    /// True while the focused field's window is mid-drag/resize — overlays stay
    /// hidden until it ends so they don't blink at stale positions.
    private var awaitingWindowSettle = false

    // Menu bar presence + the settings popover it opens.
    private var statusItem: NSStatusItem?
    private var settingsPopover: SettingsPopover?
    // Last Accessibility-trust value pushed to settings, so we re-push live when
    // the user grants/revokes it while the panel is open.
    private var lastSettingsTrusted: Bool?
    private var enabled = true
    // Default target language for the Translate tab (persisted).
    private var targetLanguage = UserDefaults.standard.string(forKey: "targetLanguage") ?? "English"
    /// Show the per-change rule explainers under grammar fixes (Settings toggle).
    private var explainFixes = UserDefaults.standard.object(forKey: "explainFixes") as? Bool ?? true
    /// The ⌘⌘ reminder beside the field. The shortcut works either way.
    private var showAcceptHint = UserDefaults.standard.object(forKey: "showAcceptHint") as? Bool ?? true
    private lazy var hintDismiss = HintDismissPanel { [weak self] in
        guard let self else { return }
        Log.info(.action, "accept hint turned off")
        self.setShowAcceptHint(false)
    }
    /// Apps the user has switched Nib off for: bundle ID → display name.
    private var blockedApps: [String: String] =
        UserDefaults.standard.dictionary(forKey: "blockedApps") as? [String: String] ?? [:]
    /// Last app that wasn't us — what the status-item menu offers to block, since
    /// opening that menu can make us frontmost.
    private var lastActiveApp: (id: String, name: String)?

    // The field + flagged words the UI currently targets.
    private var activeElement: AXUIElement?
    private var activeBrowserAppName: String?
    private var flagged: [FlaggedWord] = []

    // The word whose card is open, and the word the cursor is currently over.
    private var activeWord: FlaggedWord?
    private var hoveredID: String?
    private var hideHoverTimer: Timer?
    // Auto-close a popover the user opened but never moved onto.
    private var autoDismissTimer: Timer?
    private let autoDismissDelay: TimeInterval = 1.5

    // Rephrase: a pill near the current selection; hover it for a proposal.
    private enum PopoverMode { case none, grammar, rephrase }
    private var popoverMode: PopoverMode = .none {
        didSet { if popoverMode != oldValue { refreshPillState(); updateAcceptHotKey() } }
    }
    private var pillRect: CGRect?
    private var pillDwell: Timer?                // hover-to-open delay
    /// Last believable pill anchor, kept per focused element (see below).
    private var lastAnchor: (element: AXUIElement, rect: CGRect)?
    private var retriedAnchor = false            // one retry per failed anchor
    /// When the user last typed. The pill waits for a pause: a marker that
    /// appears and hops line to line mid-sentence is a distraction, and every
    /// move of it costs an AX geometry round-trip.
    /// `AX.isInWebArea` walks ancestors with two AX round-trips per level, and
    /// the answer can't change without the focus changing — so it's asked once
    /// per element rather than twice per tick.
    private var cachedWebArea: (element: AXUIElement, isWeb: Bool)?
    /// The modelled text layout for the field we're on, kept while its text is
    /// unchanged (see modelledRects).
    private var modelledLayout: (element: AXUIElement, text: String, parts: [ModelledParagraph])?
    /// One paragraph of a modelled field: its UTF-16 offset in the full text,
    /// its own text, and the block the app laid it out in.
    private struct ModelledParagraph {
        let offset: Int
        let text: String
        let block: CGRect
        let font: NSFont
    }
    /// A grammar check is actually running — the only time the pill animates.
    private var isChecking = false {
        didSet { if isChecking != oldValue { refreshPillState() } }
    }
    private var signalSources: [DispatchSourceSignal] = []
    private var lastTypedAt = Date.distantPast
    private let typingQuiet: TimeInterval = 0.6
    /// Whether the pill currently marks a selection (vs. just the caret).
    private var pillOnSelection = false
    /// Whether the cursor is currently over the pill — tracked from the global
    /// mouse monitor to drive the hover dwell and the morph window's click-through.
    private var pillHovered = false
    /// Dev-only (LOCO_MORPH_TEST): detection is suspended so the test pill isn't
    /// cleared by the tick while its geometry is audited.
    private var morphTestActive = false
    /// Live squiggles from LanguageTool instead of the LLM (experimental).
    /// The LLM then only serves the rewrite card, started on demand.
    private let usesLanguageTool =
        ProcessInfo.processInfo.environment["LOCO_GRAMMAR_ENGINE"] == "languagetool"
    /// A background AX read burst is running — don't start another; the next
    /// poll tick after it lands will pick up any change it missed.
    private var axReadInFlight = false
    /// Same, for the selection-pill read burst.
    private var selReadInFlight = false
    /// Stale-result guards for the async observer setup: bumped per rebuild /
    /// attach, so an answer from a superseded request is dropped.
    private var observerGeneration = 0
    private var attachGeneration = 0
    /// The rephrase hotkey was pressed before the async selection read landed —
    /// open the card as soon as it does (expires after a second, so a later
    /// unrelated pill show doesn't surprise-open a card).
    private var pendingHotkeyOpen: Date?
    /// Selection freshness: bumped on every change that schedules a selection
    /// read, and recorded when a read that started after it lands. The ⌘`
    /// fast path trusts the pill's cached text only when they match — else a
    /// double-click on a new word followed by a quick ⌘` opened the card on
    /// the PREVIOUS selection.
    private var selectionChangeGen = 0
    private var selectionAppliedGen = 0
    /// When rephraseText was last captured from a live selection. Chromium's
    /// focus/selection reporting often degrades right after our card closes, so
    /// a recent capture doubles as the answer to "⌘` again".
    private var rephraseCapturedAt: Date?
    /// Where a focus-restoring click can safely land: the selection rect that
    /// was validated as inside the field at capture time. (Never the pill — it
    /// sits in the field's MARGIN, outside the text.)
    private var focusClickRect: CGRect?
    /// The last pill rect we computed — survives the pill being hidden, so a
    /// ⌘`-reopen can place the card exactly where a hover on the pill would.
    private var lastPillAnchor: CGRect?
    /// Per-app placement corrections for the field currently being worked in.
    private var activeAdapter = AppAdapter()
    /// Detection stays quiet until this instant. Set when a card starts its
    /// close animation: the AX round-trips detection makes (to whatever app
    /// just took the click) block the main thread for ~200ms, and a blocked
    /// main thread can't commit the webview's frames — the fade freezes.
    private var overlayQuietUntil = Date.distantPast

    /// Give the card's exit animation a clear main thread to render on.
    private func quietForCloseAnimation() {
        overlayQuietUntil = Date().addingTimeInterval(0.4)
    }
    /// The morph card's on-screen size (width fixed, height reported by the web)
    /// and the rect it opens beside, kept so a height change re-places it.
    private let cardWidth: CGFloat = 440
    /// The squiggle-hover grammar card is a quick "this → that" — narrower
    /// than the rewrite card.
    private let grammarCardWidth: CGFloat = 360
    /// Width of the card currently open (re-placed on height reports).
    private var openCardWidth: CGFloat = 440
    /// Squiggle hover must be deliberate: the pointer rests on the word this
    /// long before its card opens — passing over text on the way somewhere
    /// else opens nothing.
    private let grammarHoverDwell: TimeInterval = 0.35
    private var grammarDwell: Timer?
    private var grammarDwellID: String?
    /// The sentence whose squiggle was just clicked: a click means "I'm
    /// editing here" — no hover card for it until the pointer leaves it.
    private var grammarSuppressedID: String?
    private var lastCardHeight: CGFloat = 280
    private var cardAvoidRect: CGRect = .zero
    /// The field the selection lives in (Cocoa coords), so a card flipped
    /// above a short field (a chat composer) clears the whole box, not just
    /// the text line — otherwise it hangs over the composer's top edge.
    private var rephraseFieldBox: CGRect?
    private var rephraseText: String?            // selection text the pill acts on
    private var rephraseAppName: String?
    private var rephraseElement: AXUIElement?
    private var rephraseRange: NSRange?          // native write-back range
    private var selectionDebounce: Timer?
    private var rephraseHotKey: GlobalHotKey?     // global shortcut → rephrase
    // Exists only while a fix card is open, so Tab keeps its normal meaning in
    // every app the rest of the time.
    private var acceptHotKey: GlobalHotKey?
    private var acceptAllTap: CommandDoubleTap?   // ⌘⌘ → accept every fix
    private var recordingHotKey = false
    private var e2eDriver: E2EDriver?             // dev-only control port (LOCO_E2E_PORT)

    // Onboarding sandbox: while true, the selection pill + ⌘` card deliberately
    // target our own onboarding textarea (they normally ignore our own windows),
    // letting the user try the real card without leaving the flow.
    private var sandboxActive = false

    // In-flight catalog-model download (one at a time).
    private var modelDownload: URLSessionDownloadTask?
    private var modelDownloadProgress: NSKeyValueObservation?

    // Per-task model routing: each task can be pinned to a downloaded catalog
    // model (UserDefaults "taskModel.<task>" = catalog id; absent = the default
    // model). Distinct pinned models get their own llama-server, spawned lazily
    // and kept warm.
    enum LLMTask: String, CaseIterable {
        case grammar, compose, translate
    }
    private var taskServers: [String: LLMServer] = [:]   // model path → server
    /// Serves the live grammar check when FastGrammar is installed and on.
    private var fastServer: LLMServer?
    /// It failed once: use the normal model until the app restarts.
    private var fastServerFailed = false
    private var checkNumber = 0
    private var nextTaskPort = 18085

    // The card opens against a target; React fetches rewrites and sends back the
    // accepted text, which we write into this target.
    private var rewriteTarget: RewriteTarget?

    private struct RewriteTarget {
        let original: String         // text the accepted result replaces
        let appName: String?         // browser app (DOM write-back) or nil (native)
        let element: AXUIElement?    // native focused element
        let range: NSRange?          // native write-back range
    }

    // Words the user dismissed (by id) — cleared whenever the text changes,
    // since edits shift occurrence indices.
    private var dismissed = Set<String>()

    // Cache so we only re-evaluate when the text/frame changes.
    private var lastSignature: String = ""
    private var lastValueHash: Int = 0
    private var lastHighlightsKey: String = ""   // skip redundant overlay redraws

    // Local LLM grammar checking.
    private let llmServer = LLMServer()
    private var llmClient: LLMClient?
    private var llmReady = false
    private var currentCorrections: [SentenceCorrection] = []
    /// Underlines for the check in progress, by sentence; nil once it is over.
    private var earlyRanges: [String: [NSRange]]?
    private var earlyRenderPending = false
    /// The field as it was when corrected words were marked green: once its text
    /// or frame differs, the marks no longer sit on the words.
    private var acceptedField: (value: Int, frame: CGRect)?
    private var acceptNumber = 0
    /// Sentences as the user accepted them. Nib wrote these, so it doesn't
    /// underline them again; editing one makes it a different sentence.
    private var acceptedSentences: Set<String> = []
    private var currentFullText: String = ""
    private var checkedValueHash: Int = 0
    private var grammarDebounce: Timer?
    private var grammarTask: Task<Void, Never>?

    // PIDs we've already force-enabled accessibility on (Chromium/Electron
    // build their AX tree lazily and only for an attached AT — we have to ask).
    private var a11yEnabledPids = Set<pid_t>()
    private var lastForcedFlip: [pid_t: Date] = [:]
    /// Apps whose own AX server is wedged (kAXErrorAPIDisabled) — warned once.
    private var axDisabledApps = Set<pid_t>()
    /// The app the user is in whose accessibility server is wedged — Nib can't
    /// see its text until it's restarted. Drives the red menu-bar badge and the
    /// "Reopen …" affordance. nil when everything's healthy.
    private var wedgedApp: (id: String, name: String)? {
        didSet {
            if wedgedApp?.id == oldValue?.id { return }
            updateStatusBadge()
            if let w = wedgedApp, let button = statusItem?.button {
                wedgeAlert.onReopen = { [weak self] in self?.reopenWedgedApp() }
                wedgeAlert.show(appName: w.name, below: button)
            } else {
                wedgeAlert.reset()
            }
        }
    }
    private lazy var wedgeAlert = WedgeAlert(url: Self.webURL())

    private let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    /// System overlays that own a text field but aren't a place we should ever
    /// check — Spotlight and its kin float over the frontmost app, so the normal
    /// app blocklist (keyed on frontmostApplication) never catches them. Matched
    /// against the pid that actually owns the focused element.
    private static let systemUIBundleIDs: Set<String> = [
        "com.apple.Spotlight",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
    ]

    private static let browserBundleIDs: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser",   // Arc
        "com.operasoftware.Opera",
        "org.mozilla.firefox",
        "com.apple.Safari",
        // Electron apps benefit from the same switch:
        "com.microsoft.VSCode",
        "com.tinyspeck.slackmacgap",
        "notion.id",
    ]

    func start() {
        Log.info(.app, "controller starting", ["accessibility": AXIsProcessTrusted()])
        TextLayout.registerBundledFonts()
        if !ensureAccessibilityPermission() {
            Log.warn(.app, "accessibility permission not granted", [
                "fix": "System Settings > Privacy & Security > Accessibility, enable this binary",
            ])
        }

        // Span every display, not just the primary one: highlight rects are in
        // global screen coords, and anything outside this window is clipped.
        let desktop = Self.desktopFrame()
        window = OverlayWindow(screenFrame: desktop)
        view = OverlayView(frame: NSRect(origin: .zero, size: desktop.size))
        window.contentView = view
        window.orderFrontRegardless()

        popoverPanel = PopoverPanel(url: Self.webURL())
        popoverPanel.onEnter = { [weak self] in self?.cancelHidePopover() }
        popoverPanel.onExit = { [weak self] in self?.scheduleHidePopover() }
        popoverPanel.onMessage = { [weak self] body in self?.handleWebMessage(body) }

        // The unified overlay surface (pill + cards, one window so the pill can
        // morph into the card). Full-desktop, transparent, click-through except
        // over the pill/card; native hover/click for the pill.
        morphPanel = MorphPanel(url: Self.webURL(), desktop: desktop)
        // Hover enter/exit is computed in handleMouseMove (the window is
        // click-through except while the cursor is over the pill, too narrow for
        // native tracking); only the click is handled natively, so it's consumed
        // rather than falling through to the field behind.
        morphPanel.onPillClick = { [weak self] in
            guard let self else { return }
            cancelPillDwell()   // a click opens right away
            if popoverMode != .rephrase { showRephrase() }
        }
        morphPanel.onMessage = { [weak self] body in self?.handleMorphMessage(body) }
        if let port = ProcessInfo.processInfo.environment["LOCO_E2E_PORT"].flatMap(UInt16.init) {
            e2eDriver = E2EDriver(
                port: port,
                state: { [weak self] in self?.e2eState() ?? [:] },
                snapshot: { [weak self] done in
                    guard let self else { return done(nil) }
                    self.morphPanel.snapshot(done)
                },
                eval: { [weak self] js, done in
                    guard let self else { return done(nil) }
                    self.morphPanel.evaluate(js, done)
                })
        }

        setupStatusItem()
        Log.debug(.app, "status item installed")


        // Pre-create the settings popover so its web UI preloads before the first
        // open (otherwise the panel shows empty on launch).
        let popover = SettingsPopover(url: Self.webURL())
        popover.onMessage = { [weak self] body in self?.handleSettingsMessage(body) }
        settingsPopover = popover

        startLLM()

        // Reclaim task servers orphaned by a crashed/killed previous session
        // (the main port reclaims itself at spawn; 18085+ would leak).
        let reap = Process()
        reap.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        reap.arguments = ["-9", "-f", "llama-server.*--port 1808[5-9]"]
        try? reap.run()

        // Idle sweep: drop task-pinned models that haven't been used in 10 min.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reapIdleTaskServers() }
        }

        // Perf HUD (right-click the menu-bar icon, or LOCO_PERF=1): live FPS/
        // stall, CPU/RAM, and per-server llama latency.
        PerfHUD.shared.serversProvider = { [weak self] in
            guard let self else { return [] }
            var servers = [(LLMPaths.modelName().map { String($0.prefix(10)) } ?? "default", llmServer.port)]
            for (path, server) in taskServers {
                servers.append((String(URL(fileURLWithPath: path).lastPathComponent.prefix(10)), server.port))
            }
            return servers
        }
        if ProcessInfo.processInfo.environment["LOCO_PERF"] != nil {
            PerfHUD.shared.show()
        }

        Log.info(.app, "running", ["webUI": Self.webURL().absoluteString])
        

        // Hover detection over the click-through overlay: a global mouse monitor
        // (fires for other apps; our accessory app is never frontmost) checks the
        // cursor against the flagged-word rects without consuming the events.
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMouseMove() }
        }
        // ...and a local one: while the morph window is interactive (pointer
        // over the pill/card) the moves are OURS, and the global monitor goes
        // quiet — leaving the window interactive after the pointer leaves the
        // card, swallowing clicks meant for the app below.
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleMouseMove() }
            return event
        }
        // Releasing the mouse ends a window drag; that's when it's safe to put the
        // squiggles and pill back at the field's settled position.
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowDragDidEnd() }
        }
        // A click in another app while a card is open dismisses it immediately.
        // Global monitors never fire for our own windows, so card and pill
        // clicks can't self-close; without this, the close waits ~150ms for the
        // AX focus notification or the mouse-out timer before the fade starts.
        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastOutsideMouseDown = Date()
                self.cancelGrammarDwell()
                let p = NSEvent.mouseLocation
                self.grammarSuppressedID = self.flagged
                    .first { $0.rect.insetBy(dx: -1, dy: -2).contains(p) }?.id
                // A click moves focus and caret, so every capture is stale from
                // this instant — without this, click-into-new-field followed by
                // a quick ⌘` fast-pathed onto the OLD field (the focus-change
                // attach that would clear these is deferred by the click quiet).
                // The captures exist for keyboard-close reopen cycles, which
                // involve no click; after a real click a fresh read works.
                self.rephraseCapturedAt = nil
                self.lastPillAnchor = nil
                self.focusClickRect = nil
                if self.popoverMode != .none { self.closePopover() }
                // Hold detection off in the click's wake regardless: the clicked
                // app is at its busiest right now, which is when our synchronous
                // AX round-trips are slowest (60-750ms main-thread stalls) — the
                // "heavy lifting" felt on every click. The app settles within
                // half a second and the same calls come back fast.
                self.overlayQuietUntil = max(self.overlayQuietUntil,
                                             Date().addingTimeInterval(0.45))
            }
        }

        rememberActiveApp(NSWorkspace.shared.frontmostApplication)
        PerfMonitor.shared.start()

        // Opt out of App Nap: an idle accessory app gets its runloop timers
        // coalesced (~340ms gaps, metronomic in the stall log), which both
        // pollutes the stall metric and makes detection wake sluggishly when
        // the user returns. An input-observing overlay needs a lively runloop.
        appActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Nib observes typing and renders overlays")

        // Dev-only geometry self-test: show a pill at a known screen point so a
        // screenshot can verify the morph surface renders exactly where the
        // logical rect says. LOCO_MORPH_TEST=1, no effect otherwise.
        if ProcessInfo.processInfo.environment["LOCO_MORPH_TEST"] == "1" {
            morphTestActive = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Screen point: x=300, top of pill 200pt below the top of the
                    // main screen, 16pt square.
                    let screenH = NSScreen.screens.first?.frame.maxY ?? 900
                    let rect = CGRect(x: 300, y: screenH - 200 - 16, width: 16, height: 16)
                    self.pillRect = rect
                    self.morphPanel.showPill(at: rect, state: .idle)
                    Log.info(.ui, "morph self-test pill shown", [
                        "screen": NSStringFromRect(rect),
                        "expectedCSSTop": 200, "expectedCSSLeft": 300,
                    ])
                    // Give React a beat to render, then measure from inside.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        MainActor.assumeIsolated { self.morphPanel.auditGeometry() }
                    }
                }
            }
        }
        installSignalHandlers()
        registerRephraseHotKey()
        acceptAllTap = CommandDoubleTap { [weak self] in
            MainActor.assumeIsolated { self?.acceptAllFixes() }
        }

        // Event-driven: react to focus/value changes via AXObserver, and to app
        // switches via NSWorkspace. A slow safety poll backstops anything not
        // delivered as a notification (e.g. scroll, window moves).
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeAppChanged),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // Sleep collapses Electron/Chromium accessibility trees. Forget which
        // pids we flipped so they're rebuilt when the user returns to them.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.a11yEnabledPids.removeAll()
                    self?.axDisabledApps.removeAll()
                    Log.info(.ax, "woke from sleep, rebuilding accessibility trees")
                }
            }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fitOverlayToDesktop() }
            }
        rebuildObservers()

        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }

        // First-run onboarding: until the user has completed onboarding once, open
        // it on launch so they're guided through setup. Deferred so the status-item
        // button has a window (for positioning) and the web has loaded.
        if !LLMPaths.onboardingCompleted() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.openSettings()
            }
        }
    }

    // MARK: - LLM lifecycle

    private func startLLM() {
        llmServer.onStatusChange = { [weak self] status in
            guard let self else { return }
            self.llmReady = (status == .ready)
            if self.llmReady { self.llmClient = LLMClient(chatURL: self.llmServer.chatURL) }
            self.pushSettingsState()
            if self.llmReady {
                self.lastSignature = ""
                self.checkedValueHash = 0
                self.tick()
            }
        }
        // With LanguageTool doing live checks, nothing needs a model until the
        // card opens — don't hold gigabytes resident from launch.
        // (server(for:) starts it on first use.)
        if usesLanguageTool { return }
        // Same with the fast grammar engine: it does the live checks.
        if let fast = FastGrammar.installed(), fastServer(for: fast) != nil { return }
        llmServer.start()
    }

    private func llmStatusString() -> String {
        switch llmServer.status {
        case .stopped: return "Stopped"
        case .starting: return "Loading model…"
        case .ready: return "Ready"
        case .failed(let message): return "Error: \(message)"
        }
    }

    // MARK: - AX observers (event-driven updates)

    private var axObserver: AXObserver?
    private var observedElement: AXUIElement?
    /// The window containing the focused field, observed for moves/resizes so
    /// the overlays can be pulled down during a drag instead of smearing.
    private var observedWindow: AXUIElement?
    /// Fires once a window drag settles, to redraw squiggles at the new spot.
    private var windowMoveSettle: Timer?

    @objc private func activeAppChanged() {
        let t0 = CFAbsoluteTimeGetCurrent()
        // The selection pill belongs to the app we're leaving — the overlay is
        // global (above all apps), so drop it before re-evaluating the new app.
        hidePill()
        let t1 = CFAbsoluteTimeGetCurrent()
        // Flip Chromium/Electron's AX switch as soon as the app comes to front —
        // before the switch, such apps may expose no focused element at all.
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            enableBrowserAccessibility(pid: pid)
        }
        let t2 = CFAbsoluteTimeGetCurrent()
        rebuildObservers()
        let t3 = CFAbsoluteTimeGetCurrent()
        tick()
        let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        if ms > 30 {
            Log.debug(.perf, "slow app switch", [
                "totalMs": ms,
                "hidePillMs": Int((t1 - t0) * 1000),
                "axFlipMs": Int((t2 - t1) * 1000),
                "rebuildMs": Int((t3 - t2) * 1000),
            ])
        }
    }

    /// (Re)create the AXObserver for the frontmost app and observe focus changes.
    /// The creation/registration IPC runs on the reader queue — profiled at up
    /// to ~470ms against a freshly activated app, which on the main thread froze
    /// the overlay right after every app-switching click. Only the observer's
    /// runloop source touches the main thread. A generation counter drops stale
    /// results when the user switches apps faster than the IPC completes.
    private func rebuildObservers() {
        observerGeneration += 1
        let gen = observerGeneration
        if let axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                  AXObserverGetRunLoopSource(axObserver), .defaultMode)
        }
        axObserver = nil
        observedElement = nil
        observedWindow = nil

        // Never observe our own process: when Nib is frontmost (onboarding
        // sandbox), self-AX queries into our WKWebViews are brokered through our
        // own main thread — every focus change (e.g. arrow keys in the card)
        // stalls until the AX timeout, freezing the UI.
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else { return }

        let refconBits = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        AXReader.queue.async { [weak self] in
            let callback: AXObserverCallback = { _, _, notification, refcon in
                guard let refcon else { return }
                let controller = Unmanaged<AppController>.fromOpaque(refcon).takeUnretainedValue()
                MainActor.assumeIsolated { controller.handleAXNotification(notification as String) }
            }
            var created: AXObserver?
            guard AXObserverCreate(pid, callback, &created) == .success,
                  let observer = created else { return }
            let appElement = AXUIElementCreateApplication(pid)
            AXObserverAddNotification(observer, appElement,
                                      kAXFocusedUIElementChangedNotification as CFString,
                                      UnsafeMutableRawPointer(bitPattern: refconBits))
            let box = AXObserverBox(observer: observer)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.observerGeneration else { return }
                    self.axObserver = box.observer
                    CFRunLoopAddSource(CFRunLoopGetMain(),
                                       AXObserverGetRunLoopSource(box.observer), .defaultMode)
                    self.attachToFocusedElement()
                }
            }
        }
    }

    /// Observe value + selection changes on the currently focused element. The
    /// unregister/register IPC (profiled at up to ~320ms against a busy app)
    /// runs on the reader queue; only the observedElement/Window state lands
    /// back on the main thread.
    private func attachToFocusedElement() {
        guard let observer = axObserver else { return }
        lastAnchor = nil   // a new field's geometry has nothing to do with the old
        retriedAnchor = false
        cachedWebArea = nil
        attachGeneration += 1
        let gen = attachGeneration
        let obs = AXObserverBox(observer: observer)
        let oldElement = observedElement.map { AXBox(element: $0) }
        let oldWindow = observedWindow.map { AXBox(element: $0) }
        let capturedElement = rephraseElement.map { AXBox(element: $0) }
        observedWindow = nil
        let refconBits = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        AXReader.queue.async { [weak self] in
            let refcon = UnsafeMutableRawPointer(bitPattern: refconBits)
            if let old = oldElement {
                AXObserverRemoveNotification(obs.observer, old.element, kAXValueChangedNotification as CFString)
                AXObserverRemoveNotification(obs.observer, old.element, kAXSelectedTextChangedNotification as CFString)
            }
            if let oldWin = oldWindow {
                AXObserverRemoveNotification(obs.observer, oldWin.element, kAXWindowMovedNotification as CFString)
                AXObserverRemoveNotification(obs.observer, oldWin.element, kAXWindowResizedNotification as CFString)
            }
            let element = AX.focusedElement()
            var window: AXUIElement?
            if let element {
                AXObserverAddNotification(obs.observer, element, kAXValueChangedNotification as CFString, refcon)
                AXObserverAddNotification(obs.observer, element, kAXSelectedTextChangedNotification as CFString, refcon)
                // Watch the field's window: a move or resize repositions the text
                // with no value/selection event, so this is the only signal that
                // the squiggles and pill have gone stale mid-drag.
                if let raw = AX.copy(element, kAXWindowAttribute as String),
                   CFGetTypeID(raw) == AXUIElementGetTypeID() {
                    let win = raw as! AXUIElement
                    window = win
                    AXObserverAddNotification(obs.observer, win, kAXWindowMovedNotification as CFString, refcon)
                    AXObserverAddNotification(obs.observer, win, kAXWindowResizedNotification as CFString, refcon)
                }
            }
            let elementBox = element.map { AXBox(element: $0) }
            let windowBox = window.map { AXBox(element: $0) }
            // Focus moved to a DIFFERENT editable element than the captured
            // selection's — the caches (rescue reopen, remembered pill anchor)
            // describe the old field and would mount the card there. A move to
            // an AXWebArea is Chromium's degradation, not a field switch, and
            // must NOT clear them (the rescue exists for exactly that).
            var switchedField = false
            var newRole = "none"
            if let element {
                newRole = AX.string(element, kAXRoleAttribute) ?? "?"
                if let captured = capturedElement?.element, !CFEqual(element, captured) {
                    switchedField = newRole != "AXWebArea"
                }
            }
            Log.debug(.ax, "attach result", [
                "newFocus": element.map { AXReader.describe($0) } ?? "nil",
                "role": newRole,
                "switchedField": switchedField,
                "hadCaptured": capturedElement != nil,
            ])
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.attachGeneration else { return }
                    self.observedElement = elementBox?.element
                    self.observedWindow = windowBox?.element
                    if switchedField {
                        self.rephraseCapturedAt = nil
                        self.lastPillAnchor = nil
                        self.focusClickRect = nil
                        Log.debug(.ui, "field switched, capture caches cleared")
                    }
                }
            }
        }
    }

    private func handleAXNotification(_ notification: String) {
        Log.debug(.ax, "ax notification", ["type": notification])
        if notification == kAXFocusedUIElementChangedNotification as String {
            // Focus left the field (a click elsewhere, another field) — any open
            // card refers to text that's no longer focused, so close it. Our own
            // non-activating card never changes the field's focus, so this won't
            // self-close.
            if popoverMode != .none { closePopover() }
            if Date() < overlayQuietUntil {
                // Re-attaching means AX round-trips to the newly focused app,
                // which blocks the main thread mid-fade. Do it after the exit
                // animation has rendered.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.attachToFocusedElement()
                        self.scheduleSelectionUpdate()
                        self.tick()
                    }
                }
                return
            }
            attachToFocusedElement()
            // The pill sits at the caret, so a newly focused field needs one
            // even when no selection-changed notification follows (Chromium
            // often doesn't send one on focus).
            scheduleSelectionUpdate()
        }
        if notification == kAXSelectedTextChangedNotification as String {
            scheduleSelectionUpdate()
        }
        if notification == kAXValueChangedNotification as String {
            lastTypedAt = Date()
            // Don't yank a card the user is working with — only the bare pill.
            if popoverMode == .none { hidePill() }
            // A hover-opened card doesn't own the keyboard, so the user can just
            // keep typing — and the field changing under the card makes its text
            // stale. Fade it out of the way. (A ⌘`-opened card owns the keyboard;
            // field changes then come from our own write-back, not typing.)
            if popoverMode == .rephrase, !morphPanel.isKeyForCard { closePopover() }
            if popoverMode == .grammar { closePopover() }
            cancelGrammarDwell()
            scheduleSelectionUpdate(after: typingQuiet)
        }
        if notification == kAXWindowMovedNotification as String
            || notification == kAXWindowResizedNotification as String {
            focusedWindowMoved()
            return   // the redraw is scheduled for when the drag settles
        }
        tick()
    }

    /// A drag or resize of the focused field's window emits a stream of these.
    /// Pull the squiggles and pill down and keep them down for the whole drag —
    /// redrawing mid-drag only makes them blink at stale positions, because the
    /// app hasn't committed the new window frame to accessibility yet. The redraw
    /// happens on mouse-up (below); the timer is only a fallback for window moves
    /// that aren't a mouse drag (a window-manager hotkey, say), so it's long
    /// enough that a bursty drag never trips it between move events.
    private func focusedWindowMoved() {
        awaitingWindowSettle = true
        applyDetection([], element: observedElement)
        if popoverMode == .none { hidePill() }
        windowMoveSettle?.invalidate()
        windowMoveSettle = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.redrawAfterWindowMove() }
        }
    }

    /// Left mouse button released — if a window drag was in progress, its frame
    /// has settled, so put the overlays back.
    private func windowDragDidEnd() {
        guard awaitingWindowSettle else { return }
        redrawAfterWindowMove()
    }

    private func redrawAfterWindowMove() {
        windowMoveSettle?.invalidate()
        windowMoveSettle = nil
        awaitingWindowSettle = false
        // Force a re-locate: the frame moved, so the cached signature and
        // highlight key no longer describe where anything is.
        lastSignature = ""
        lastHighlightsKey = ""
        tick()
        scheduleSelectionUpdate()
    }

    private func ensureAccessibilityPermission() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Detection

    /// One pass: find focus, decide whether the text needs a fresh grammar check
    /// or just a re-locate of cached corrections. The heavy LLM call is debounced.
    private func tick() {
        // Perf probe: the main-thread half must stay thin — the AX reads live
        // on AXReader.queue now.
        let tickStart = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = Int((CFAbsoluteTimeGetCurrent() - tickStart) * 1000)
            if ms > 20 { Log.debug(.perf, "slow tick main-side", ["ms": ms]) }
        }
        // Remember where the user is working. Tracking this only on activation
        // notifications leaves it empty until they switch apps, which is exactly
        // when the menu's "Turn off for …" item goes missing.
        rememberActiveApp(NSWorkspace.shared.frontmostApplication)

        guard enabled else { return }
        if morphTestActive { return }   // geometry self-test owns the surface
        if Date() < overlayQuietUntil { return }   // card exit is rendering

        // Mid window-drag: overlays are deliberately down until the drag ends
        // (see focusedWindowMoved). Re-rendering now would flash them at the old,
        // not-yet-committed position — exactly the blink we're avoiding.
        if awaitingWindowSettle { return }

        // A card is open (and key, for hover) — its webview is the focused UI
        // element, so detection would see "focus left the field" and clear it.
        // Leave everything as-is until the card is dismissed.
        if popoverMode != .none { return }

        // Skip detection while our own UI is in front — nothing to correct there,
        // and not redrawing the full-screen overlay keeps the popover smooth.
        if settingsPopover?.isShown == true {
            // Keep the settings/onboarding state live while it's up — the user may
            // have just granted Accessibility (or chosen a model), which lets
            // onboarding advance to its "all set" screen. Onboarding closes only
            // when the user taps Done (handled in closeSettings).
            if AXIsProcessTrusted() != lastSettingsTrusted {
                pushSettingsState()
            }
            clearIfNeeded()
            return
        }
        if isBlockedApp() {
            clearIfNeeded()
            return
        }
        if frontmostIsSelf() {
            clearIfNeeded()
            return
        }

        // From here the pass needs AX answers, and every AX getter is a
        // synchronous IPC round-trip that stalls whichever thread makes it —
        // profiled at 60-1000ms against a busy app, which on the main thread
        // froze whatever was animating. So the reads run on a background queue
        // and only the finished snapshot comes back here.
        guard !axReadInFlight else { return }
        axReadInFlight = true
        let hostIsBrowser = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            .map { BrowserBridge.appNames[$0] != nil } ?? false
        let webAreaCache = cachedWebArea.map { (AXBox(element: $0.element), $0.isWeb) }
        AXReader.queue.async { [weak self] in
            let t0 = CFAbsoluteTimeGetCurrent()
            let snapshot = AXReader.readFocusedField(browserHost: hostIsBrowser,
                                                     cachedWebArea: webAreaCache)
            let readMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.axReadInFlight = false
                    // Off-main now, so a slow read stalls nothing — logged only
                    // to keep an eye on how sluggish target apps actually are.
                    if readMs > 100 { Log.debug(.perf, "ax field read (bg)", ["ms": readMs]) }
                    self.applyTick(snapshot)
                }
            }
        }
    }

    /// The decision half of a tick, on the main thread, using only the values
    /// the background read produced. Re-checks the volatile guards — the world
    /// may have moved while the read was in flight.
    private func applyTick(_ snapshot: FieldSnapshot?) {
        guard enabled, !morphTestActive, Date() >= overlayQuietUntil,
              !awaitingWindowSettle, popoverMode == .none,
              settingsPopover?.isShown != true, !isBlockedApp(), !frontmostIsSelf()
        else { return }

        guard let snap = snapshot else {
            // An Electron/Chromium app with no focused element has a collapsed
            // accessibility tree — first launch, or after sleep, when the pid is
            // still marked as flipped but the tree is gone. Force it to rebuild;
            // the next tick picks up the field.
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                enableBrowserAccessibility(pid: pid, force: true)
            }
            clearIfNeeded(); return
        }
        let element = snap.element.element
        wedgedApp = nil   // we can see a focused element: nothing is wedged

        // Skip system overlays (Spotlight, Control Center, …). They own the
        // focused text field while some other app is frontmost, so the app
        // blocklist above can't see them — check who actually owns the element.
        if let pid = snap.ownerPid,
           let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           Self.systemUIBundleIDs.contains(bundleID) {
            clearIfNeeded(); return
        }

        if observedElement == nil || !CFEqual(observedElement!, element) {
            attachToFocusedElement()
        }

        // Chromium/Electron won't expose web text until we flip on their AX tree.
        enableBrowserAccessibilityIfNeeded(for: element)

        let appName = browserAppName(for: element)

        // Only act on editable surfaces (browser tab, or a native text control).
        guard appName != nil || editableRoles.contains(snap.role) else { clearIfNeeded(); return }

        // Skip browser chrome (address bar, in-page search, …): only page
        // content — anything under an AXWebArea — is prose worth checking.
        if appName != nil, snap.inWebArea != true { clearIfNeeded(); return }

        // In a browser, a role check isn't enough: a custom widget like a Radix
        // <Select> is an AXComboBox inside the web area that exposes its chosen
        // label as a value, but it's read-only — you can't type into it. Only act
        // on surfaces text can genuinely be written to.
        if appName != nil, snap.textEditable != true { clearIfNeeded(); return }

        // Remember the walk's answer so the next read skips it for this element.
        if let inWeb = snap.inWebArea { cachedWebArea = (element, inWeb) }

        guard let axFrame = snap.frame else { clearIfNeeded(); return }

        // Re-evaluate only when the text or the field's frame changes.
        let signature = "\(snap.role)|\(NSStringFromRect(axFrame))|\(snap.value.hashValue)"
        if signature == lastSignature { return }
        lastSignature = signature
        if let a = acceptedField, a.value != snap.value.hashValue || a.frame != axFrame {
            clearAccepted()
        }

        if snap.value.hashValue != lastValueHash {
            dismissed.removeAll()
            lastValueHash = snap.value.hashValue
        }

        if snap.value.hashValue != checkedValueHash {
            // Text changed: drop now-stale highlights and recheck after a pause.
            earlyRanges = nil
            applyDetection([], element: element)
            scheduleRecheck(value: snap.value, appName: appName)
        } else {
            // Position-only change (scroll/move): re-locate cached corrections.
            renderSentenceFixes(currentCorrections, fullText: currentFullText, appName: appName)
        }
    }

    /// Debounce the grammar check so fast typing doesn't fire a request per key.
    private func scheduleRecheck(value: String, appName: String?) {
        grammarDebounce?.invalidate()
        // Long enough that a check isn't spent on half a written thought — this
        // reads whole sentences with an LLM now, not words against rules.
        grammarDebounce = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheck(value: value, appName: appName) }
        }
    }

    /// Produce corrections for the focused field (LLM if ready, else the
    /// dictionary), then locate + render them. `value` is the AX-derived text that
    /// triggered this pass (used for the change token + staleness check); for
    /// browsers we validate the DOM text so phrases match what `locate` searches.
    private func recheck(value: String, appName: String?) {
        // In a browser the text comes from the DOM (its offsets line up with the
        // rects we ask for later), and that's an Apple Event — off the main
        // thread, then continue when it lands.
        guard let appName else { recheck(value: value, appName: nil, text: value); return }
        browser.focusedText(appName: appName) { [weak self] domText in
            guard let self else { return }
            // The field may have moved on while the browser was answering.
            let current = AX.focusedElement().flatMap { AX.string($0, kAXValueAttribute) }
            guard current == value else { return }
            self.recheck(value: value, appName: appName, text: domText ?? value)
        }
    }

    private func recheck(value: String, appName: String?, text: String) {
        let token = value.hashValue
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            currentCorrections = []
            currentFullText = text
            checkedValueHash = token
            applyDetection([], element: AX.focusedElement())
            return
        }


        // Live-squiggle engine. LanguageTool (experimental, opt-in via
        // LOCO_GRAMMAR_ENGINE=languagetool) answers in ~15ms with no GPU and
        // ~0.6GB resident, but misses homophones and phrasing — see
        // Tests/grammar-corpus.json + `loco --grammar-eval`. The LLM stays the
        // default, and always backs the rewrite card either way.
        let env = ProcessInfo.processInfo.environment
        if usesLanguageTool {
            let lt = LanguageToolClient(
                baseURL: URL(string: env["LOCO_LT_URL"] ?? "http://127.0.0.1:8081")!)
            runCheck(value: value, appName: appName, text: text, engine: "languagetool") { _ in
                await lt.corrections(in: text)
            }
            return
        }

        // Fast engine (off by default). Only the live check uses it: the card's
        // own grammar requests carry a prompt it doesn't know.
        if let fast = FastGrammar.installed(), let server = fastServer(for: fast) {
            guard server.status == .ready else {
                // Comes back through onStatusChange when the model has loaded.
                currentCorrections = []
                currentFullText = text
                checkedValueHash = token
                applyDetection([], element: AX.focusedElement())
                return
            }
            let client = LLMClient(chatURL: server.chatURL, grammarPrompt: fast.prompt,
                                   modelFile: URL(fileURLWithPath: fast.model).lastPathComponent,
                                   streams: true)
            runCheck(value: value, appName: appName, text: text, engine: "fast") { early in
                await client.corrections(in: text, early: early)
            }
            return
        }

        // LLM path — grammar may be pinned to its own model/server (per-task
        // routing); the serving model's manifest quirks drive validation.
        let grammarServer = server(for: .grammar)
        let grammarFile = taskModelFile(for: .grammar)
        let grammarModel = ModelManifest.byFile(grammarFile)
        let quirks = grammarModel?.validate
        let client = LLMClient(chatURL: grammarServer.chatURL,
                               echoMarkers: quirks?.echoMarkers ?? [],
                               maxGrowth: quirks?.maxGrowth ?? 2.0,
                               grammarPrompt: grammarModel?.grammarPrompt,
                               modelFile: grammarFile)
        guard grammarServer.status == .ready else {
            currentCorrections = []
            currentFullText = text
            checkedValueHash = token
            applyDetection([], element: AX.focusedElement())
            return
        }

        runCheck(value: value, appName: appName, text: text, engine: "llm") { _ in
            await client.corrections(in: text)
        }
    }

    /// Run one grammar check with whichever engine produced `check`, then
    /// render its corrections — the shared tail of both engine paths.
    private func runCheck(value: String, appName: String?, text: String, engine: String,
                          _ check: @escaping @Sendable (@escaping @Sendable (String, [NSRange]) -> Void) async -> [SentenceCorrection]) {
        // Links are the user's content, not prose: never squiggle or rewrite
        // their text (a Slack link's title is part of the field value).
        let links = AX.focusedElement().map { AX.linkRanges($0, in: text) } ?? []
        let token = value.hashValue
        Log.info(.detect, "checking field", [
            "chars": text.count, "engine": engine,
            "app": appName ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown",
        ])
        grammarTask?.cancel()
        let checkStart = CFAbsoluteTimeGetCurrent()
        isChecking = true
        checkNumber += 1
        let number = checkNumber
        earlyRanges = [:]
        let settled = acceptedSentences
        let early: @Sendable (String, [NSRange]) -> Void = { [weak self] sentence, ranges in
            if settled.contains(Typist.normalized(sentence)) { return }
            Task { @MainActor in
                guard let self, self.checkNumber == number, self.earlyRanges != nil else { return }
                self.earlyRanges?[sentence] = ranges
                self.renderEarly(value: value, fullText: text, appName: appName, links: links,
                                 number: number, since: checkStart)
            }
        }
        grammarTask = Task { [weak self] in
            // Words the user added to their dictionary are never "errors".
            let corrections = TextHunks.protect(KnownWords.filter(await check(early)),
                                                in: text, protected: links)
                .filter { !settled.contains(Typist.normalized($0.original)) }
            await MainActor.run { self?.isChecking = false }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self else { return }
                self.earlyRanges = nil
                Log.info(.detect, "check finished", [
                    "fixes": corrections.count,
                    "ms": Int((CFAbsoluteTimeGetCurrent() - checkStart) * 1000),
                ])
                PerfHUD.shared.lastGrammarMs = Int((CFAbsoluteTimeGetCurrent() - checkStart) * 1000)
                // Only apply if the field still holds the text we checked.
                let current = AX.focusedElement().flatMap { AX.string($0, kAXValueAttribute) }
                guard current == value else { Log.debug(.detect, "check discarded, field changed"); return }
                self.currentCorrections = corrections
                self.currentFullText = text
                self.checkedValueHash = token
                self.renderSentenceFixes(corrections, fullText: text, appName: appName)
            }
        }
    }

    /// Draw what is known so far of a check in progress. These underlines can't be
    /// clicked: there is no correction to offer yet. Sentences checked in the same
    /// model run report together, so wait a moment and draw them in one go.
    private func renderEarly(value: String, fullText: String, appName: String?, links: [NSRange],
                             number: Int, since start: CFAbsoluteTime) {
        guard !earlyRenderPending else { return }
        earlyRenderPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in
            guard let self else { return }
            self.earlyRenderPending = false
            guard self.checkNumber == number, let early = self.earlyRanges,
                  AX.focusedElement().flatMap({ AX.string($0, kAXValueAttribute) }) == value else { return }
            let ns = fullText as NSString
            let pendings = early.flatMap { sentence, ranges -> [Pending] in
                let at = ns.range(of: sentence)
                guard at.location != NSNotFound else { return [] }
                return ranges.map { NSRange(location: at.location + $0.location, length: $0.length) }
                    .filter { r in !links.contains { NSIntersectionRange($0, r).length > 0 } }
                    .map { Pending(range: $0, original: sentence, corrected: sentence) }
            }
            guard !pendings.isEmpty || !self.lastHighlightsKey.isEmpty else { return }
            Log.info(.detect, "early underlines", [
                "count": pendings.count, "ms": Int((CFAbsoluteTimeGetCurrent() - start) * 1000)])
            self.renderSentenceFixes([], fullText: fullText, appName: appName, early: pendings)
        }
    }

    /// For each corrected sentence, underline the changed words (diff) and carry
    /// the whole-sentence fix. Browser → rects by text offset; native →
    /// AXBoundsForRange over the value.
    private func renderSentenceFixes(_ corrections: [SentenceCorrection],
                                     fullText: String, appName: String?,
                                     early: [Pending]? = nil) {
        // Perf probe: this locates every flagged range with per-range AX bounds
        // queries — the last big burst still on the main thread.
        let t0 = CFAbsoluteTimeGetCurrent()
        defer {
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            if ms > 50 { Log.debug(.perf, "slow fix locate", ["ms": ms, "fixes": corrections.count]) }
        }
        guard let element = AX.focusedElement(), let axFrame = AX.frame(element) else {
            applyDetection([], element: nil); return
        }
        let fieldBox = toCocoa(axFrame)
        let ns = fullText as NSString

        // Changed-word ranges (offsets into fullText) + the sentence each belongs to.
        var pendings: [Pending] = early ?? []
        for sc in corrections {
            let sentence = ns.range(of: sc.original)
            guard sentence.location != NSNotFound else { continue }
            let changed = WordDiff.changedRanges(original: sc.original, corrected: sc.corrected)
            let ranges = changed.isEmpty ? [NSRange(location: 0, length: sc.original.utf16.count)] : changed
            for r in ranges {
                pendings.append(Pending(
                    range: NSRange(location: sentence.location + r.location, length: r.length),
                    original: sc.original, corrected: sc.corrected))
            }
        }

        var words: [FlaggedWord] = []
        if let appName {
            activeBrowserAppName = appName
            // Another Apple Event, so it can't run here: the highlights land a
            // beat later instead of freezing everything until the browser answers.
            let pendingList = pendings
            browser.rects(appName: appName,
                          ranges: pendingList.map { ($0.range.location, $0.range.length) }) {
                [weak self] rs in
                guard let self else { return }
                // The check ended while the page was answering: its result wins.
                if early != nil, self.earlyRanges == nil { return }
                var found: [FlaggedWord] = []
                for rr in rs ?? [] where pendingList.indices.contains(rr.index) {
                    let p = pendingList[rr.index]
                    let rect = CGRect(x: fieldBox.minX + rr.x, y: fieldBox.maxY - rr.y - rr.height,
                                      width: rr.width, height: rr.height)
                    guard self.isSaneRect(rect, in: fieldBox) else { continue }
                    found.append(FlaggedWord(rect: rect, original: p.original,
                                             corrected: p.corrected, range: nil,
                                             sentenceID: p.original))
                }
                // The page bridge only sees contenteditable, so a plain
                // <textarea> in a browser yields nothing — fall back to the AX
                // geometry the native path uses rather than showing no
                // squiggles at all.
                if found.isEmpty {
                    found = self.axWords(for: pendingList, in: ns, element: element,
                                         fieldBox: fieldBox)
                }
                found = found.filter { !self.dismissed.contains($0.id) }
                // Only when there's something to say: a clean field re-renders
                // several times a second and would drown the file.
                if !found.isEmpty || !self.flagged.isEmpty {
                    Log.info(.detect, "highlights drawn",
                             ["count": found.count, "app": appName, "source": "page"])
                }
                if found.isEmpty, !corrections.isEmpty {
                    Log.warn(.detect, "fixes found but nothing could be drawn", [
                        "app": appName, "fixes": corrections.count,
                        "ranges": pendingList.count,
                        "reason": rs == nil ? "page bridge gave no rects"
                                            : "rects rejected as implausible",
                    ])
                }
                // Applied even when empty: that's what clears stale squiggles.
                self.applyDetection(found, element: element)
            }
            return
        } else {
            activeBrowserAppName = nil
            words = axWords(for: pendings, in: ns, element: element, fieldBox: fieldBox)
        }

        words = words.filter { !dismissed.contains($0.id) }
        let host = appName ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
        if !corrections.isEmpty || !flagged.isEmpty {
            Log.info(.detect, "highlights drawn",
                     ["count": words.count, "app": host, "source": "accessibility"])
        }
        // Corrections with nowhere to draw them: the user sees nothing and has
        // no way to know why. Say which app and how the geometry failed, so the
        // next occurrence explains itself.
        if words.isEmpty, !corrections.isEmpty {
            let asked = pendings.count
            let answered = pendings.filter { screenRect(for: $0.range, in: element) != nil }.count
            Log.warn(.detect, "fixes found but nothing could be drawn", [
                "app": host, "fixes": corrections.count, "ranges": asked,
                "withGeometry": answered,
                "reason": answered == 0 ? "AXBoundsForRange returned nothing"
                                        : "rects rejected as implausible",
            ])
        }
        applyDetection(words, element: element)
    }

    /// The pill's visual: a loader inviting the user in until the card opens,
    /// a static ring while it's open, plain blue when no model can serve it.
    private func pillState() -> PillState {
        if popoverMode == .rephrase { return .open }
        // Deliberately does NOT call server(for:), which spawns a llama-server
        // as a side effect — deciding how to draw the pill must not load a model.
        let canCheck = grammarServerStatus() == .ready || llmServer.status == .ready
            || fastServer?.status == .ready
        if !canCheck { return .plain }
        return isChecking ? .loading : .idle
    }

    /// Status of the grammar server if one already exists, without creating one.
    private func grammarServerStatus() -> LLMServer.Status {
        guard let path = taskModelPath(for: .grammar) else { return llmServer.status }
        return taskServers[path]?.status ?? .stopped
    }

    /// Re-render the pill (if visible) with the current state. The pill is not
    /// hidden while the rephrase card is open any more — the card morphs out of
    /// it, and the morph surface fades the orb as the card grows.
    private func refreshPillState() {
        guard let pill = pillRect else { return }
        morphPanel.showPill(at: pill, state: pillState())
    }

    /// The card's top-left screen rect: below the thing it opens beside, flipped
    /// above when there's no room, clamped on-screen. Ported from PopoverPanel's
    /// positioning, without the shadow margin (the goo draws the shadow now).
    private func cardScreenRect(height: CGFloat, avoiding avoid: CGRect,
                                fieldBox: CGRect? = nil, width: CGFloat? = nil) -> CGRect {
        let cardWidth = width ?? self.cardWidth
        let nudgeX: CGFloat = 16
        let gap: CGFloat = 6
        let edge: CGFloat = 8
        // An empty rect anchors everything at the mouse — using its zero
        // coordinates directly clamped the card into the bottom-left corner.
        let avoid = avoid.isEmpty
            ? CGRect(origin: NSEvent.mouseLocation, size: .zero) : avoid
        let anchor = NSPoint(x: avoid.midX, y: avoid.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(anchor) }
            ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
            ?? NSScreen.main
        var x = avoid.minX + nudgeX
        var y = avoid.minY - gap - height          // below the anchor
        if let vis = screen?.visibleFrame {
            if y < vis.minY + edge {                   // no room → flip above
                var top = avoid.maxY
                if let field = fieldBox, field.height <= 120,
                   field.insetBy(dx: -24, dy: -8).contains(anchor) {
                    top = max(top, field.maxY)
                }
                y = top + gap
            }
            x = min(max(x, vis.minX + edge), vis.maxX - edge - cardWidth)
            y = min(max(y, vis.minY + edge), vis.maxY - edge - height)
        }
        return CGRect(x: x, y: y, width: cardWidth, height: height)
    }

    /// Commit a set of flagged words to the overlay (and close a stale card).
    private func applyDetection(_ words: [FlaggedWord], element: AXUIElement?) {
        activeElement = element
        // Early underlines have no correction yet: drawn, but not hoverable.
        flagged = words.filter { $0.corrected != $0.original }
        refreshPillState()
        // Rects are global; the overlay's origin is negative when a display sits
        // left of or above the primary one.
        let offset = window.frame.origin
        let highlights = words.map {
            Highlight(rect: $0.rect.offsetBy(dx: -offset.x, dy: -offset.y), color: .systemRed)
        }
        let hint = acceptAllHint(element: element)
        let key = highlights
            .map { "\(Int($0.rect.minX)),\(Int($0.rect.minY)),\(Int($0.rect.width))" }
            .joined(separator: ";")
            + (hint.map { "|\($0.text)|\(Int($0.corner.x)),\(Int($0.corner.y))" } ?? "")
        if key != lastHighlightsKey {
            lastHighlightsKey = key
            view.update(highlights: highlights, hint: hint)
            updateHintDismiss()
        }
        if popoverMode == .grammar, let aw = activeWord,
           !words.contains(where: { $0.id == aw.id }) {
            popoverPanel.orderOut(nil)
            activeWord = nil
            hoveredID = nil
            popoverMode = .none
        }
    }

    /// The "accept all" reminder at the field's top-right corner, while there are
    /// fixes to accept.
    private func acceptAllHint(element: AXUIElement?) -> OverlayView.Hint? {
        guard showAcceptHint, enabled, !sandboxActive, !flagged.isEmpty,
              let element, let axFrame = AX.frame(element) else { return nil }
        let count = flagged.count
        let text = count == 1 ? "⌘⌘ accepts the fix" : "⌘⌘ accepts \(count) fixes"
        // A document's field can reach far beyond its window: use what shows.
        var box = toCocoa(axFrame)
        if let raw = AX.copy(element, kAXWindowAttribute as String),
           CFGetTypeID(raw) == AXUIElementGetTypeID(),
           let windowFrame = AX.frame(raw as! AXUIElement) {
            let shown = box.intersection(toCocoa(windowFrame))
            if !shown.isEmpty { box = shown }
        }
        let size = OverlayView.Hint.size(text)
        // Inside a tall field, where the corner is usually empty; above a short
        // one, or when a flagged word is in the way.
        var corner = CGPoint(x: box.maxX - 8, y: box.maxY - size.height - 6)
        let inside = CGRect(x: corner.x - size.width, y: corner.y, width: size.width, height: size.height)
        if box.height <= 120 || flagged.contains(where: { $0.rect.intersects(inside) }) {
            corner.y = box.maxY + 3
        }
        let offset = window.frame.origin
        return OverlayView.Hint(text: text, corner: CGPoint(x: corner.x - offset.x, y: corner.y - offset.y))
    }

    private func updateHintDismiss() {
        let offset = window.frame.origin
        hintDismiss.update(hint: view.hintBox?.offsetBy(dx: offset.x, dy: offset.y),
                           pointer: NSEvent.mouseLocation)
    }

    private func setShowAcceptHint(_ on: Bool) {
        showAcceptHint = on
        UserDefaults.standard.set(on, forKey: "showAcceptHint")
        lastSignature = ""       // redraw with or without it
        lastHighlightsKey = ""
        tick()
    }

    private func frontmostIsSelf() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
            == ProcessInfo.processInfo.processIdentifier
    }

    /// Browser app name (for AppleScript) if the focused element belongs to one.
    private func browserAppName(for element: AXUIElement) -> String? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier else { return nil }
        return BrowserBridge.appNames[bundleID]
    }

    // MARK: - Hover → card

    /// Driven by the global mouse monitor: open the rephrase card over the pill,
    /// or a grammar card over a flagged word; keep it open over the card; hide
    /// otherwise.
    /// Snapshot of what the user would see, for the e2e driver (CG coords).
    private func e2eState() -> [String: Any] {
        let mode: String = switch popoverMode {
        case .none: "none"
        case .grammar: "grammar"
        case .rephrase: "rephrase"
        }
        var st: [String: Any] = [
            "popoverMode": mode,
            "pillOnSelection": pillOnSelection,
            "pillHovered": pillHovered,
            "isChecking": isChecking,
            "morphKey": morphPanel.isKey,
            "engine": usesLanguageTool ? "languagetool" : "llm",
            "frontApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "",
            "flagged": flagged.map { ["original": $0.original, "corrected": $0.corrected,
                                      "rect": E2EDriver.cg($0.rect)] as [String: Any] },
            "corrections": currentCorrections.map { ["original": $0.original, "corrected": $0.corrected] },
            "text": currentFullText,
        ]
        if let r = morphPanel.pillScreenRect { st["pill"] = E2EDriver.cg(r) }
        if let r = morphPanel.cardScreenRect { st["card"] = E2EDriver.cg(r) }
        if let r = lastPillAnchor { st["lastPillAnchor"] = E2EDriver.cg(r) }
        if let t = rephraseText { st["rephraseText"] = t }
        // AX frames are already CG (top-left) space.
        if let el = activeElement {
            // Compact AX subtree of the field (roles + text) — for debugging
            // how apps expose inline structure such as links.
            var nodes: [String] = []
            func walk(_ e: AXUIElement, _ depth: Int) {
                guard nodes.count < 60, depth < 6 else { return }
                let role = AX.string(e, kAXRoleAttribute) ?? "?"
                let text = AX.string(e, kAXValueAttribute) ?? AX.string(e, kAXTitleAttribute)
                    ?? AX.string(e, kAXDescriptionAttribute) ?? ""
                nodes.append(String(repeating: "  ", count: depth) + role + " " + String(text.prefix(400)).debugDescription)
                for c in (AX.copy(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
            }
            walk(el, 0)
            st["fieldTree"] = nodes
            if let r = AX.selectedRange(el) { st["selection"] = ["location": r.location, "length": r.length] }
        }
        if let el = activeElement, let f = AX.frame(el) {
            st["field"] = ["x": f.minX, "y": f.minY, "w": f.width, "h": f.height,
                           "cx": f.midX, "cy": f.midY]
        }
        return st
    }

    private func handleMouseMove() {
        // In the sandbox the card is driven by the DOM (pill/squiggle hover in the
        // webview), not native hover-tracking — don't let global mouse moves close it.
        if sandboxActive { return }
        let p = NSEvent.mouseLocation
        updateHintDismiss()
        // A flagged word under the button shouldn't open its card.
        if popoverMode == .none, hintDismiss.isVisible, hintDismiss.frame.contains(p) {
            cancelGrammarDwell()
            return
        }

        // Click-through: the morph window is interactive only while the cursor is
        // over the pill or the (morph) card; everywhere else it passes clicks
        // through. Native tracking can't do this from a desktop-sized window, so
        // it's computed here (see MorphPanel).
        let overPill = pillRect.map { $0.insetBy(dx: -6, dy: -6).contains(p) } ?? false
        let overCard = morphPanel.cardScreenRect.map {
            $0.insetBy(dx: -6, dy: -6).contains(p)
        } ?? false
        morphPanel.setInteractive(overPill || overCard)

        // Rephrase card lives in the morph surface: keep it open while the cursor
        // is over it or the pill, otherwise schedule the mouse-out close.
        if popoverMode == .rephrase {
            if overCard || overPill {
                cancelHidePopover()
            } else if !morphPanel.isKeyForCard {
                // Mouse-out closing is for hover-opened cards; a keyboard-opened
                // card may never see the pointer — it closes via Esc, ⌘`,
                // typing, or an outside click.
                scheduleHidePopover()
            }
            return
        }

        // Pill hover dwell (no card open) → opens the rephrase card.
        if overPill != pillHovered {
            pillHovered = overPill
            if overPill {
                cancelHidePopover()
                startPillDwell()
            } else {
                cancelPillDwell()
                scheduleHidePopover()
            }
        }
        if overPill { cancelGrammarDwell(); return }   // the pill wins over a squiggle under it

        // Squiggle hover → the grammar card, Grammarly-style. It never takes
        // the keyboard (the old one did, and ate keystrokes mid-typing), and
        // only opens on a deliberate rest: see grammarHoverDwell.
        let word = flagged.first { $0.rect.insetBy(dx: -1, dy: -2).contains(p) }
        if popoverMode == .grammar {
            if overCard || (word != nil && word?.id == activeWord?.id) {
                cancelHidePopover()
            } else {
                scheduleHidePopover()
            }
            return
        }
        if word?.id != grammarSuppressedID { grammarSuppressedID = nil }
        guard let word, !dismissed.contains(word.id), word.id != grammarSuppressedID else {
            cancelGrammarDwell(); return
        }
        if grammarDwellID != word.id { startGrammarDwell(for: word) }
    }

    private func startGrammarDwell(for word: FlaggedWord) {
        grammarDwell?.invalidate()
        grammarDwellID = word.id
        grammarDwell = Timer.scheduledTimer(withTimeInterval: grammarHoverDwell, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.grammarDwellID = nil
                let p = NSEvent.mouseLocation
                // Still resting on (a squiggle of) the same sentence, nothing
                // else open, not mid-typing or mid-drag.
                guard self.popoverMode == .none, self.enabled,
                      NSEvent.pressedMouseButtons & 1 == 0,
                      Date().timeIntervalSince(self.lastTypedAt) >= self.typingQuiet,
                      let now = self.flagged.first(where: { $0.rect.insetBy(dx: -1, dy: -2).contains(p) }),
                      now.id == word.id else { return }
                self.showCard(for: now)
            }
        }
    }

    private func cancelGrammarDwell() {
        grammarDwell?.invalidate()
        grammarDwell = nil
        grammarDwellID = nil
    }

    /// The word a grammar card can offer to "Add to dictionary": the fix changes
    /// exactly one word, and it looks like a word (not punctuation/casing).
    private func addableWord(in word: FlaggedWord) -> String? {
        let changed = KnownWords.changedWords(original: word.original, corrected: word.corrected)
        guard changed.count == 1, let w = changed.first, w.count > 1,
              w.lowercased() != word.corrected.lowercased() else { return nil }
        // A casing-only fix (i → I) isn't about an unknown word.
        let fixedTokens = word.corrected.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
        return fixedTokens.contains(Substring(w.lowercased())) ? nil : w
    }

    /// Teach the dictionary a word, then re-check so its squiggles go away.
    private func learnWord(_ word: String) {
        guard KnownWords.add(word) else { return }
        Log.info(.action, "word added to dictionary", ["chars": word.count])
        recheckAfterDictionaryChange()
    }

    private func recheckAfterDictionaryChange() {
        dismissed.removeAll()
        lastSignature = ""
        checkedValueHash = 0
        tick()
        pushSettingsState()
    }

    /// The server backing `task` if it's already running — never starts one.
    /// Hovering a squiggle must not load a multi-gigabyte model.
    private func runningServer(for task: LLMTask) -> LLMServer? {
        if let path = taskModelPath(for: task) { return taskServers[path] }
        return llmServer.status == .ready ? llmServer : nil
    }

    private func showCard(for word: FlaggedWord) {
        activeWord = word        // before the mode: Tab is claimed for this word
        popoverMode = .grammar
        // Grammar: Swift already has the corrected sentence; show it (no fetch).
        // Accept replaces the whole sentence.
        rewriteTarget = RewriteTarget(original: word.original, appName: activeBrowserAppName,
                                      element: activeElement, range: word.range)
        // The "why" explanations come from the compose model — but only if it's
        // already up. (LanguageTool mode runs no model until a rewrite card
        // asks for one.)
        let compose = runningServer(for: .compose).flatMap { $0.status == .ready ? $0 : nil }
        let payload: [String: Any] = [
            "mode": "grammar",
            "original": word.original,
            "result": word.corrected,
            "styles": [],
            "llmUrl": compose?.chatURL.absoluteString ?? "",
            "llmUrls": compose.map { ["compose": $0.chatURL.absoluteString] } ?? [:],
            "llmModels": ["compose": taskModelFile(for: .compose)],
            "capabilities": ["compose": taskSupported(.compose)],
            "ready": compose != nil,
            "targetLanguage": targetLanguage,
            "explainFixes": explainFixes,
            // One changed word = likely a name/term the engine doesn't know:
            // offer to add it to the dictionary.
            "addableWord": addableWord(in: word) as Any,
        ]
        Log.debug(.ui, "grammar card from squiggle hover", [
            "word": NSStringFromRect(word.rect), "explain": compose != nil,
        ])
        // Same unified surface as the rephrase card — one card at a time by
        // construction. It grows out of the hovered word.
        cardAvoidRect = word.rect
        openCardWidth = grammarCardWidth
        morphPanel.showCard(payload,
                            at: cardScreenRect(height: lastCardHeight, avoiding: word.rect,
                                               width: grammarCardWidth),
                            takeKey: false, origin: word.rect)
    }

    private func scheduleHidePopover() {
        hideHoverTimer?.invalidate()
        hideHoverTimer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The card's window carries a wide transparent margin, and it
                // opens only a few points from the pill — so the window ends up
                // over the pill and the pill reports "pointer left" while the
                // pointer hasn't moved at all. Closing on that, then reopening
                // on the re-entry it causes, is what reads as flicker.
                let mouse = NSEvent.mouseLocation
                if (self.morphPanel.cardScreenRect?.insetBy(dx: -6, dy: -6).contains(mouse) ?? false)
                    || (self.pillRect?.insetBy(dx: -6, dy: -6).contains(mouse) ?? false)
                    || (self.activeWord.map { word in
                        self.flagged.contains { $0.id == word.id && $0.rect.insetBy(dx: -1, dy: -2).contains(mouse) }
                    } ?? false) {
                    return
                }
                self.closePopover()
            }
        }
    }

    private func cancelHidePopover() {
        hideHoverTimer?.invalidate()
        hideHoverTimer = nil
        // Hovering the popover/pill/word counts as engagement — keep it open.
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
    }

    /// Auto-close a freshly opened popover if the user never moves onto it.
    private func startAutoDismiss() {
        autoDismissTimer?.invalidate()
        autoDismissTimer = Timer.scheduledTimer(withTimeInterval: autoDismissDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePopover() }
        }
    }

    /// Hand keyboard focus back to the field the card was opened over.
    /// Resigning our key window alone isn't enough: the target app (Chromium
    /// especially) doesn't reliably refocus its field, leaving focus nowhere —
    /// dead typing, degraded AX answers, lost selections. The observed element
    /// (captured at genuine focus-change time) is the real field; the rephrase
    /// element can be Chromium's degraded whole-web-area answer. Only called
    /// for keyboard-driven closes — after an outside click the user has chosen
    /// a new focus target, and yanking it back would be worse than the bug.
    private func restoreFieldFocus() {
        guard let element = observedElement ?? rephraseElement else { return }
        // Browser/Electron hosts: forcing kAXFocusedAttribute focuses a WRAPPER
        // node (an AXGroup), and once blurred they don't refocus on their own —
        // the only thing Chromium reliably refocuses from is a real click. So:
        // click where the selection/caret was (warping the cursor there and
        // straight back), then put the selection range back via AX.
        if let pid = AX.pid(of: element),
           let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
           Self.browserBundleIDs.contains(bundleID) {
            // Chromium preserves document.activeElement across window blur —
            // the field is still the active DOM node; what's missing is the
            // browser window's KEY status. Re-activating the app restores it
            // without any geometry games (a synthesized click at remembered
            // coordinates kept hitting the wrong element in Gmail, where the
            // degraded "field" is the whole page).
            Log.debug(.ax, "focus restore via app activation", ["app": bundleID])
            NSRunningApplication(processIdentifier: pid)?.activate()
            return
        }
        let box = AXBox(element: element)
        AXReader.queue.async {
            Log.debug(.ax, "restoring focus", ["target": AXReader.describe(box.element)])
            AXUIElementSetAttributeValue(box.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
    }

    private func closePopover() {
        if let down = lastOutsideMouseDown, popoverMode != .none {
            Log.info(.perf, "close begins", [
                "msSinceClick": Int(Date().timeIntervalSince(down) * 1000),
            ])
        }
        // Both cards live in the morph surface; keep detection quiet while the
        // exit animation renders.
        quietForCloseAnimation()
        let wasRephrase = popoverMode == .rephrase
        morphPanel.hideCard()
        popoverPanel.orderOut(nil)
        popoverPanel.level = .statusBar   // undo any sandbox level bump
        activeWord = nil
        hoveredID = nil
        popoverMode = .none
        autoDismissTimer?.invalidate()
        autoDismissTimer = nil
        // Keep the pill so the blob morphs back to it (the selection is still
        // there); the rewrite target is dropped since the card is gone.
        if wasRephrase { rewriteTarget = nil }
    }

    // MARK: - Rephrase (selection pill)

    /// Recompute the pill from the current selection (debounced off selection
    /// changes so we don't run JS on every caret move).
    private func scheduleSelectionUpdate(after delay: TimeInterval = 0.15) {
        selectionChangeGen += 1
        selectionDebounce?.invalidate()
        selectionDebounce = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateSelectionPill() }
        }
    }

    private func updateSelectionPill() {
        // Mid close-fade: this runs a burst of AX round-trips that would block
        // the main thread and freeze the animation — come back after it.
        if Date() < overlayQuietUntil {
            scheduleSelectionUpdate(after: overlayQuietUntil.timeIntervalSinceNow + 0.05)
            return
        }
        // Mid drag-select: every selection-changed fires one of these, and each
        // is a 60-300ms AX burst against an app busy extending its selection —
        // which made selecting itself feel heavy. The pill can wait for mouse-up.
        if NSEvent.pressedMouseButtons & 1 != 0 {
            scheduleSelectionUpdate(after: 0.2)
            return
        }
        guard enabled, settingsPopover?.isShown != true, !frontmostIsSelf(), !isBlockedApp() else {
            selectionAppliedGen = selectionChangeGen
            hidePill(); return
        }

        // Still typing: stay out of the way and come back when they pause.
        let sinceTyping = Date().timeIntervalSince(lastTypedAt)
        if sinceTyping < typingQuiet {
            if popoverMode == .none { hidePill() }
            scheduleSelectionUpdate(after: typingQuiet - sinceTyping)
            return
        }

        // The geometry burst (selection bounds, marker bounds, per-char rects —
        // each one an IPC round-trip) runs off the main thread; only the
        // finished values come back to be turned into a pill.
        guard !selReadInFlight else { return }
        selReadInFlight = true
        let readGen = selectionChangeGen
        let hostIsBrowser = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            .map { BrowserBridge.appNames[$0] != nil } ?? false
        let webAreaCache = cachedWebArea.map { (AXBox(element: $0.element), $0.isWeb) }
        AXReader.queue.async { [weak self] in
            let read = AXReader.readSelection(browserHost: hostIsBrowser,
                                              cachedWebArea: webAreaCache)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.selReadInFlight = false
                    self.selectionAppliedGen = readGen
                    self.applySelectionPill(read)
                }
            }
        }
    }

    /// The decision half of a selection update, on the main thread, from the
    /// background read's raw values.
    private func applySelectionPill(_ read: SelectionRead?) {
        guard enabled, settingsPopover?.isShown != true, !frontmostIsSelf(), !isBlockedApp(),
              let read else {
            if pendingHotkeyOpen != nil {
                pendingHotkeyOpen = nil
                // Keyboard close→reopen in Chromium: focus reporting degrades
                // right after our card closes, but the capture is still good.
                if let at = rephraseCapturedAt, Date().timeIntervalSince(at) < 60,
                   rephraseText != nil, enabled, !frontmostIsSelf(), !isBlockedApp(),
                   popoverMode == .none {
                    Log.debug(.action, "hotkey open from recent capture", ["reason": "no editable focus"])
                    showRephrase()
                    return
                }
                Log.debug(.action, "hotkey open dropped", ["reason": "no editable focus"])
            }
            // Selecting a sentence in an email you're reading isn't an invitation
            // to rewrite it — and we couldn't write the result back anyway.
            hidePillOnly(); return
        }
        let element = read.element.element
        let fieldBox = toCocoa(read.axFrame)
        let appName = browserAppName(for: element)
        activeAdapter = AppAdapters.adapter(for: element)

        // No rephrase pill on browser chrome (address bar etc.) either.
        if appName != nil, read.inWebArea != true { hidePillOnly(); return }
        if let inWeb = read.inWebArea { cachedWebArea = (element, inWeb) }

        var text: String?
        var selRect: CGRect?
        var geoSource = "none"
        var nativeRange: NSRange?
        // Real selection vs. a bare caret — only a selection is worth warming
        // models for (a focused field alone isn't a signal the card is next).
        var hasSelection = false
        // Select-all: the only case where the element's own box is a truthful
        // answer to "where is the selection", rather than Chromium's stand-in.
        var selectionSpansField = false
        /// Height of one line in this field, when we could measure it.
        var lineHeight: CGFloat?
        // Write-back route: the browser DOM path (needs Automation) when it
        // succeeds, otherwise native AX write-back (set below to nil on fallback).
        var writeAppName = appName

        // AX first, always. The browser's DOM answer is better (exact rects, and
        // a write-back route that Chromium honours) but it costs an Apple Event,
        // so it can't be on the path that decides whether to draw the pill —
        // `refineFromDOM` below fetches it off-main and refines what we drew.
        if let t = read.selectedText,
           !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let selRange = read.selectedRange, selRange.length > 0 {
            // AX fallback — works for native fields AND browsers that don't grant
            // Automation / aren't contentEditable. Write back via AX (native
            // route) — unless the element is Chromium's degraded web-area
            // answer, which can't take an AX write: keep the browser DOM route.
            if !read.degradedWebArea { writeAppName = nil }
            // Selection geometry, best effort: index-based range bounds → text-
            // marker bounds (the VoiceOver channel — works in Chromium/Electron
            // where index bounds fail) → first-character bounds. Never the mouse:
            // a keyboard-made selection has nothing to do with where the cursor
            // happens to rest.
            if let r = lineRect(read.selectionBounds, fieldBox) {
                selRect = r; geoSource = "selectionBounds"
            } else if let r = lineRect(read.markerBounds, fieldBox) {
                selRect = r; geoSource = "markerBounds"
            } else if let r = lineRect(read.firstCharBounds, fieldBox) {
                selRect = r; geoSource = "firstCharBounds"
            }
            // One character's height is one line's height — the yardstick for
            // telling a selection that wraps from one that doesn't. A union rect
            // can't answer that on its own: a tall one might be three lines or
            // one line in a large font.
            lineHeight = lineRect(read.firstCharBounds, fieldBox)?.height
            let length = (read.fullValue as NSString?)?.length ?? 0
            selectionSpansField = selRange.location == 0
                && selRange.location + selRange.length >= length && length > 0
            // The reader fetches the range and the value as separate IPC calls;
            // typing in between can leave the range past the value's end, and
            // NSString.substring throws (this crashed the app mid-typing).
            let full = (read.fullValue ?? "") as NSString
            let rangeFitsValue = selRange.location >= 0
                && selRange.location + selRange.length <= full.length
            if t.contains("\n"), !read.degradedWebArea, rangeFitsValue {
                // Multi-line: expand to whole sentence(s). (Not for a degraded
                // web area: its "value" is the whole page, so expansion would
                // pull in page text that isn't the field's.)
                let expanded = sentenceRange(covering: selRange, in: full)
                if expanded.location >= 0, expanded.location + expanded.length <= full.length {
                    text = full.substring(with: expanded)
                    nativeRange = expanded
                } else {
                    text = t
                    nativeRange = selRange
                }
            } else {
                text = t
                nativeRange = selRange
            }
            hasSelection = true
        } else if read.selectedRange?.length == 0,
                  let full = read.fullValue,
                  !full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Nothing selected — sit beside the caret's own line and act on the
            // sentence around it. The caret's *marker* range is what yields a
            // real rect in Chromium (index-based bounds come back as an empty
            // box there), which is what makes this work in Gmail and Slack.
            writeAppName = nil
            let ns = full as NSString
            let caret = min(max(read.selectedRange?.location ?? 0, 0), ns.length)
            let expanded = sentenceRange(covering: NSRange(location: caret, length: 0), in: ns)
            // Same defensive clamp as above: a stale sentence range past the
            // value's end must degrade gracefully, not throw.
            guard expanded.location >= 0,
                  expanded.location + expanded.length <= ns.length else {
                hidePillOnly(); return
            }
            text = ns.substring(with: expanded)
            nativeRange = expanded
            if let r = lineRect(read.markerBounds, fieldBox) {
                selRect = r; geoSource = "markerBounds(caret)"
            } else if let r = lineRect(read.caretBounds, fieldBox) {
                selRect = r; geoSource = "caretBounds"
            }
        }

        // Chromium answers the *same* geometry query intermittently with the
        // element's own box instead of the line. Those answers are filtered out
        // above, so hold the last believable position through them — a marker
        // that blinks away every few queries is worse than one that lags a beat.
        if let good = selRect {
            lastAnchor = (element, good)
        } else if let last = lastAnchor, CFEqual(last.element, element) {
            selRect = last.rect
            geoSource = "lastAnchor"
        } else if selectionSpansField {
            // Last resort for a select-all with no usable geometry and nothing
            // cached: hang a capsule from the field's first line, where the
            // selection certainly starts — sized by the selection's own line
            // count. A flat 96px cap put the marker ~80px below a single-line
            // selection, which read as plain misplacement.
            let lines = CGFloat(max(1, (text ?? "").components(separatedBy: "\n").count))
            let lineH = lineHeight ?? 18
            let height = min(fieldBox.height - 4, min(lines * lineH + 4, 96))
            selRect = CGRect(x: fieldBox.minX, y: fieldBox.maxY - height,
                             width: fieldBox.width, height: height)
            geoSource = "spansField(\(Int(lines)) lines)"
        }

        guard let target = text, let r = selRect,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isInsideField(r, fieldBox) else {
            // ⌘` must not depend on the pill's geometry: if there's text to act
            // on (selection or the caret's sentence), open the card anyway —
            // anchored at the mouse, since there's no believable rect to hang
            // it from.
            if let pressed = pendingHotkeyOpen,
               Date().timeIntervalSince(pressed) < 1.0,
               let target = text,
               !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                pendingHotkeyOpen = nil
                rephraseText = target
                rephraseAppName = writeAppName
                rephraseElement = element
                rephraseRange = nativeRange
                rephraseCapturedAt = Date()
                rephraseFieldBox = fieldBox
                focusClickRect = selRect.flatMap { isInsideField($0, fieldBox) ? $0 : nil }
                    ?? CGRect(x: fieldBox.midX - 2, y: fieldBox.midY - 2, width: 4, height: 4)
                showRephrase()
                return
            }
            // Chromium's first geometry answer after a focus change is often the
            // junk box, and there's no cached anchor yet to fall back on. One
            // retry turns "no pill until you move the caret" into a brief wait.
            if text != nil, selRect == nil, !retriedAnchor {
                retriedAnchor = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.updateSelectionPill()
                }
            }
            hidePillOnly(); return
        }
        retriedAnchor = false

        rephraseText = target
        rephraseAppName = writeAppName
        rephraseElement = element
        rephraseRange = nativeRange
        rephraseCapturedAt = Date()
        rephraseFieldBox = fieldBox
        focusClickRect = r   // validated inside the field above

        // Pill in the field's left margin, centred on the *first* line of the
        // selection — anchoring to its middle would push the pill halfway down
        // a multi-line selection, far from where the eye is. A selection grows
        // it into a capsule so it reads as acting on a passage rather than
        // marking a spot. Clamped into the field so a partly-scrolled selection
        // doesn't strand it outside.
        Log.debug(.ui, "pill geometry", [
            "source": geoSource,
            "final": NSStringFromRect(r),
            "field": NSStringFromRect(fieldBox),
            "selBounds": read.selectionBounds.map(NSStringFromRect) ?? "nil",
            "marker": read.markerBounds.map(NSStringFromRect) ?? "nil",
            "firstChar": read.firstCharBounds.map(NSStringFromRect) ?? "nil",
            "caret": read.caretBounds.map(NSStringFromRect) ?? "nil",
            "hasSelection": hasSelection,
            "range": read.selectedRange.map { "\($0.location)+\($0.length)" } ?? "nil",
        ])
        showPill(at: r, in: fieldBox, hasSelection: hasSelection, lineHeight: lineHeight)

        // ⌘` was pressed while the selection was still being read — deliver the
        // card it asked for now that the pill (and rephrase state) exist.
        if let pressed = pendingHotkeyOpen {
            pendingHotkeyOpen = nil
            if Date().timeIntervalSince(pressed) < 1.0, popoverMode == .none {
                showRephrase()
                return
            }
        }
        if let appName, hasSelection {
            refineSelectionFromDOM(appName: appName, element: element,
                                   fieldBox: fieldBox, axText: target)
        }

        // A selection means the card is likely next — spawn any cold task
        // servers now so their models are loading before the user hovers.
        guard hasSelection else { return }
        _ = server(for: .compose)
        if !usesLanguageTool { _ = server(for: .grammar) }
    }

    /// Hovering the pill opens the card after a short dwell, so brushing past it
    /// with the cursor doesn't fire it. Applies to the caret pill too, not just
    /// a selection — note the card takes key focus when it opens, so resting the
    /// pointer on the pill mid-sentence will interrupt typing.
    private func startPillDwell() {
        cancelPillDwell()
        pillDwell = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pillRect != nil, self.popoverMode != .rephrase else { return }
                self.showRephrase(takeKey: false)
            }
        }
    }

    private func cancelPillDwell() {
        pillDwell?.invalidate()
        pillDwell = nil
    }

    /// A changed-word range plus the sentence it belongs to, waiting to be
    /// turned into a screen rect by whichever geometry source answers.
    struct Pending { let range: NSRange; let original: String; let corrected: String }

    /// Highlight rects straight from the Accessibility API, a line at a time.
    /// AXBoundsForRange unions a multi-line range into one giant box, so ranges
    /// are split at newlines first.
    private func axWords(for pendings: [Pending], in ns: NSString,
                         element: AXUIElement, fieldBox: CGRect) -> [FlaggedWord] {
        var words: [FlaggedWord] = []
        var unmeasured: [(NSRange, Pending, NSRange)] = []
        for p in pendings {
            let sentence = ns.range(of: p.original)
            for sub in Self.splitAtNewlines(p.range, in: ns) {
                let rect = screenRect(for: sub, in: element)
                if let rect, isSaneRect(rect, in: fieldBox) {
                    words.append(FlaggedWord(rect: rect, original: p.original,
                                             corrected: p.corrected,
                                             range: sentence.location != NSNotFound ? sentence : nil,
                                             sentenceID: p.original))
                } else {
                    unmeasured.append((sub, p, sentence))
                }
            }
        }
        // Everything AXBoundsForRange couldn't answer, measured in ONE selection
        // session — save the caret once, walk the ranges, restore once. Doing it
        // per range interleaved six saves and restores, and the last restore
        // lost its race against Slack's own updates.
        //
        // Model the layout for live squiggles. It only *reads* the caret to
        // calibrate; it never moves it. The exact selection-measurement was
        // more accurate but momentarily hijacked the user's cursor as they
        // wrote, which isn't a trade worth making for a squiggle they'll look
        // at, not act on.
        for (sub, p, sentence) in unmeasured {
            for rect in modelledRects(for: sub, in: ns, element: element, fieldBox: fieldBox) {
                words.append(FlaggedWord(rect: rect, original: p.original,
                                         corrected: p.corrected,
                                         range: sentence.location != NSNotFound ? sentence : nil,
                                         sentenceID: p.original))
            }
        }
        return words
    }

    /// Last resort for apps that expose text but no per-character geometry —
    /// Electron ones, Slack above all: AXBoundsForRange answers with an empty
    /// rect, and the line queries call a visibly wrapped message a single line.
    /// The layout is modelled instead, from the text block's frame and the font
    /// size the app does report. Cached per element and text so a re-render
    /// doesn't lay the message out again.
    private func modelledRects(for range: NSRange, in ns: NSString,
                               element: AXUIElement, fieldBox: CGRect) -> [CGRect] {
        let text = ns as String
        let sameField = modelledLayout.map { CFEqual($0.element, element) && $0.text == text } ?? false
        if !sameField {
            modelledLayout = nil
            guard let parts = modelParagraphs(text: ns, element: element) else { return [] }
            modelledLayout = (element, text, parts)
            Log.debug(.detect, "modelling layout for an app without range geometry", [
                "paragraphs": parts.count,
                "font": parts.first?.font.fontName ?? "?",
                "size": parts.first?.font.pointSize ?? 0,
                "blockWidth": Int(parts.first?.block.width ?? 0),
                "blockHeight": Int(parts.first?.block.height ?? 0),
            ])
        }
        guard let layout = modelledLayout else { return [] }
        // Each paragraph is laid out in its own block; a range is drawn in the
        // paragraph(s) it overlaps, with indices made local to that paragraph.
        var rects: [CGRect] = []
        for part in layout.parts {
            let partRange = NSRange(location: part.offset, length: (part.text as NSString).length)
            let hit = NSIntersectionRange(range, partRange)
            guard hit.length > 0 else { continue }
            let local = NSRange(location: hit.location - part.offset, length: hit.length)
            rects += TextLayout.rects(for: local, in: part.text, block: part.block, font: part.font)
        }
        return rects.map(toCocoa).filter { isSaneRect($0, in: fieldBox) }
    }

    /// Pair each non-empty paragraph of the field's text with the static-text
    /// block the app rendered it in (Slack: one per paragraph; blank lines have
    /// none). Nil when they can't be matched up or a layout is implausible —
    /// drawing nothing beats drawing squiggles on the wrong line.
    private func modelParagraphs(text ns: NSString, element: AXUIElement) -> [ModelledParagraph]? {
        let size = AX.fontSize(element) ?? 13
        let blocks = AX.textBlocks(element).compactMap { b -> (String, CGRect)? in
            guard let f = AX.frame(b) else { return nil }
            return (AX.string(b, kAXValueAttribute) ?? "", f)
        }
        guard !blocks.isEmpty else { return nil }

        // Paragraphs with their UTF-16 offsets.
        var paragraphs: [(offset: Int, text: String)] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: [.byParagraphs]) { sub, r, _, _ in
            if let sub, !sub.trimmingCharacters(in: .whitespaces).isEmpty {
                paragraphs.append((r.location, sub))
            }
        }
        // One paragraph and one block: the original single-block model (the
        // block's own value may differ in whitespace, which doesn't matter).
        let pairs: [(offset: Int, text: String, block: CGRect)]
        if paragraphs.count == 1, blocks.count == 1 {
            pairs = [(paragraphs[0].offset, paragraphs[0].text, blocks[0].1)]
        } else {
            // Match in order by content, so an unrendered/extra block is skipped
            // rather than shifting every paragraph onto its neighbour's line.
            // A link or formatting splits a paragraph into several runs: join
            // consecutive runs until they spell the paragraph, and use their
            // combined box.
            var out: [(Int, String, CGRect)] = []
            var bi = 0
            let norm = { (s: String) in s.filter { !$0.isWhitespace } }
            var matchedAll = true
            for p in paragraphs {
                let want = norm(p.text)
                var found: CGRect?
                var start = bi
                while start < blocks.count, found == nil {
                    var acc = ""
                    var box = CGRect.null
                    var k = start
                    while k < blocks.count, acc.count < want.count {
                        acc += norm(blocks[k].0)
                        box = box.union(blocks[k].1)
                        k += 1
                    }
                    if acc == want { found = box; bi = k } else { start += 1 }
                }
                guard let box = found else { matchedAll = false; break }
                out.append((p.offset, p.text, box))
            }
            if matchedAll {
                pairs = out
            } else if paragraphs.count == 1 {
                pairs = [(paragraphs[0].offset, paragraphs[0].text, blocks[0].1)]
            } else {
                Log.debug(.detect, "modelled layout skipped", [
                    "reason": "paragraphs don't match the rendered text runs",
                    "paragraphs": paragraphs.count, "runs": blocks.count,
                ])
                return nil
            }
        }

        var parts: [ModelledParagraph] = []
        for pair in pairs {
            let font = TextLayout.calibratedFont(text: pair.text, block: pair.block, fontSize: size)
            guard TextLayout.plausible(text: pair.text, block: pair.block, font: font) else {
                Log.debug(.detect, "modelled layout rejected", [
                    "reason": "block height doesn't match the text laid out in it",
                    "blockWidth": Int(pair.block.width), "blockHeight": Int(pair.block.height),
                    "modelledHeight": Int(TextLayout.modelledHeight(text: pair.text, block: pair.block,
                                                                    font: font)),
                    "font": font.fontName, "fontSize": size, "chars": pair.text.count,
                    "paragraphs": pairs.count,
                ])
                return nil
            }
            // No size search: fitting the size to the end caret over-fits, and a
            // trailing space re-fits and slides the whole line. With Slack's real
            // font (Lato) at the reported size, laid out from the block's exact
            // origin, the model is right on its own.
            parts.append(ModelledParagraph(offset: pair.offset, text: pair.text,
                                           block: pair.block, font: font))
        }
        return parts
    }

    /// Place the pill beside `r` — a selection grows it into a capsule spanning
    /// the passage; a bare caret keeps the disc, centred on its line. Clamped
    /// into the field so a partly-scrolled selection doesn't strand it outside.
    private func showPill(at r: CGRect, in fieldBox: CGRect, hasSelection: Bool,
                          lineHeight: CGFloat? = nil) {
        let width: CGFloat = 16
        // Only a selection that actually wraps gets a capsule. One line — however
        // many words — is the same disc as the caret, so the marker changes shape
        // when the selection changes shape, not merely when one exists.
        let line = lineHeight ?? r.height
        let wraps = hasSelection && r.height > line * 1.5
        let height = wraps ? min(r.height, fieldBox.height - 4) : width
        let anchorY = wraps ? r.midY : r.maxY - min(r.height, line) / 2
        // Clamp to the display the field is on, not to x=2. A screen left of the
        // primary has negative coordinates, and a hardcoded floor drags the pill
        // — and the card that anchors to it — onto the primary screen.
        let screen = NSScreen.screens.first { $0.frame.intersects(fieldBox) }
            ?? NSScreen.screens.first { $0.frame.contains(NSPoint(x: fieldBox.midX, y: fieldBox.midY)) }
        let leftEdge = (screen?.visibleFrame.minX ?? 0) + 2
        let x = max(leftEdge, fieldBox.minX - width - 4)
        // Cocoa is bottom-left origin, so a positive (downward) nudge subtracts.
        let y = min(max(anchorY - height / 2 - activeAdapter.pillNudge, fieldBox.minY + 2),
                    max(fieldBox.minY + 2, fieldBox.maxY - height - 2))
        let pill = CGRect(x: x, y: y, width: width, height: height)
        pillRect = pill
        lastPillAnchor = pill
        pillOnSelection = hasSelection
        morphPanel.showPill(at: pill, state: pillState())
    }

    /// Ask the page where the selection actually is, off the main thread, and
    /// adjust the pill once it answers. The DOM's rects are exact where
    /// Chromium's AX geometry is guesswork, and its write-back route (execCommand)
    /// is the one the editor's own model notices — but neither is worth blocking
    /// the main thread for, so we draw from AX first and correct ourselves here.
    private func refineSelectionFromDOM(appName: String, element: AXUIElement,
                                        fieldBox: CGRect, axText: String) {
        browser.selection(appName: appName) { [weak self] sel in
            guard let self, let sel, self.pillRect != nil,
                  self.popoverMode != .rephrase,       // don't move a card's anchor
                  AX.focusedElement().map({ CFEqual($0, element) }) == true,
                  // The user may have selected something else in the meantime.
                  AX.string(element, kAXSelectedTextAttribute) == axText else { return }
            let rect = CGRect(x: fieldBox.minX + sel.x, y: fieldBox.maxY - sel.y - sel.height,
                              width: sel.width, height: sel.height)
            guard self.isInsideField(rect, fieldBox) else { return }
            self.rephraseText = (sel.multiline && !sel.sentence.isEmpty) ? sel.sentence : sel.text
            self.rephraseAppName = appName          // write back through the DOM
            self.rephraseRange = nil
            self.showPill(at: rect, in: fieldBox, hasSelection: true)
        }
    }

    /// Hide just the pill — never the card. Detection/selection failures call
    /// this: a failed pill read must not close a card the user is looking at
    /// (typing right before ⌘` degraded the read and closed the card ~0.6s in).
    private func hidePillOnly() {
        cancelPillDwell()
        pillOnSelection = false
        guard pillRect != nil else { return }
        pillRect = nil
        morphPanel.hidePill()
    }

    private func hidePill() {
        cancelPillDwell()
        pillOnSelection = false
        // Card teardown FIRST, before the pill guard: a card opened without a
        // pill (⌘` cache rescue) left this stuck in .rephrase forever — every
        // subsequent ⌘` hit "already open → close", which no-oped here.
        if popoverMode == .rephrase {
            quietForCloseAnimation()
            morphPanel.hideCard()
            restoreFieldFocus()
            popoverPanel.orderOut(nil)
            popoverPanel.level = .statusBar   // undo any sandbox level bump
            popoverMode = .none
        }
        guard pillRect != nil else { return }
        pillRect = nil
        morphPanel.hidePill()
    }

    private static let styleList: [[String: String]] =
        RewriteStyle.allCases.map { ["id": $0.rawValue, "label": $0.label] }

    /// Open the rewrite card on the selection. React fetches all styles from the
    /// local LLM directly; Swift only supplies the text + LLM URL and applies the
    /// accepted result.
    private func showRephrase(takeKey: Bool = true) {
        guard let text = rephraseText else { return }
        if let el = rephraseElement.map({ AXBox(element: $0) }) {
            let obs = observedElement.map { AXBox(element: $0) }
            AXReader.queue.async {
                Log.debug(.ax, "card opening over", [
                    "rephraseEl": AXReader.describe(el.element),
                    "observedEl": obs.map { AXReader.describe($0.element) } ?? "nil",
                ])
            }
        }
        popoverMode = .rephrase
        rewriteTarget = RewriteTarget(original: text, appName: rephraseAppName,
                                      element: rephraseElement, range: rephraseRange)
        presentRephraseCard(text: text, takeKey: takeKey)
    }

    private func presentRephraseCard(text: String, takeKey: Bool) {
        let routing = cardRouting()
        let models = routing.models
        var payload: [String: Any] = [
            "mode": "rewrite",
            "original": text,
            "result": "",
            "styles": Self.styleList,
            // Rewrites have to carry these over verbatim to be typed back.
            "links": rephraseElement.map { el in
                AX.linkRanges(el, in: text).map { (text as NSString).substring(with: $0) }
            } ?? [],
            "llmUrl": chatURL(for: .compose).absoluteString,
            "llmUrls": routing.urls,
            "llmModels": models,
            "capabilities": routing.caps,
            "ready": composeAvailable(),
            "targetLanguage": targetLanguage,
            "explainFixes": explainFixes,
        ]
        // A shortcut-opened card should come WITH its trigger: if the pill
        // isn't up (cache-rescue or geometry-fallback open), show it at its
        // remembered spot — or derive a disc just left of the selection.
        if pillRect == nil {
            let anchor = lastPillAnchor
                ?? focusClickRect.map {
                    CGRect(x: $0.minX - 20, y: $0.midY - 8, width: 16, height: 16)
                }
            if let anchor {
                pillRect = anchor
                lastPillAnchor = anchor
                morphPanel.showPill(at: anchor, state: pillState())
            }
        }
        // Anchor priority: the live pill; else where the pill last was (so a
        // ⌘`-reopen lands exactly where a hover-open would); else the selection.
        cardAvoidRect = pillRect ?? lastPillAnchor ?? focusClickRect ?? .zero
        openCardWidth = cardWidth
        let rect = cardScreenRect(height: lastCardHeight, avoiding: cardAvoidRect,
                                  fieldBox: rephraseFieldBox)
        morphPanel.showCard(payload, at: rect, takeKey: takeKey)
    }

    /// Messages from the morph surface. `resize` re-places the card at its real
    /// height; everything else is a card action shared with the grammar card.
    private func handleMorphMessage(_ body: [String: Any]) {
        if body["type"] as? String == "morphPerf" {
            Log.info(.perf, "morph animation frames", [
                "phase": body["phase"] as? String ?? "?",
                "frames": (body["frames"] as? NSNumber)?.intValue ?? 0,
                "worstMs": (body["worstMs"] as? NSNumber)?.intValue ?? 0,
                "avgMs": (body["avgMs"] as? NSNumber)?.doubleValue ?? 0,
                "droppedPct": (body["droppedPct"] as? NSNumber)?.intValue ?? 0,
                "renders": (body["renders"] as? NSNumber)?.intValue ?? 0,
                "totalMs": (body["totalMs"] as? NSNumber)?.intValue ?? 0,
            ])
            return
        }
        if body["type"] as? String == "resize" {
            if let height = (body["height"] as? NSNumber)?.doubleValue,
               abs(CGFloat(height) - lastCardHeight) > 0.5 {
                lastCardHeight = CGFloat(height)
                if morphPanel.cardScreenRect != nil {
                    morphPanel.updateCardRect(
                        cardScreenRect(height: lastCardHeight, avoiding: cardAvoidRect,
                                       fieldBox: popoverMode == .rephrase ? rephraseFieldBox : nil,
                                       width: openCardWidth))
                }
            }
            return
        }
        handleWebMessage(body)
    }

    /// Register the global shortcut that opens the rephrase card on the current
    /// selection. Default ⌘` (backtick); overridable via UserDefaults.
    /// JS `KeyboardEvent.code` → macOS virtual key (kVK_*), for the shortcut
    /// recorder in Settings. Covers the keys a shortcut is plausibly bound to.
    private static let jsCodeToVirtualKey: [String: Int] = {
        var m: [String: Int] = [
            "Space": kVK_Space, "Backquote": kVK_ANSI_Grave, "Minus": kVK_ANSI_Minus,
            "Equal": kVK_ANSI_Equal, "BracketLeft": kVK_ANSI_LeftBracket,
            "BracketRight": kVK_ANSI_RightBracket, "Backslash": kVK_ANSI_Backslash,
            "Semicolon": kVK_ANSI_Semicolon, "Quote": kVK_ANSI_Quote,
            "Comma": kVK_ANSI_Comma, "Period": kVK_ANSI_Period, "Slash": kVK_ANSI_Slash,
            "Enter": kVK_Return, "Tab": kVK_Tab,
            "ArrowLeft": kVK_LeftArrow, "ArrowRight": kVK_RightArrow,
            "ArrowUp": kVK_UpArrow, "ArrowDown": kVK_DownArrow,
        ]
        let letters: [String: Int] = [
            "A": kVK_ANSI_A, "B": kVK_ANSI_B, "C": kVK_ANSI_C, "D": kVK_ANSI_D,
            "E": kVK_ANSI_E, "F": kVK_ANSI_F, "G": kVK_ANSI_G, "H": kVK_ANSI_H,
            "I": kVK_ANSI_I, "J": kVK_ANSI_J, "K": kVK_ANSI_K, "L": kVK_ANSI_L,
            "M": kVK_ANSI_M, "N": kVK_ANSI_N, "O": kVK_ANSI_O, "P": kVK_ANSI_P,
            "Q": kVK_ANSI_Q, "R": kVK_ANSI_R, "S": kVK_ANSI_S, "T": kVK_ANSI_T,
            "U": kVK_ANSI_U, "V": kVK_ANSI_V, "W": kVK_ANSI_W, "X": kVK_ANSI_X,
            "Y": kVK_ANSI_Y, "Z": kVK_ANSI_Z,
        ]
        for (k, v) in letters { m["Key\(k)"] = v }
        let digits: [String: Int] = [
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        ]
        for (k, v) in digits { m["Digit\(k)"] = v }
        return m
    }()

    /// A human-readable glyph for the saved shortcut, e.g. "⌘`" or "⌥⇧R".
    private func hotKeyDisplay() -> String {
        let d = UserDefaults.standard
        let code = d.object(forKey: "rephraseHotKeyCode") as? Int ?? kVK_ANSI_Grave
        let mods = d.object(forKey: "rephraseHotKeyModifiers") as? Int ?? cmdKey
        var out = ""
        if mods & controlKey != 0 { out += "⌃" }
        if mods & optionKey != 0 { out += "⌥" }
        if mods & shiftKey != 0 { out += "⇧" }
        if mods & cmdKey != 0 { out += "⌘" }
        out += Self.jsCodeToVirtualKey.first { $0.value == code }?.key
            .replacingOccurrences(of: "Key", with: "")
            .replacingOccurrences(of: "Digit", with: "")
            .replacingOccurrences(of: "Backquote", with: "`")
            .replacingOccurrences(of: "Space", with: "␣") ?? "?"
        return out
    }

    /// Re-bind the rephrase shortcut from the Settings recorder.
    private func setHotKey(code: String, cmd: Bool, shift: Bool, option: Bool, control: Bool) {
        guard let keyCode = Self.jsCodeToVirtualKey[code] else { return }
        var mods = 0
        if cmd { mods |= cmdKey }
        if shift { mods |= shiftKey }
        if option { mods |= optionKey }
        if control { mods |= controlKey }
        guard mods != 0 else { return }   // a shortcut needs at least one modifier
        let d = UserDefaults.standard
        d.set(keyCode, forKey: "rephraseHotKeyCode")
        d.set(mods, forKey: "rephraseHotKeyModifiers")
        // Registration happens on endHotkeyRecording (the recorder is still open
        // and the old hotkey is unregistered while it is).
        Log.info(.app, "rephrase shortcut rebound", ["shortcut": hotKeyDisplay()])
        pushSettingsState()
    }

    private func registerRephraseHotKey() {
        let d = UserDefaults.standard
        let keyCode = UInt32(d.object(forKey: "rephraseHotKeyCode") as? Int ?? kVK_ANSI_Grave)
        let modifiers = UInt32(d.object(forKey: "rephraseHotKeyModifiers") as? Int ?? cmdKey)
        rephraseHotKey = GlobalHotKey(keyCode: keyCode, modifiers: modifiers) { [weak self] in
            MainActor.assumeIsolated { self?.triggerRephraseHotKey() }
        }
        if rephraseHotKey == nil {
            Log.warn(.app, "could not register the rephrase hotkey", ["reason": "another app may own it"])
        }
    }

    /// Claim Tab exactly while a fix card is open.
    private func updateAcceptHotKey() {
        guard !recordingHotKey, !sandboxActive, popoverMode == .grammar, activeWord != nil else {
            acceptHotKey = nil
            return
        }
        guard acceptHotKey == nil else { return }
        acceptHotKey = GlobalHotKey(keyCode: UInt32(kVK_Tab), modifiers: 0) { [weak self] in
            // Async: accepting releases this very hotkey.
            DispatchQueue.main.async { self?.acceptOpenFix() }
        }
    }

    /// Tab over an open fix card: the same as clicking Accept.
    private func acceptOpenFix() {
        guard popoverMode == .grammar, let word = activeWord else { return }
        Log.info(.action, "fix accepted", ["by": "tab"])
        acceptFix(word, text: word.corrected)
    }

    /// Accept the open card's fix, then mark it in the text.
    private func acceptFix(_ word: FlaggedWord, text: String) {
        let element = activeElement, appName = activeBrowserAppName
        applyRewrite(text: text)
        finishRephrase()
        guard let element, !sandboxActive else { return }
        applyDetection([], element: element)
        markWhenLanded([SentenceCorrection(original: word.original, corrected: text)],
                       in: element, appName: appName)
    }

    /// Apply every underlined fix in the field.
    private func acceptAllFixes() {
        guard enabled, !sandboxActive, popoverMode != .rephrase,
              let element = activeElement, !flagged.isEmpty else { return }
        let shown = Set(flagged.map(\.original))
        let fixes = currentCorrections.filter { shown.contains($0.original) }
        let field = AX.string(element, kAXValueAttribute) ?? ""
        guard !fixes.isEmpty, field.hashValue == checkedValueHash else {
            Log.warn(.action, "accept all skipped", ["reason": "field changed since the check"])
            return
        }
        Log.info(.action, "accepting all fixes", ["sentences": fixes.count])
        if popoverMode == .grammar { closePopover() }
        if let appName = activeBrowserAppName {
            for f in fixes {
                browser.replaceText(appName: appName, original: f.original, replacement: f.corrected)
            }
        } else {
            let hunks = TextHunks.planAll(fixes, in: field,
                                          protected: AX.linkRanges(element, in: field))
            guard !hunks.isEmpty else {
                Log.warn(.action, "write-back refused", ["reason": "fixes would break a link"])
                NSSound.beep()
                return
            }
            write(hunks, to: element, fieldBefore: field)
        }
        applyDetection([], element: element)
        lastSignature = ""       // the text changed — re-evaluate next tick
        checkedValueHash = 0
        markWhenLanded(fixes, in: element, appName: activeBrowserAppName)
    }

    private func clearAccepted() {
        acceptedField = nil
        view.show(accepted: [])
    }

    /// Show the corrected words in green once the fixes are really in the text and
    /// it has stopped moving: writing takes a moment in some apps, and a mark put
    /// down earlier would sit beside its word. Nothing shows if they never land.
    private func markWhenLanded(_ fixes: [SentenceCorrection], in element: AXUIElement, appName: String?) {
        clearAccepted()
        if acceptedSentences.count > 500 { acceptedSentences = [] }
        for fix in fixes {
            for s in LLMClient.sentences(in: fix.corrected) { acceptedSentences.insert(Typist.normalized(s)) }
        }
        acceptNumber += 1
        let number = acceptNumber
        let box = AXBox(element: element)
        let wanted = fixes.map { Typist.normalized($0.corrected) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var last: String?, same = 0
            for _ in 0..<130 {   // about 4 seconds
                usleep(30_000)
                let value = AX.string(box.element, kAXValueAttribute) ?? ""
                same = value == last ? same + 1 : 0
                last = value
                guard same >= 3 else { continue }
                let text = Typist.normalized(value)
                guard wanted.allSatisfy(text.contains) else { continue }
                DispatchQueue.main.async {
                    guard let self, self.acceptNumber == number else { return }
                    guard let appName else {
                        self.markLanded(fixes, value: value, text: value, element: box.element, appName: nil)
                        return
                    }
                    self.browser.focusedText(appName: appName) { [weak self] dom in
                        guard let self, self.acceptNumber == number else { return }
                        self.markLanded(fixes, value: value, text: dom ?? value,
                                        element: box.element, appName: dom == nil ? nil : appName)
                    }
                }
                return
            }
            Log.info(.action, "accepted fixes not marked", ["reason": "not seen in the text"])
        }
    }

    private func markLanded(_ fixes: [SentenceCorrection], value: String, text: String,
                            element: AXUIElement, appName: String?) {
        guard let frame = AX.frame(element) else { return }
        let fieldBox = toCocoa(frame), ns = text as NSString
        // Editors curl quotes as they go in; same length, so offsets still hold.
        func plain(_ s: String) -> NSString {
            var out = s
            for (curly, straight) in [("\u{2018}", "'"), ("\u{2019}", "'"),
                                      ("\u{201C}", "\""), ("\u{201D}", "\"")] {
                out = out.replacingOccurrences(of: curly, with: straight)
            }
            return out as NSString
        }
        let field = plain(text)
        let pendings = fixes.flatMap { fix -> [Pending] in
            let at = field.range(of: plain(fix.corrected) as String)
            guard at.location != NSNotFound else { return [] }
            return WordDiff.changedRanges(original: fix.corrected, corrected: fix.original).map {
                Pending(range: NSRange(location: at.location + $0.location, length: $0.length),
                        original: ns.substring(with: at), corrected: fix.corrected)
            }
        }
        guard !pendings.isEmpty else { return }
        let show: ([CGRect]) -> Void = { [weak self] rects in
            guard let self, !rects.isEmpty,
                  AX.string(element, kAXValueAttribute) == value, AX.frame(element) == frame else { return }
            Log.info(.action, "accepted fixes marked", ["words": rects.count])
            self.acceptedField = (value.hashValue, frame)
            let offset = self.window.frame.origin
            self.view.show(accepted: rects.map { $0.offsetBy(dx: -offset.x, dy: -offset.y) })
        }
        let number = acceptNumber
        guard let appName else {
            show(axWords(for: pendings, in: ns, element: element, fieldBox: fieldBox).map(\.rect))
            return
        }
        browser.rects(appName: appName, ranges: pendings.map { ($0.range.location, $0.range.length) }) {
            [weak self] raw in
            guard let self, self.acceptNumber == number else { return }
            show((raw ?? []).map {
                CGRect(x: fieldBox.minX + $0.x, y: fieldBox.maxY - $0.y - $0.height,
                       width: $0.width, height: $0.height)
            }.filter { self.isSaneRect($0, in: fieldBox) })
        }
    }

    /// Make several edits in one field, last first so earlier offsets stay valid,
    /// and put the caret back where the user had it.
    private func write(_ hunks: [TextHunks.Hunk], to element: AXUIElement, fieldBefore: String) {
        let expected = TextHunks.apply(hunks, to: fieldBefore)
        let caret = AX.selectedRange(element).map { TextHunks.moved($0.location + $0.length, by: hunks) }
            ?? (expected as NSString).length
        let typist = Typist(element: element)
        DispatchQueue.global(qos: .userInitiated).async {
            guard typist.value() == fieldBefore else {
                Log.warn(.action, "write-back abandoned", ["reason": "field changed meanwhile"])
                return
            }
            var left = hunks
            while let h = left.last, typist.write(h.range, h.replacement) { left.removeLast() }
            if !left.isEmpty {
                // Electron ignores accessibility writes: type the rest instead.
                Log.info(.action, "write-back falling back to typing", ["edits": left.count])
                let now = typist.value()
                guard typist.waitForModifiersUp(), typist.value() == now else {
                    Log.warn(.action, "write-back abandoned", ["reason": "keys held or field changed"])
                    return
                }
                for h in left.reversed() { typist.replace(h.range, with: h.replacement) }
            }
            typist.pinSelection(NSRange(location: caret, length: 0))
            typist.verifyAndRepair(expected: expected, caret: caret)
        }
    }

    /// Hotkey pressed: toggle the rephrase card for the current selection.
    private func triggerRephraseHotKey() {
        Log.debug(.action, "rephrase hotkey", [
            "mode": String(describing: popoverMode),
            "pill": pillRect != nil, "text": rephraseText != nil,
            "selInFlight": selReadInFlight,
        ])
        if popoverMode == .rephrase { hidePill(); return }   // already open → close
        // A squiggle's hover card is incidental; the shortcut is explicit — swap.
        if popoverMode == .grammar { closePopover() }
        guard enabled, popoverMode == .none else { return }

        // Onboarding sandbox: open the real card over our own textarea (⌘` or the
        // pill both route here).
        if sandboxActive { openSandboxCard(); return }

        // The selection state is computed asynchronously (the AX reads live on
        // a background queue), so the card can't open synchronously here. If a
        // selection is already known, open now; otherwise ask for a fresh read
        // and let applySelectionPill open the card the moment it lands.
        // Explicit keystroke = explicit intent: skip the typing-quiet delay.
        lastTypedAt = .distantPast
        let recentCapture = rephraseCapturedAt.map { Date().timeIntervalSince($0) < 60 } ?? false
        let selectionFresh = selectionAppliedGen == selectionChangeGen && !selReadInFlight
        let fastPath = selectionFresh && rephraseText != nil && (pillRect != nil || recentCapture)
        Log.debug(.action, "hotkey open branch", [
            "fastPath": fastPath,
            "selectionFresh": selectionFresh,
            "recentCapture": recentCapture,
            "pill": pillRect.map(NSStringFromRect) ?? "nil",
            "lastAnchor": lastPillAnchor.map(NSStringFromRect) ?? "nil",
        ])
        if fastPath {
            // No auto-dismiss: the user asked for this card with a keystroke and
            // may never bring the mouse near it. Esc, ⌘` again, or moving the
            // selection all close it.
            showRephrase()
        } else {
            pendingHotkeyOpen = Date()
            selectionDebounce?.invalidate()   // read now, not after the debounce
            updateSelectionPill()
        }
    }

    /// Open the real rephrase card over the onboarding sandbox textarea, sourcing
    /// its text + rect from the webview DOM (AX can't see our own webview). Driven
    /// by ⌘` or hovering the sandbox pill. Stays open until the user acts.
    private func openSandboxCard() {
        guard popoverMode == .none else { return }
        settingsPopover?.sandboxField { [weak self] text, rect in
            guard let self, self.sandboxActive, self.popoverMode == .none else { return }
            self.rephraseText = text
            self.rephraseAppName = nil
            self.rephraseElement = nil
            self.rephraseRange = nil
            self.pillRect = rect
            // The onboarding panel is key at .statusBar; lift the card above it so
            // it never renders behind the onboarding window.
            self.popoverPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            self.showRephrase()
        }
    }

    /// Open the real grammar card for a scripted sandbox mistake (original →
    /// corrected), anchored at the squiggle's screen rect. Accept writes back via
    /// the DOM bridge (`applyRewrite` → sandbox path).
    private func openSandboxGrammarCard(original: String, corrected: String, rect: CGRect) {
        guard popoverMode == .none else { return }
        popoverMode = .grammar
        activeWord = FlaggedWord(rect: rect, original: original, corrected: corrected,
                                 range: nil, sentenceID: original)
        rewriteTarget = RewriteTarget(original: original, appName: nil, element: nil, range: nil)
        let routing = cardRouting()
        popoverPanel.setCard([
            "mode": "grammar",
            "original": original,
            "result": corrected,
            "styles": [],
            "llmUrl": chatURL(for: .compose).absoluteString,
            "llmUrls": routing.urls,
            "llmModels": routing.models,
            "capabilities": routing.caps,
            "ready": composeAvailable(),
            "targetLanguage": targetLanguage,
            "explainFixes": explainFixes,
        ])
        popoverPanel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        popoverPanel.present(avoiding: rect)
    }

    /// Write `text` into the current target (browser DOM or native AX).
    private func applyRewrite(text: String) {
        guard !text.isEmpty else { return }
        // Sandbox writes back through the DOM (the textarea is uncontrolled, so it
        // sticks) rather than AX, and tells the sandbox UI to tick its checkmark.
        if sandboxActive {
            settingsPopover?.setSandboxField(text)
            settingsPopover?.notifySandboxApplied(text)
            return
        }
        guard let target = rewriteTarget else { return }
        if let appName = target.appName {
            browser.replaceText(appName: appName, original: target.original, replacement: text)
        } else if let element = target.element {
            Log.debug(.action, "ax write-back begins", [
                "range": target.range.map { "\($0.location)+\($0.length)" } ?? "nil",
                "original": String(target.original.prefix(60)),
                "replacement": String(text.prefix(60)),
                "valueBefore": String((AX.string(element, kAXValueAttribute) ?? "").prefix(120)),
            ])
            // Mark the text to replace. Electron applies a selection write
            // asynchronously, so wait until the field reports the range we asked
            // for before doing anything that depends on it — otherwise the paste
            // fallback runs against the OLD selection and is abandoned.
            var selectionSet = true
            if let range = target.range {
                var cf = CFRange(location: range.location, length: range.length)
                if let axRange = AXValueCreate(.cfRange, &cf) {
                    AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange)
                    selectionSet = false
                    for _ in 0..<25 {
                        if let now = AX.selectedRange(element),
                           now.location == range.location, now.length == range.length {
                            selectionSet = true; break
                        }
                        usleep(2000)
                    }
                }
            }
            let selectedNow = AX.string(element, kAXSelectedTextAttribute) ?? ""
            let rangeNow = AX.selectedRange(element)
            Log.debug(.action, "ax write-back selection state", [
                "selectionSet": selectionSet,
                "reportedRange": rangeNow.map { "\($0.location)+\($0.length)" } ?? "nil",
                "selectedText": String(selectedNow.prefix(60)),
                "matchesOriginal": selectedNow.trimmingCharacters(in: .whitespacesAndNewlines)
                    == target.original.trimmingCharacters(in: .whitespacesAndNewlines),
            ])
            let before = AX.string(element, kAXValueAttribute)
            AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            // Chromium/Electron (Slack, VS Code, …) report success but silently
            // ignore AX text writes. If the field value didn't change, fall back
            // to typing over the selection we just set.
            let after = AX.string(element, kAXValueAttribute)
            Log.debug(.action, "ax write-back result", [
                "axWriteTook": before != after,
                "valueAfter": String((after ?? "").prefix(120)),
            ])
            if before == after {
                // Only safe once the selection holds exactly the text we're
                // replacing — else typing would land at the caret. With the
                // wait above this now succeeds in Slack.
                let selected = AX.string(element, kAXSelectedTextAttribute) ?? ""
                guard selected.trimmingCharacters(in: .whitespacesAndNewlines)
                    == target.original.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    Log.warn(.action, "write-back abandoned", [
                        "reason": "selection didn't hold the text to replace",
                        "selected": String(selected.prefix(40)),
                        "wanted": String(target.original.prefix(40)),
                        "selectionSet": selectionSet,
                    ])
                    return
                }
                Log.info(.action, "write-back falling back to typing", [
                    "reason": "accessibility write ignored",
                    "selected": String((AX.string(element, kAXSelectedTextAttribute) ?? "").prefix(60)),
                ])
                // Retype only what changed (see typeHunks); verify-and-repair
                // then checks the field against the same edits.
                if let beforeValue = before, let range = target.range,
                   range.location + range.length <= (beforeValue as NSString).length {
                    let old = (beforeValue as NSString).substring(with: range)
                    typeHunks(from: old, to: text, at: range.location,
                              in: element, fieldBefore: beforeValue)
                } else {
                    typeReplace(text, in: element, replacing: target.range)
                }
            }
        }
    }

    /// The user started writing while the card was open: close it and put the
    /// character they typed into the field, so the card gets out of the way
    /// without swallowing the first letter of what they wanted to say.
    /// A plain arrow pressed while the card was open belongs to the field, not
    /// the card: close the card and synthesize the keystroke so the caret moves
    /// where the user meant it to. Shift is preserved so selection-extending
    /// still works.
    private func passThroughArrow(_ key: String, shift: Bool) {
        let code: CGKeyCode
        switch key {
        case "ArrowLeft": code = 0x7B
        case "ArrowRight": code = 0x7C
        default: return
        }
        hidePill()   // returns key focus to the field
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            let source = CGEventSource(stateID: .combinedSessionState)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                if shift { event?.flags = .maskShift }
                event?.post(tap: .cghidEventTap)
            }
        }
    }

    private func typeThrough(_ text: String) {
        // Dismissing restores the selection, and typing over a selection
        // replaces it — so collapse to the caret first.
        if let element = rephraseElement, let range = rephraseRange {
            var caret = CFRange(location: range.location + range.length, length: 0)
            if let value = AXValueCreate(.cfRange, &caret) {
                AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
            }
        }
        hidePill()
        typeReplace(text)
    }

    /// Replace the focused app's current selection by synthesizing `text` as
    /// keyboard input (CGEvent unicode strings) — typing over a selection
    /// replaces it, and unlike a ⌘V fallback the clipboard is never touched.
    /// Delayed a beat so the card panel has closed and key focus is back in the
    /// target app before the events land.
    private func typeReplace(_ text: String, in element: AXUIElement? = nil,
                             replacing range: NSRange? = nil,
                             expecting expected: String? = nil) {
        let typist = Typist(element: element)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
            let utf16 = Array(text.utf16)
            if utf16.count <= 20 {
                // Fits one event everywhere — the fast path (and the whole
                // path for type-through characters).
                typist.post(utf16)
                Log.debug(.action, "type single event posted", ["units": utf16.count])
            } else {
                // The selection already covers the text to replace; chunk 1
                // types over it, later chunks continue at the pinned caret.
                typist.pinnedType(utf16, over: range)
            }
            if let expected { typist.verifyAndRepair(expected: expected) }
        }
    }

    /// Write `new` over `old` (which sits at `base` in the field) by retyping
    /// only the words that changed, last first so earlier offsets stay valid.
    /// Everything else — links above all — is never touched: retyping a whole
    /// sentence turned a Slack link into plain text. Edits that would touch a
    /// link are skipped (the link wins over the rewrite).
    private func typeHunks(from old: String, to new: String, at base: Int,
                           in element: AXUIElement, fieldBefore: String) {
        let length = (old as NSString).length
        let links = AX.linkRanges(element, in: fieldBefore)
            .filter { $0.location < base + length && $0.location + $0.length > base }
            .map { NSRange(location: $0.location - base, length: $0.length) }
        guard let plan = TextHunks.plan(old, new, protected: links) else {
            // The card keeps Accept off for these; a last line of defence.
            Log.warn(.action, "write-back refused", ["reason": "rewrite would break a link"])
            NSSound.beep()
            return
        }
        let hunks = plan.map {
            TextHunks.Hunk(range: NSRange(location: base + $0.range.location, length: $0.range.length),
                           replacement: $0.replacement)
        }
        Log.info(.action, "write-back by hunks", ["hunks": hunks.count, "links": links.count])
        guard !hunks.isEmpty else { return }
        let expected = TextHunks.apply(hunks, to: fieldBefore)
        let typist = Typist(element: element)
        // Where the caret belongs afterwards: the end of the rewritten text, as
        // if it had been typed in one go (edits land last-first, which would
        // leave it after the FIRST change).
        let end = base + (old as NSString).length
            + (expected as NSString).length - (fieldBefore as NSString).length
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.15) {
            // The offsets are only good for the text they were computed from.
            guard typist.value() == fieldBefore else {
                Log.warn(.action, "write-back abandoned", ["reason": "field changed meanwhile"])
                return
            }
            for h in hunks.reversed() { typist.replace(h.range, with: h.replacement) }
            typist.pinSelection(NSRange(location: end, length: 0))
            typist.verifyAndRepair(expected: expected, caret: end)
        }
    }

    private func finishRephrase() {
        quietForCloseAnimation()
        morphPanel.hideCard()
        restoreFieldFocus()
        popoverPanel.orderOut(nil)
        popoverPanel.level = .statusBar   // undo any sandbox level bump
        popoverMode = .none
        rewriteTarget = nil
        activeWord = nil
        hidePill()
        lastSignature = ""       // the text changed — re-evaluate next tick
        checkedValueHash = 0
    }

    // MARK: - Messages from the React card

    private func handleWebMessage(_ body: [String: Any]) {
        guard let type = body["type"] as? String else { return }
        switch type {
        case "resize":
            if let width = (body["width"] as? NSNumber)?.doubleValue,
               let height = (body["height"] as? NSNumber)?.doubleValue {
                popoverPanel.resize(toContentWidth: CGFloat(width), height: CGFloat(height))
            }
        case "applyRewrite":
            if popoverMode == .grammar, let word = activeWord, let text = body["text"] as? String {
                acceptFix(word, text: text)
                break
            }
            if let text = body["text"] as? String { applyRewrite(text: text) }
            finishRephrase()
        case "passThroughKey":
            if let key = body["key"] as? String {
                passThroughArrow(key, shift: (body["shift"] as? NSNumber)?.boolValue ?? false)
            }
        case "typeThrough":
            if let text = body["text"] as? String, !text.isEmpty {
                Log.info(.action, "typing through, closing the card", ["key": text])
                typeThrough(text)
            }
        case "addWord":
            if let w = body["word"] as? String {
                finishRephrase()
                learnWord(w)
            }
        case "dismiss":
            // For grammar, suppress the sentence so it stops being flagged.
            if popoverMode == .grammar, let word = activeWord { dismissed.insert(word.id) }
            finishRephrase()
        case "openSettings":
            // A capability disclaimer's "Open Settings" — close the card first.
            finishRephrase()
            openSettings()
        default:
            break
        }
    }

    /// Force a Chromium/Electron app to build and expose its accessibility tree.
    /// Setting `AXManualAccessibility` (and the legacy `AXEnhancedUserInterface`)
    /// on the app element is the documented switch ATs use. Done once per PID.
    private func enableBrowserAccessibilityIfNeeded(for element: AXUIElement) {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return }
        enableBrowserAccessibility(pid: pid)
    }

    /// Same, keyed off a pid directly — called on app activation, because a
    /// fresh Chromium/Electron process may expose NO focused element until the
    /// switch is flipped (so the element-based path never triggers).
    private func enableBrowserAccessibility(pid: pid_t, force: Bool = false) {
        guard force || !a11yEnabledPids.contains(pid),
              let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              Self.browserBundleIDs.contains(bundleID)
        else { return }
        // A forced re-flip runs from tick's no-focus path (4Hz); don't hammer it.
        let now = Date()
        if force, let last = lastForcedFlip[pid], now.timeIntervalSince(last) < 2 { return }
        if force { lastForcedFlip[pid] = now }

        a11yEnabledPids.insert(pid)
        let appName = app.localizedName ?? bundleID
        // The flip asks the app to build its whole accessibility tree — an IPC
        // that can take 50-80ms (more when the app just activated). Off-main;
        // the wedge bookkeeping comes back here with the result.
        AXReader.queue.async { [weak self] in
            let appElement = AXUIElementCreateApplication(pid)
            let err = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // kAXErrorAPIDisabled means the app's OWN accessibility server
                    // is wedged — not our permission (other apps answer fine at
                    // the same moment). It survives our flip and only the app
                    // restarting clears it. Seen after sleep, on Slack especially.
                    // Say it once per pid, not four times a sec.
                    if err == AXError(rawValue: -25211) {
                        if self.axDisabledApps.insert(pid).inserted {
                            Log.warn(.ax, "app's accessibility is wedged; only restarting it recovers", [
                                "app": bundleID, "hint": "quit and reopen the app",
                            ])
                        }
                        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                            self.wedgedApp = (bundleID, appName)
                        }
                        return
                    }
                    self.axDisabledApps.remove(pid)
                    if self.wedgedApp?.id == bundleID { self.wedgedApp = nil }   // recovered
                    Log.debug(.ax, "asked app to build its accessibility tree", ["app": bundleID, "forced": force])
                }
            }
        }
    }

    // MARK: - Menu bar + settings

    /// The Nib pen glyph as a menu-bar template image (1x + 2x reps, tinted by
    /// the system for light/dark menu bars).
    private static func menuBarIcon() -> NSImage? {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        for name in ["nib-menubar-18", "nib-menubar-36"] {
            if let url = Bundle.module.url(forResource: name, withExtension: "png"),
               let rep = NSImageRep(contentsOf: url) {
                rep.size = NSSize(width: 18, height: 18)
                image.addRepresentation(rep)
            }
        }
        guard !image.representations.isEmpty else { return nil }
        image.isTemplate = true
        return image
    }

    /// Put a small icon in the menu bar; clicking it opens the settings popover.
    /// A red dot over the menu-bar icon when the app the user is in has a
    /// wedged accessibility server (Nib is blind there until it's restarted).
    private func updateStatusBadge() {
        guard let button = statusItem?.button else { return }
        button.subviews.filter { $0.identifier?.rawValue == "nib-wedge-dot" }
            .forEach { $0.removeFromSuperview() }
        button.toolTip = wedgedApp.map { "Nib can't read \($0.name) — reopen it (right-click)" }
            ?? "Nib — writing suggestions"
        guard wedgedApp != nil else { return }
        // Anchor the dot to the icon's top-right corner. The icon is centred in
        // a wider button (measured 18pt image in a 34x22 button), so derive the
        // image rect rather than using the button edge.
        let size = button.image?.size ?? NSSize(width: 18, height: 18)
        let imgX = (button.bounds.width - size.width) / 2
        let imgTop = (button.bounds.height + size.height) / 2
        let d: CGFloat = 6
        // Pulled in from the corner so it hugs the glyph, which doesn't fill the
        // image's transparent padding.
        let dot = NSView(frame: NSRect(x: imgX + size.width - d - 2, y: imgTop - d - 2, width: d, height: d))
        dot.identifier = NSUserInterfaceItemIdentifier("nib-wedge-dot")
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.systemRed.cgColor
        dot.layer?.cornerRadius = d / 2
        dot.autoresizingMask = [.minXMargin, .minYMargin]
        button.wantsLayer = true
        button.addSubview(dot)
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let image = Self.menuBarIcon()
                ?? NSImage(systemSymbolName: "checkmark.bubble", accessibilityDescription: "Nib") {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "Nib"
            }
            button.toolTip = "Nib — writing suggestions"
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
    }

    /// Left-click opens settings; right-click (or control-click) shows a menu.
    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRightClick {
            showStatusMenu()
        } else {
            openSettings()
        }
    }

    /// Every app the user could plausibly type in, for the settings list. Built
    /// on demand (icons make it too heavy for the regular state push) off the
    /// main thread, then handed back.
    /// The last scanned app list, kept in memory so reopening the Apps screen is
    /// instant. Seeded from disk on the first request within a launch.
    private var cachedApps: [[String: Any]]?

    private static var appsCacheURL: URL {
        LLMPaths.supportDir.appendingPathComponent("apps-cache.json", isDirectory: false)
    }

    /// An id+name fingerprint of a scan, to decide whether a fresh scan differs
    /// from what the UI already shows — icons are ignored so a re-render (and its
    /// stagger) only happens when apps were actually installed or removed.
    private static func appsSignature(_ apps: [[String: Any]]) -> [String] {
        apps.map { (($0["id"] as? String) ?? "") + "\u{1}" + (($0["name"] as? String) ?? "") }
    }

    private func sendInstalledApps() {
        // Serve whatever we already have instantly — memory first, then the disk
        // cache — so the list appears with no wait. A fresh scan still runs below
        // and replaces it only if the set of installed apps changed.
        if let cached = cachedApps {
            settingsPopover?.setApps(cached)
        } else if let data = try? Data(contentsOf: Self.appsCacheURL),
                  let disk = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            cachedApps = disk
            settingsPopover?.setApps(disk)
        }

        let folders = ["/Applications", "/System/Applications",
                       NSHomeDirectory() + "/Applications"]
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var bundles: [URL] = []
            for folder in folders {
                guard let entries = try? fm.contentsOfDirectory(
                    at: URL(fileURLWithPath: folder),
                    includingPropertiesForKeys: nil) else { continue }
                for entry in entries {
                    if entry.pathExtension == "app" {
                        bundles.append(entry)
                    } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?
                        .isDirectory == true {
                        // One level down catches /Applications/Utilities and the
                        // folders people file their apps into.
                        let nested = (try? fm.contentsOfDirectory(
                            at: entry, includingPropertiesForKeys: nil)) ?? []
                        bundles.append(contentsOf: nested.filter { $0.pathExtension == "app" })
                    }
                }
            }
            var seen = Set<String>()
            var apps: [[String: Any]] = []
            for url in bundles {
                guard let bundle = Bundle(url: url),
                      let id = bundle.bundleIdentifier,
                      !seen.contains(id) else { continue }
                seen.insert(id)
                let named = [bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String,
                             bundle.infoDictionary?["CFBundleDisplayName"] as? String,
                             bundle.infoDictionary?["CFBundleName"] as? String]
                // Some bundles carry an empty name key rather than none at all.
                let name = named.compactMap { $0 }.first { !$0.isEmpty }
                    ?? url.deletingPathExtension().lastPathComponent
                var entry: [String: Any] = ["id": id, "name": name]
                if let png = Self.iconPNG(forApp: url.path) {
                    entry["icon"] = "data:image/png;base64," + png.base64EncodedString()
                }
                apps.append(entry)
            }
            apps.sort {
                (($0["name"] as? String) ?? "").localizedCaseInsensitiveCompare(
                    ($1["name"] as? String) ?? "") == .orderedAscending
            }
            // Persist for the next launch, off the main thread.
            try? FileManager.default.createDirectory(
                at: LLMPaths.supportDir, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: apps) {
                try? data.write(to: Self.appsCacheURL)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // Only re-push if the scan differs from what's already shown,
                    // so an unchanged list doesn't flicker and restagger.
                    let changed = self.cachedApps
                        .map { Self.appsSignature($0) != Self.appsSignature(apps) } ?? true
                    self.cachedApps = apps
                    if changed { self.settingsPopover?.setApps(apps) }
                }
            }
        }
    }

    /// A 32pt app icon as PNG data. Drawn into a small bitmap on purpose:
    /// setting NSImage.size leaves the underlying representation at full
    /// resolution, so encoding it straight yields ~1MB per app (and minutes for
    /// a whole disk's worth), against ~2KB this way.
    private nonisolated static func iconPNG(forApp path: String) -> Data? {
        let side = 32
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: path)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// Record an app as "where the user is working", ignoring ourselves — the
    /// settings window and the status menu both make us frontmost.
    private func rememberActiveApp(_ app: NSRunningApplication?) {
        guard let app, let id = app.bundleIdentifier,
              id != Bundle.main.bundleIdentifier,
              !id.hasPrefix("com.apple.loginwindow") else { return }
        let name = app.localizedName ?? id
        guard lastActiveApp?.id != id else { return }
        lastActiveApp = (id, name)
        // The settings screen offers a one-tap switch for this app.
        if settingsPopover?.isShown == true { pushSettingsState() }
    }

    private func isInWebArea(_ element: AXUIElement) -> Bool {
        if let cached = cachedWebArea, CFEqual(cached.element, element) { return cached.isWeb }
        let isWeb = AX.isInWebArea(element)
        cachedWebArea = (element, isWeb)
        return isWeb
    }

    /// Whether Nib is switched off for the app in front right now.
    private func isBlockedApp() -> Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return blockedApps[id] != nil || Self.terminalApps.contains(id)
    }

    /// Terminals expose their whole scrollback as one editable text area that
    /// changes with every line of output: endless checks, nothing to correct.
    private static let terminalApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "com.cmuxterm.app", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "dev.warp.Warp-Stable", "co.zeit.hyper",
    ]

    private func showStatusMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu()
        if let wedged = wedgedApp {
            let item = NSMenuItem(title: "Reopen \(wedged.name) to check your text",
                                  action: #selector(reopenWedgedApp), keyEquivalent: "")
            item.target = self
            // A red dot in the menu too, so the item reads as the alert it is.
            let dot = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in
                NSColor.systemRed.setFill(); NSBezierPath(ovalIn: r).fill(); return true
            }
            item.image = dot
            menu.addItem(item)
            menu.addItem(.separator())
        }
        if let app = lastActiveApp ?? NSWorkspace.shared.frontmostApplication.flatMap({
            guard let id = $0.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return nil }
            return (id, $0.localizedName ?? id)
        }) {
            let blocked = blockedApps[app.id] != nil
            let item = NSMenuItem(title: blocked ? "Turn on for \(app.name)"
                                                 : "Turn off for \(app.name)",
                                  action: #selector(toggleBlockedApp), keyEquivalent: "")
            item.target = self
            item.representedObject = app.id
            menu.addItem(item)
            menu.addItem(.separator())
        }
        let hud = NSMenuItem(title: PerfHUD.shared.visible ? "Hide Performance HUD" : "Show Performance HUD",
                             action: #selector(togglePerfHUD), keyEquivalent: "")
        hud.target = self
        menu.addItem(hud)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Nib",
                              action: #selector(quitFromMenu), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        menu.popUp(positioning: nil,
                   at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    }

    @objc private func toggleBlockedApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if blockedApps.removeValue(forKey: id) == nil {
            blockedApps[id] = lastActiveApp?.name ?? id
            clearOverlay()          // stop marking what we just switched off
        }
        UserDefaults.standard.set(blockedApps, forKey: "blockedApps")
        lastSignature = ""          // re-check on the next tick if it was unblocked
        pushSettingsState()
    }

    @objc private func reopenWedgedApp() {
        guard let wedged = wedgedApp else {
            Log.warn(.action, "reopen requested but nothing is wedged")
            return
        }
        guard let app = NSWorkspace.shared.runningApplications
                .first(where: { $0.bundleIdentifier == wedged.id }),
              let url = app.bundleURL else {
            Log.warn(.action, "reopen: wedged app not running or has no bundle URL",
                     ["app": wedged.id])
            return
        }
        Log.info(.action, "reopening app to clear its wedged accessibility", ["app": wedged.id])
        app.terminate()
        // Relaunch once it has actually exited. Electron apps routinely ignore
        // the polite terminate — escalate to force after a few seconds, or the
        // "relaunch" just pokes the still-running (still wedged) app.
        var tries = 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { timer in
            tries += 1
            let running = NSRunningApplication
                .runningApplications(withBundleIdentifier: wedged.id)
            if running.isEmpty {
                timer.invalidate()
                Log.info(.action, "app exited, relaunching", ["app": wedged.id])
                NSWorkspace.shared.openApplication(at: url,
                                                   configuration: NSWorkspace.OpenConfiguration())
            } else if tries == 6 {
                Log.info(.action, "terminate ignored, forcing quit", ["app": wedged.id])
                running.forEach { _ = $0.forceTerminate() }
            } else if tries > 20 {
                timer.invalidate()
                Log.warn(.action, "app never exited, giving up on relaunch", ["app": wedged.id])
            }
        }
    }

    @objc private func togglePerfHUD() {
        PerfHUD.shared.toggle()
    }

    /// ⌘Q, logout, or any quit that isn't our own menu item. Without this the
    /// llama-server children outlive the app, reparent to launchd, and keep
    /// multiple GB of model weights resident with nothing to reclaim them.
    func applicationWillTerminate(_ notification: Notification) {
        stopAllServers()
    }

    private func stopAllServers() {
        llmServer.stop()
        taskServers.values.forEach { $0.stop() }; fastServer?.stop()
    }

    /// AppKit's termination path doesn't run for a bare signal, so `kill`,
    /// `pkill` and a crashing parent shell would all strand the model servers.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)          // let the dispatch source see it instead
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.stopAllServers()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    @objc private func quitFromMenu() {
        llmServer.stop()
        taskServers.values.forEach { $0.stop() }; fastServer?.stop()
        NSApp.terminate(nil)
    }

    @objc private func openSettings() {
        guard let button = statusItem?.button else { return }
        if settingsPopover == nil {
            let popover = SettingsPopover(url: Self.webURL())
            popover.onMessage = { [weak self] body in self?.handleSettingsMessage(body) }
            settingsPopover = popover
        }
        // Toggle — but the onboarding runs at normal level and can be buried
        // under other windows: first click surfaces it, a click while it's
        // frontmost closes it.
        if settingsPopover?.isShown == true {
            if settingsPopover?.isKeyPanel == true {
                settingsPopover?.close()
            } else {
                settingsPopover?.bringToFront()
            }
            return
        }
        // Until onboarding is completed, show it centered on screen; afterwards
        // settings hangs under the menu-bar icon.
        if LLMPaths.onboardingCompleted() {
            settingsPopover?.show(relativeTo: button)
        } else {
            settingsPopover?.showCentered()
        }
        pushSettingsState()
    }

    /// Dock icon clicked (it's visible while settings/onboarding is open, since
    /// the app runs as .regular then): surface a buried panel.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        if settingsPopover?.isShown == true { settingsPopover?.bringToFront() }
        return false
    }

    /// Accessibility granted and a model is configured.
    private var isSetUp: Bool {
        AXIsProcessTrusted() && LLMPaths.resolveModel() != nil
    }

    /// Where the React UI comes from. Resolution order:
    ///   1. LOCO_WEB_URL (e.g. http://localhost:5173 for live web dev)
    ///   2. the app bundle's Resources/web (the shipped app)
    ///   3. the built web/dist next to the repo (dev, run from the project root)
    ///   4. localhost:5173 as a last resort
    private static func webURL() -> URL {
        if let raw = ProcessInfo.processInfo.environment["LOCO_WEB_URL"],
           let url = URL(string: raw) {
            return url
        }
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("web/index.html"),
           fm.fileExists(atPath: bundled.path) {
            return bundled
        }
        let dist = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("web/dist/index.html")
        if fm.fileExists(atPath: dist.path) {
            return dist
        }
        return URL(string: "http://localhost:5173")!
    }

    /// Let the user pick a .gguf model; persist it and reload the LLM server.
    private func chooseModel() {
        let panel = NSOpenPanel()
        panel.message = "Choose a GGUF model"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        if let gguf = UTType(filenameExtension: "gguf") {
            panel.allowedContentTypes = [gguf]
        }
        // Open in the folder of the current model (resolving symlinks to the real file).
        if let current = LLMPaths.resolveModel() {
            panel.directoryURL = URL(fileURLWithPath: current)
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
        }
        NSApp.activate(ignoringOtherApps: true)
        // The settings/onboarding panel floats at .statusBar, above the picker —
        // drop it while the picker is modal so it doesn't obscure it.
        settingsPopover?.lowerBelowModal()
        let response = panel.runModal()
        settingsPopover?.restoreLevel()
        guard response == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: "modelPath")
        llmReady = false
        llmServer.restart()
        pushSettingsState()
    }

    // MARK: - Model catalog (Hugging Face downloads)

    /// What a model can be trusted with. Raw values are shared with the web UI
    /// (and the manifest's capabilities arrays).
    enum ModelCapability: String, CaseIterable {
        case grammar      // inline squiggles + the Grammar tab
        case compose      // rephrase / shorten / refine / explainers
        case translate    // the Translate tab
    }

    /// Capabilities of the model at `path` — manifest lookup by file name;
    /// unknown (user-supplied) models are assumed fully capable.
    private static func capabilities(ofModelAt path: String?) -> Set<ModelCapability> {
        guard let path,
              let model = ModelManifest.byFile(URL(fileURLWithPath: path).lastPathComponent)
        else { return Set(ModelCapability.allCases) }
        return Set(model.capabilities.compactMap(ModelCapability.init(rawValue:)))
    }

    // MARK: - Per-task model routing

    /// The catalog id pinned to `task`, or nil for "use the default model".
    private func taskModelID(for task: LLMTask) -> String? {
        UserDefaults.standard.string(forKey: "taskModel.\(task.rawValue)")
    }

    /// Absolute path of the model pinned to `task`, nil when it should use the
    /// default (unset, unknown id, or the file is gone). Pins are either a
    /// catalog id or "file:<name>" for a user-supplied .gguf in the models dir.
    private func taskModelPath(for task: LLMTask) -> String? {
        guard let id = taskModelID(for: task) else { return nil }
        let file: String
        if id.hasPrefix("file:") {
            file = String(id.dropFirst("file:".count))
        } else if let model = ModelManifest.byID(id) {
            file = model.file
        } else {
            return nil
        }
        let path = LLMPaths.modelsDir.appendingPathComponent(file).path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        // Pinning the same model as the default is a no-op — share the server.
        if path == LLMPaths.resolveModel() { return nil }
        return path
    }

    /// User-supplied .gguf files in the models dir (not from the catalog),
    /// selectable per task alongside catalog models.
    private func customModelFiles() -> [String] {
        let catalogFiles = Set(ModelManifest.models.map(\.file))
        let items = (try? FileManager.default.contentsOfDirectory(
            atPath: LLMPaths.modelsDir.path)) ?? []
        return items
            .filter { $0.hasSuffix(".gguf") && !$0.hasPrefix(".") && !catalogFiles.contains($0) }
            .sorted()
    }

    /// The server responsible for `task`: a warm task server for pinned models,
    /// else the main one. Spawns the task server on first use.
    private func server(for task: LLMTask) -> LLMServer {
        guard let path = taskModelPath(for: task) else {
            // The default server is reaped like the task servers when idle
            // (a resident model is gigabytes — see reapIdleTaskServers), so a
            // request may find it stopped: bring it back.
            llmServer.lastUsed = Date()
            if llmServer.status == .stopped { llmServer.start() }
            return llmServer
        }
        if let existing = taskServers[path] { existing.lastUsed = Date(); return existing }
        let server = LLMServer(port: nextTaskPort, modelPath: path)
        nextTaskPort += 1
        server.onStatusChange = { [weak self] status in
            guard let self else { return }
            if status == .ready {
                // Re-run detection now that the (possibly grammar) server is up.
                self.lastSignature = ""
                self.checkedValueHash = 0
                self.tick()
            }
        }
        taskServers[path] = server
        server.start()
        Log.info(.server, "task server spawned", ["model": URL(fileURLWithPath: path).lastPathComponent, "port": server.port])
        return server
    }

    /// The fast grammar server, started on first use; nil if it doesn't work here.
    private func fastServer(for fast: FastGrammar) -> LLMServer? {
        if fastServerFailed { return nil }
        if let server = fastServer { server.lastUsed = Date(); return server }
        let server = LLMServer(port: FastGrammar.port, modelPath: fast.model, binary: fast.server)
        server.onStatusChange = { [weak self] status in
            guard let self else { return }
            if case .failed(let reason) = status {
                Log.error(.server, "fast grammar engine failed, using the normal model", ["reason": reason])
                self.fastServerFailed = true
                self.fastServer = nil
            } else if status != .ready { return }
            self.lastSignature = ""
            self.checkedValueHash = 0
            self.tick()
        }
        fastServer = server
        server.start()
        return server
    }

    /// Whether the card can ask for rewrites: the compose server is up OR
    /// coming up. The web retries through a cold start (see postChat), so a
    /// lazily-started model (LanguageTool mode, or after an idle reap) shows
    /// the card's own loading state instead of a dead "Model still loading…".
    private func composeAvailable() -> Bool {
        switch server(for: .compose).status {
        case .ready, .starting: true
        case .stopped, .failed: false
        }
    }

    /// Chat URL serving `task` right now.
    private func chatURL(for task: LLMTask) -> URL { server(for: task).chatURL }

    /// Whether `task`'s backing model supports it (capability check).
    private func taskSupported(_ task: LLMTask) -> Bool {
        let path = taskModelPath(for: task) ?? LLMPaths.resolveModel()
        let cap: ModelCapability = switch task {
        case .grammar: .grammar
        case .compose: .compose
        case .translate: .translate
        }
        return Self.capabilities(ofModelAt: path).contains(cap)
    }

    /// Shut down task servers whose model no longer backs any task (after
    /// reassignment), so memory isn't held by orphaned models.
    private func pruneTaskServers() {
        let needed = Set(LLMTask.allCases.compactMap { taskModelPath(for: $0) })
        for (path, server) in taskServers where !needed.contains(path) {
            server.stop()
            taskServers[path] = nil
            Log.info(.server, "task server stopped", ["model": URL(fileURLWithPath: path).lastPathComponent, "reason": "no longer pinned"])
        }
    }

    /// Task servers are spawned on demand (opening a card) but a resident model
    /// is gigabytes — stop any that haven't served a task in 10 minutes. They
    /// respawn transparently on next use (the card shows its loading state).
    private func reapIdleTaskServers() {
        if let server = fastServer, Date().timeIntervalSince(server.lastUsed) > 300 {
            server.stop()
            fastServer = nil
            Log.info(.server, "fast grammar engine stopped", ["reason": "idle"])
        }
        for (path, server) in taskServers
        where Date().timeIntervalSince(server.lastUsed) > 300 {
            server.stop()
            taskServers[path] = nil
            Log.info(.server, "task server stopped", ["model": URL(fileURLWithPath: path).lastPathComponent, "reason": "idle"])
        }
        // The default server too: it was resident for the app's whole life,
        // which under memory pressure means gigabytes pushed into swap while
        // the user isn't even writing. server(for:) restarts it on demand.
        if llmServer.status == .ready,
           Date().timeIntervalSince(llmServer.lastUsed) > 300 {
            llmServer.stop()
            Log.info(.server, "default server stopped", ["reason": "idle"])
        }
    }

    /// Model file name backing `task` (pinned or the default model).
    private func taskModelFile(for task: LLMTask) -> String {
        let path = taskModelPath(for: task) ?? LLMPaths.resolveModel()
        return path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "—"
    }

    /// Payload fragments the card needs to route + gate + label its tabs.
    private func cardRouting()
        -> (urls: [String: String], caps: [String: Bool], models: [String: String]) {
        let urls = [
            "grammar": chatURL(for: .grammar).absoluteString,
            "compose": chatURL(for: .compose).absoluteString,
            "translate": chatURL(for: .translate).absoluteString,
        ]
        let caps = [
            "grammar": taskSupported(.grammar),
            "compose": taskSupported(.compose),
            "translate": taskSupported(.translate),
        ]
        let models = [
            "grammar": taskModelFile(for: .grammar),
            "compose": taskModelFile(for: .compose),
            "translate": taskModelFile(for: .translate),
        ]
        return (urls, caps, models)
    }

    /// Catalog ids whose file is already on disk (no need to re-download).
    private func downloadedModelIDs() -> [String] {
        ModelManifest.models
            .filter {
                FileManager.default.fileExists(
                    atPath: LLMPaths.modelsDir.appendingPathComponent($0.file).path)
            }
            .map(\.id)
    }

    /// Activate an already-downloaded catalog model (no download).
    private func selectModel(id: String) {
        guard let model = ModelManifest.byID(id) else { return }
        let dest = LLMPaths.modelsDir.appendingPathComponent(model.file)
        guard FileManager.default.fileExists(atPath: dest.path) else { return }
        UserDefaults.standard.set(dest.path, forKey: "modelPath")
        llmReady = false
        llmServer.restart()
        pushSettingsState()
    }

    private func startModelDownload(id: String) {
        guard modelDownload == nil,
              let model = ModelManifest.byID(id) else { return }
        try? FileManager.default.createDirectory(
            at: LLMPaths.modelsDir, withIntermediateDirectories: true)
        let dest = LLMPaths.modelsDir.appendingPathComponent(model.file)
        // Already on disk — just activate it.
        if FileManager.default.fileExists(atPath: dest.path) {
            selectModel(id: id)
            return
        }
        Log.info(.action, "model download started", ["file": model.file])

        let task = URLSession.shared.downloadTask(with: model.url) { [weak self] tmp, response, error in
            // Move the file off-main (it can be a cross-volume copy of gigabytes);
            // URLSession deletes tmp when this handler returns, so do it here.
            var moveError: String?
            if let tmp, error == nil {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status >= 400 {
                    moveError = "Download failed (HTTP \(status))"
                } else {
                    try? FileManager.default.removeItem(at: dest)
                    do { try FileManager.default.moveItem(at: tmp, to: dest) }
                    catch { moveError = error.localizedDescription }
                }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.modelDownloadProgress = nil
                    self.modelDownload = nil
                    if let error {
                        if (error as NSError).code != NSURLErrorCancelled {
                            self.settingsPopover?.setDownload(id: id, progress: 0,
                                                              error: error.localizedDescription)
                        }
                        return
                    }
                    if let moveError {
                        self.settingsPopover?.setDownload(id: id, progress: 0, error: moveError)
                        return
                    }
                    Log.info(.action, "model download finished", ["file": model.file])
                    UserDefaults.standard.set(dest.path, forKey: "modelPath")
                    self.settingsPopover?.setDownload(id: id, progress: 1, done: true)
                    self.llmReady = false
                    self.llmServer.restart()
                    self.pushSettingsState()
                }
            }
        }

        // Progress → UI, throttled to whole percents to avoid spamming evaluateJS.
        var lastPercent = -1
        modelDownloadProgress = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let percent = Int(p.fractionCompleted * 100)
            guard percent != lastPercent else { return }
            lastPercent = percent
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.settingsPopover?.setDownload(id: id, progress: p.fractionCompleted)
                }
            }
        }
        modelDownload = task
        task.resume()
        settingsPopover?.setDownload(id: id, progress: 0)
    }

    private func cancelModelDownload() {
        modelDownload?.cancel()
        modelDownloadProgress = nil
        modelDownload = nil
    }

    /// The app's marketing version ("dev" for bare `swift run` builds).
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Ask GitHub for the latest release and report it to the settings UI.
    /// Uses the web "latest" URL, whose redirect target ends in the version tag
    /// — the REST API allows only 60 anonymous calls/hour per IP and then 403s
    /// ("Couldn't reach GitHub" for anyone behind a busy NAT).
    private func checkForUpdates() {
        let latestURL = URL(string: "https://github.com/taranek/nib/releases/latest")!
        var request = URLRequest(url: latestURL)
        request.httpMethod = "HEAD"
        let current = appVersion
        URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
            var latest: String?
            var page = latestURL.absoluteString
            if let finalURL = (response as? HTTPURLResponse)?.url,
               finalURL.path.contains("/releases/tag/") {
                let tag = finalURL.lastPathComponent
                latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                page = finalURL.absoluteString
            } else if let error {
                Log.warn(.app, "update check failed", ["error": error.localizedDescription])
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.settingsPopover?.setUpdateStatus(current: current, latest: latest, url: page)
                }
            }
        }.resume()
    }

    /// Self-update: download the release zip, stage the new bundle, then swap
    /// it in and relaunch after this process exits. Only for packaged installs —
    /// dev builds fall back to opening the release page.
    private func installUpdate(version: String, pageURL: String) {
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else {
            if let url = URL(string: pageURL) { NSWorkspace.shared.open(url) }
            return
        }
        let zipURL = URL(string: "https://github.com/taranek/nib/releases/download/v\(version)/Nib.zip")!
        let progressID = "app-update"
        settingsPopover?.setDownload(id: progressID, progress: 0)

        let task = URLSession.shared.downloadTask(with: zipURL) { [weak self] tmp, response, error in
            let fm = FileManager.default
            var staged: String?
            var failure: String?
            if let error {
                failure = error.localizedDescription
            } else if let tmp, ((response as? HTTPURLResponse)?.statusCode ?? 0) < 400 {
                // Unpack in tmp and verify the staged bundle is the version we want.
                let dir = fm.temporaryDirectory.appendingPathComponent("nib-update-\(version)")
                try? fm.removeItem(at: dir)
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-xk", tmp.path, dir.path]
                try? unzip.run()
                unzip.waitUntilExit()
                let app = dir.appendingPathComponent("Nib.app")
                let plist = app.appendingPathComponent("Contents/Info.plist")
                if unzip.terminationStatus == 0,
                   let info = NSDictionary(contentsOf: plist),
                   info["CFBundleShortVersionString"] as? String == version {
                    staged = app.path
                } else {
                    failure = "downloaded bundle failed verification"
                }
            } else {
                failure = "download failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))"
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let failure {
                        self.settingsPopover?.setDownload(id: progressID, progress: 0, error: failure)
                        return
                    }
                    guard let staged else { return }
                    self.settingsPopover?.setDownload(id: progressID, progress: 1, done: true)
                    Log.info(.app, "update staged, swapping on exit", ["version": version])
                    self.relaunch(swapping: staged, into: bundlePath)
                }
            }
        }
        var lastPercent = -1
        modelDownloadProgress = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            let percent = Int(p.fractionCompleted * 100)
            guard percent != lastPercent else { return }
            lastPercent = percent
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.settingsPopover?.setDownload(id: progressID, progress: p.fractionCompleted)
                }
            }
        }
        task.resume()
    }

    /// Detach a script that waits for this process to exit, swaps the bundle,
    /// clears quarantine, and relaunches — then quit.
    private func relaunch(swapping staged: String, into dest: String) {
        let script = """
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
        rm -rf "\(dest)"
        ditto "\(staged)" "\(dest)"
        xattr -dr com.apple.quarantine "\(dest)" 2>/dev/null
        open "\(dest)"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script]
        try? p.run()
        llmServer.stop()
        taskServers.values.forEach { $0.stop() }; fastServer?.stop()
        NSApp.terminate(nil)
    }

    /// Open the logs folder (app log + llama-server log) in Finder.
    private func openLlamaLog() {
        try? FileManager.default.createDirectory(
            at: LLMPaths.logsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(LLMPaths.logsDir)
    }

    /// Push current state (enabled + accessibility + LLM) into the settings UI.
    private func pushSettingsState() {
        let trusted = AXIsProcessTrusted()
        lastSettingsTrusted = trusted
        let taskModels = Dictionary(uniqueKeysWithValues: LLMTask.allCases.map {
            ($0.rawValue, taskModelID(for: $0) ?? "default")
        })
        settingsPopover?.setState(enabled: enabled,
                                  accessibilityTrusted: trusted,
                                  llmStatus: llmStatusString(),
                                  model: LLMPaths.modelName() ?? "—",
                                  targetLanguage: targetLanguage,
                                  onboardingCompleted: LLMPaths.onboardingCompleted(),
                                  explainFixes: explainFixes,
                                  showAcceptHint: showAcceptHint,
                                  blockedApps: blockedApps.map { ["id": $0.key, "name": $0.value] },
                                  currentApp: lastActiveApp.map { ["id": $0.id, "name": $0.name] },
                                  hotkey: hotKeyDisplay(),
                                  downloadedModels: downloadedModelIDs(),
                                  customModels: customModelFiles(),
                                  version: appVersion,
                                  taskModels: taskModels,
                                  knownWords: KnownWords.all())
    }

    private func handleSettingsMessage(_ body: [String: Any]) {
        guard let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            pushSettingsState()
        case "resize":
            if let width = (body["width"] as? NSNumber)?.doubleValue,
               let height = (body["height"] as? NSNumber)?.doubleValue {
                settingsPopover?.resize(toContentWidth: CGFloat(width), height: CGFloat(height))
            }
        case "setEnabled":
            enabled = (body["value"] as? NSNumber)?.boolValue ?? true
            if enabled {
                lastSignature = ""
                tick()
            } else {
                clearOverlay()
            }
        case "beginHotkeyRecording":
            rephraseHotKey = nil   // free it so the recorder can capture any combo
            recordingHotKey = true
            updateAcceptHotKey()
        case "endHotkeyRecording":
            registerRephraseHotKey()   // re-bind (new combo if one was set)
            recordingHotKey = false
            updateAcceptHotKey()
        case "setHotkey":
            if let code = body["code"] as? String {
                setHotKey(code: code,
                          cmd: (body["cmd"] as? NSNumber)?.boolValue ?? false,
                          shift: (body["shift"] as? NSNumber)?.boolValue ?? false,
                          option: (body["option"] as? NSNumber)?.boolValue ?? false,
                          control: (body["control"] as? NSNumber)?.boolValue ?? false)
            }
        case "setTargetLanguage":
            if let value = body["value"] as? String, !value.isEmpty {
                targetLanguage = value
                UserDefaults.standard.set(value, forKey: "targetLanguage")
            }
        case "setExplainFixes":
            explainFixes = (body["value"] as? NSNumber)?.boolValue ?? true
            UserDefaults.standard.set(explainFixes, forKey: "explainFixes")
        case "setShowAcceptHint":
            setShowAcceptHint((body["value"] as? NSNumber)?.boolValue ?? true)
        case "listApps":
            sendInstalledApps()
        case "addKnownWord":
            if let w = body["word"] as? String { learnWord(w) }
            pushSettingsState()   // echo even when it was a duplicate
        case "removeKnownWord":
            if let w = body["word"] as? String {
                Log.info(.action, "word removed from dictionary", ["chars": w.count])
                KnownWords.remove(w)
                recheckAfterDictionaryChange()
            }
        case "setAppBlocked":
            if let id = body["id"] as? String, let blocked = body["blocked"] as? NSNumber {
                if blocked.boolValue {
                    blockedApps[id] = (body["name"] as? String) ?? id
                    clearOverlay()
                } else {
                    blockedApps.removeValue(forKey: id)
                }
                UserDefaults.standard.set(blockedApps, forKey: "blockedApps")
                lastSignature = ""
                pushSettingsState()
            }
        case "unblockApp":
            if let id = body["id"] as? String {
                blockedApps.removeValue(forKey: id)
                UserDefaults.standard.set(blockedApps, forKey: "blockedApps")
                lastSignature = ""
                pushSettingsState()
            }
        case "sandbox":
            // The sandbox reads/writes its own textarea through the webview DOM
            // (JS), not AX — WebKit doesn't expose our own webview's text to AX.
            sandboxActive = (body["active"] as? NSNumber)?.boolValue ?? false
            if sandboxActive {
                // The model picker (NSOpenPanel) left the panel non-key; re-key it
                // and focus the web content so the textarea's autofocus takes.
                settingsPopover?.focusWebContent()
            } else {
                hidePill()
                if popoverMode == .rephrase { popoverPanel.orderOut(nil); popoverMode = .none }
            }
        case "sandboxRephrase":
            if sandboxActive { openSandboxCard() }
        case "sandboxGrammar":
            if sandboxActive,
               let original = body["original"] as? String,
               let corrected = body["corrected"] as? String,
               let x = (body["x"] as? NSNumber)?.doubleValue,
               let y = (body["y"] as? NSNumber)?.doubleValue,
               let w = (body["w"] as? NSNumber)?.doubleValue,
               let h = (body["h"] as? NSNumber)?.doubleValue,
               let rect = settingsPopover?.domRectToScreen(x: x, y: y, w: w, h: h) {
                openSandboxGrammarCard(original: original, corrected: corrected, rect: rect)
            }
        case "openAccessibility":
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        case "chooseModel":
            chooseModel()
        case "downloadModel":
            if let id = body["id"] as? String { startModelDownload(id: id) }
        case "selectModel":
            if let id = body["id"] as? String { selectModel(id: id) }
        case "setTaskModel":
            if let taskName = body["task"] as? String, let task = LLMTask(rawValue: taskName) {
                let id = body["id"] as? String
                if let id, id != "default" {
                    UserDefaults.standard.set(id, forKey: "taskModel.\(task.rawValue)")
                } else {
                    UserDefaults.standard.removeObject(forKey: "taskModel.\(task.rawValue)")
                }
                _ = server(for: task)   // warm the newly-assigned model
                pruneTaskServers()
                // New grammar model → re-run detection against it.
                if task == .grammar { lastSignature = ""; checkedValueHash = 0 }
                pushSettingsState()
            }
        case "cancelDownload":
            cancelModelDownload()
        case "dragWindow":
            settingsPopover?.beginDrag()
        case "closeSettings":
            // Tapping Done on the "all set" screen (or closing a completed
            // onboarding) marks it done so it won't reappear on next launch.
            if settingsPopover?.isOnboarding == true && isSetUp {
                LLMPaths.setOnboardingCompleted(true)
            }
            settingsPopover?.close()
        case "checkForUpdates":
            checkForUpdates()
        case "openURL":
            if let s = body["url"] as? String, let url = URL(string: s),
               url.scheme == "https" {
                NSWorkspace.shared.open(url)
            }
        case "installUpdate":
            if let version = body["version"] as? String {
                let page = body["url"] as? String ?? "https://github.com/taranek/nib/releases/latest"
                installUpdate(version: version, pageURL: page)
            }
        case "openLogs":
            openLlamaLog()
        case "openModelsFolder":
            try? FileManager.default.createDirectory(
                at: LLMPaths.modelsDir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(LLMPaths.modelsDir)
        case "quit":
            llmServer.stop()
            taskServers.values.forEach { $0.stop() }; fastServer?.stop()
            NSApp.terminate(nil)
        default:
            break
        }
    }

    // MARK: - Clearing & geometry

    private func clearIfNeeded() {
        // The pill tracks its own state (independent of the detection signature),
        // so always re-check it — otherwise a stale pill can outlive its field.
        hidePill()
        if lastSignature.isEmpty { return }
        clearOverlay()
    }

    /// Tear down all on-screen UI and reset detection state.
    private func clearOverlay() {
        lastSignature = ""
        lastHighlightsKey = ""
        flagged = []
        view.update(highlights: [])
        updateHintDismiss()
        clearAccepted()
        acceptNumber += 1        // and drop a mark still waiting for its text
        morphPanel.hidePill()
        pillRect = nil
        popoverPanel.orderOut(nil)
        popoverMode = .none
        activeWord = nil
        hoveredID = nil
        activeElement = nil
    }

    /// A resolved rect is trustworthy only if it sits within the field
    /// (contenteditable sometimes returns valid-looking but off-field rects).
    /// Convert an AX rect to Cocoa space, rejecting answers that describe the
    /// field rather than the text in it. Chromium replies to geometry queries it
    /// can't resolve with the element's own box, which would otherwise strand
    /// the pill at the middle of the field instead of beside the caret's line.
    /// The tell is that it matches the field exactly — real text is inset from
    /// it, even a select-all — so size alone can't be the test: a genuine
    /// multi-line selection is legitimately tall.
    private func lineRect(_ axRect: CGRect?, _ field: CGRect) -> CGRect? {
        guard let axRect else { return nil }
        let r = toCocoa(axRect)
        guard r.height > 0 else { return nil }
        let slop: CGFloat = 2
        let isFieldBox = abs(r.minX - field.minX) <= slop && abs(r.maxX - field.maxX) <= slop
            && abs(r.minY - field.minY) <= slop && abs(r.maxY - field.maxY) <= slop
        guard !isFieldBox else { return nil }
        // Nor anything outside the field (the web-area box is another stand-in
        // Chromium hands back).
        guard isInsideField(r, field) else { return nil }
        return r
    }

    private func isInsideField(_ rect: CGRect, _ field: CGRect) -> Bool {
        guard rect.height > 0 else { return false }
        let slack: CGFloat = 8
        return rect.minY >= field.minY - slack
            && rect.maxY <= field.maxY + slack
            && rect.minX >= field.minX - slack
            && rect.minX <= field.maxX
    }



    /// Split a range into per-line subranges at hard newlines (empty segments
    /// dropped) so multi-line ranges don't render as one union box.
    private static func splitAtNewlines(_ range: NSRange, in ns: NSString) -> [NSRange] {
        var out: [NSRange] = []
        var start = range.location
        let end = range.location + range.length
        var i = start
        while i < end {
            if ns.character(at: i) == 10 {
                if i > start { out.append(NSRange(location: start, length: i - start)) }
                start = i + 1
            }
            i += 1
        }
        if end > start { out.append(NSRange(location: start, length: end - start)) }
        return out
    }

    /// Expand a range to the whole sentence(s) it overlaps: back to the previous
    /// sentence terminator, forward to the next one. Matches the in-page logic.
    private func sentenceRange(covering range: NSRange, in ns: NSString) -> NSRange {
        // Newlines bound sentences too — chat text often has no .!? at all, and
        // without this the expansion swallows the entire field.
        let enders = CharacterSet(charactersIn: ".!?\n")
        func isEnder(_ i: Int) -> Bool {
            guard i >= 0, i < ns.length, let s = Unicode.Scalar(ns.character(at: i)) else { return false }
            return enders.contains(s)
        }
        func isSpace(_ i: Int) -> Bool {
            guard i >= 0, i < ns.length else { return false }
            return ns.character(at: i) <= 32
        }
        var start = range.location
        while start > 0, !isEnder(start - 1) { start -= 1 }
        while start < range.location, isSpace(start) { start += 1 }
        var end = range.location + range.length
        while end < ns.length, !isEnder(end - 1) { end += 1 }
        // Don't let the range end on newline(s) — write-back would eat the
        // paragraph break (never shrink past the original selection).
        while end > range.location + range.length, ns.character(at: end - 1) == 10 { end -= 1 }
        return NSRange(location: start, length: max(0, end - start))
    }

    /// A rect safe to draw a highlight for: inside the field and not absurdly
    /// large (some fields return document- or screen-sized rects).
    private func isSaneRect(_ rect: CGRect, in field: CGRect) -> Bool {
        isInsideField(rect, field)
            && rect.width > 0 && rect.width <= field.width + 8
            && rect.height <= 120
    }

    /// Resolve one character range to a screen rect (view coords) via
    /// AXBoundsForRange. Works on native controls and real <textarea>s.
    private func screenRect(for ns: NSRange, in element: AXUIElement) -> CGRect? {
        AX.bounds(of: CFRange(location: ns.location, length: ns.length), in: element).map(toCocoa)
    }

    /// AX gives global coords with a top-left origin; AppKit views use
    /// bottom-left. Flip against the primary screen's height. (Single-screen
    /// PoC — multi-monitor needs per-screen mapping.)
    /// The union of every display, in global (bottom-left origin) coords.
    private static func desktopFrame() -> NSRect {
        NSScreen.screens.reduce(NSRect.null) { $0.union($1.frame) }
    }

    /// Resize the overlay after a display change, and re-render at the new origin.
    private func fitOverlayToDesktop() {
        let desktop = Self.desktopFrame()
        guard desktop != window.frame else { return }
        window.setFrame(desktop, display: true)
        view.frame = NSRect(origin: .zero, size: desktop.size)
        morphPanel?.fit(to: desktop)
        Log.info(.ui, "displays changed, overlay resized", ["width": Int(desktop.width), "height": Int(desktop.height)])
        lastHighlightsKey = ""          // force a redraw at the new origin
        applyDetection(flagged, element: activeElement)
    }

    private func toCocoa(_ axRect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let y = primaryHeight - axRect.origin.y - axRect.size.height
        return CGRect(x: axRect.origin.x, y: y, width: axRect.size.width, height: axRect.size.height)
    }
}

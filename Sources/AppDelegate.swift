import AppKit

private let maxPending = 3
private let blinkDuration = 0.4   // Sekunden pro Blink-Phase

// ── Animations-Phase ───────────────────────────────────────────────────────────

private enum Phase {
    case idle
    case scrolling                              // scrollIn + scrollOut in einem
    case pauseInStream(until: Date)             // \p[N] getriggert
    case stickyBlink(phase: Int, until: Date, cmd: String?, blinks: Int)
    case stickyWait(cmd: String?)               // wartet auf Klick
    case defaultPause(until: Date)              // End-of-message Pause
    case standby(until: Date)                   // Standby-Text
    case opening(step: Int, msg: TickerMessage) // pill grows to the left, then shows msg
    case closing(step: Int)                     // pill shrinks back to the idle size
}

private let pillSteps = 6   // ticks for opening or closing the pill

// ── App Delegate ───────────────────────────────────────────────────────────────

class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItem: NSStatusItem!
    private var animTimer:  Timer?
    private var pauseItem:  NSMenuItem?
    private var config:     TickerConfig!

    // Zustand
    private var displayWidth: Int = 20
    private var tintColor: LEDColor?   // im Menü gewählte Grundfarbe, nil = Menüleiste
    private var phase: Phase = .idle
    private var userPaused = false
    private var idleRendered = false
    private var pillOpen = false        // pill is at message width

    // Aktuelle Scroll-Animation
    private var canvas:      [ColoredColumn] = []
    private var scrollOffset = 0
    private var pendingPauses: [PauseMarker] = []   // noch nicht getriggert
    private var currentMsg:  TickerMessage?          // für very-urgent Replay

    // Queue
    private var queue:     [TickerMessage] = []
    private let queueLock = NSLock()
    private var interrupted: TickerMessage? = nil    // sehr-dringend unterbrochene Msg

    // Recent messages and badge
    private let recent = RecentLog()
    private let activities = ActivityBoard()
    private var expiryTimer: Timer?

    // ── Setup ──────────────────────────────────────────────────────────────────

    // Load config before a launch-time GetURL event arrives (it is delivered
    // between willFinishLaunching and didFinishLaunching).
    func applicationWillFinishLaunching(_ notification: Notification) {
        config = loadConfig()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        displayWidth     = config.defaultWidth
        renderTransparent = config.transparent
        renderPill        = config.style == "pill"
        applyTint()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = ""

        // Klick-Handler
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.target = self
        statusItem.button?.sendAction(on: [.leftMouseUp])

        updateRenderScale()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        // Idle-Icon sofort zeigen — der Timer läuft erst, wenn es etwas zu
        // animieren gibt (siehe startTimer/stopTimer)
        setIdle()

        runSocketServer { [weak self] msg -> String in
            guard let self else { return "error" }
            var reply = "ok"
            DispatchQueue.main.sync { reply = self.receive(msg) }
            return reply
        }
    }

    /// Grundfarbe einer Nachricht. Im gefärbten Transparentmodus gilt die im Menü
    /// gewählte Farbe; \c[…] im Text überschreibt sie danach spaltenweise.
    private func baseColor() -> LEDColor {
        if renderPill { return tintColor ?? LEDColor.from(config.defaultColor) }
        if renderColoredTransparent, let tint = tintColor { return tint }
        return LEDColor.from(config.defaultColor)
    }

    private func currentIdleColor() -> LEDColor {
        baseColor()
    }

    // ── Pixeldichte ────────────────────────────────────────────────────────────
    //
    // Der Renderer schreibt Pixel direkt und braucht dafür die Auflösung des
    // Bildschirms, auf dem die Menüleiste liegt.

    private func updateRenderScale() {
        let s = statusItem.button?.window?.backingScaleFactor
             ?? NSScreen.main?.backingScaleFactor ?? 2
        renderScale = max(1, Int(s.rounded()))
    }

    @objc private func screensChanged() {
        let previous = renderScale
        updateRenderScale()
        guard renderScale != previous else { return }
        idleRendered = false
        if case .idle = phase { setIdle() }
    }

    // ── Animations-Timer ───────────────────────────────────────────────────────
    //
    // Der Timer läuft nur, solange sich etwas bewegt. Im Leerlauf (leere Queue,
    // sticky-Wartezustand, Ticker aus, pausiert) wird er gestoppt — sonst weckt
    // er den Prozess dauerhaft 1/scrollSpeed-mal pro Sekunde für nichts.
    // Alles, was wieder etwas zu tun gibt, ruft startTimer().

    private func startTimer() {
        guard animTimer == nil, config.tickerEnabled, !userPaused else { return }
        let timer = Timer(timeInterval: config.scrollSpeed, repeats: true) { [weak self] _ in
            self?.tick()
        }
        timer.tolerance = config.scrollSpeed * 0.1   // erlaubt dem Kernel, Wakeups zu bündeln
        RunLoop.main.add(timer, forMode: .common)
        animTimer = timer
    }

    private func stopTimer() {
        animTimer?.invalidate()
        animTimer = nil
    }

    // ── Menü ───────────────────────────────────────────────────────────────────

    @objc private func statusItemClicked() {
        if case .stickyWait(let cmd) = phase {
            if let id = currentMsg?.recentID { recent.markSeen(id); refreshBadge() }
            if let cmd = cmd {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                proc.arguments     = ["-c", cmd]
                try? proc.run()
            }
            phase = .scrolling
            startTimer()
        } else {
            recent.prune()
            statusItem.menu = buildMenu()
            recent.markAllSeen()
            refreshBadge()
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        pruneActivities()       // before Recent is built, so a timeout shows up in it

        let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = buildRecentMenu()
        menu.addItem(recentItem)
        menu.addItem(.separator())

        if !activities.isEmpty {
            for a in activities.items {
                let mins  = Int(Date().timeIntervalSince(a.started) / 60)
                let item  = NSMenuItem(title: "\(a.name) · \(a.state.rawValue), \(mins) min",
                                       action: #selector(removeActivity(_:)), keyEquivalent: "")
                item.target            = self
                item.representedObject = a.name
                item.toolTip           = "Click to remove"
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        // Ticker-Steuerung (nur wenn aktiv)
        if config.tickerEnabled {
            let ci = NSMenuItem(title: "Clear queue", action: #selector(clearQueue), keyEquivalent: "")
            ci.target = self
            menu.addItem(ci)
            menu.addItem(.separator())
            let pi = NSMenuItem(title: userPaused ? "Resume" : "Pause",
                                action: #selector(togglePause), keyEquivalent: "")
            pi.target = self
            pauseItem = pi
            menu.addItem(pi)
            menu.addItem(.separator())
        }

        // Farbe (nur im Transparentmodus — opak gilt defaultColor aus der Config)
        if config.transparent || renderPill {
            let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
            colorItem.submenu = buildColorMenu()
            menu.addItem(colorItem)
            menu.addItem(.separator())
        }

        let pillItem = NSMenuItem(title: "Pill", action: #selector(togglePill), keyEquivalent: "")
        pillItem.target = self
        pillItem.state  = renderPill ? .on : .off
        menu.addItem(pillItem)

        // Ticker-Toggle
        let tickerItem = NSMenuItem(title: "Ticker", action: #selector(toggleTickerEnabled),
                                    keyEquivalent: "")
        tickerItem.target = self
        tickerItem.state  = config.tickerEnabled ? .on : .off
        menu.addItem(tickerItem)
        menu.addItem(.separator())

        let qi = NSMenuItem(title: "Beenden", action: #selector(quit), keyEquivalent: "q")
        qi.target = self
        menu.addItem(qi)

        return menu
    }

    /// Messages of the last hour, newest first. Unseen ones carry a dot;
    /// clicking an entry copies its text.
    private func buildRecentMenu() -> NSMenu {
        let menu = NSMenu()
        guard !recent.entries.isEmpty else {
            let none = NSMenuItem(title: "No messages in the last hour", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return menu
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        for e in recent.entries {
            let short = e.text.count > 70 ? String(e.text.prefix(69)) + "…" : e.text
            let item  = NSMenuItem(title: "\(fmt.string(from: e.date))  \(short)",
                                   action: #selector(copyRecent(_:)), keyEquivalent: "")
            item.target            = self
            item.representedObject = e.text
            item.toolTip           = e.text.count > 70 ? e.text : nil
            if !e.seen {
                item.state      = .on
                item.onStateImage = NSImage(systemSymbolName: "circle.fill",
                                            accessibilityDescription: "unseen")?
                    .withSymbolConfiguration(.init(pointSize: 6, weight: .regular))
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func removeActivity(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        activities.remove(name)
        idleRendered = false
        if isIdle { setIdle() }
    }

    // ── Activities ─────────────────────────────────────────────────────────────

    private func handleActivity(_ msg: TickerMessage) -> String {
        guard let name = msg.name, !name.isEmpty else { return "error" }
        let color = msg.color.flatMap { LEDColor(rawValue: $0.lowercased()) }
        switch msg.kind {
        case .begin:
            activities.begin(name, color: color, lifetime: msg.lifetime)
        case .state:
            activities.set(name, state: ActivityState(rawValue: msg.state ?? "") ?? .running,
                           color: color)
        case .end:
            let failed = msg.state == "fail"
            activities.set(name, state: failed ? .fail : .ok, color: color)
            if failed { recent.add("\(name) failed"); refreshBadge() }
        default:
            break
        }
        idleRendered = false
        if isIdle { drawIdle() }
        startTimer()
        return "ok"
    }

    /// Drops activities past their deadline and notes the ones that never ended.
    private func pruneActivities() {
        let timedOut = activities.prune()
        guard !timedOut.isEmpty else { return }
        for a in timedOut { recent.add("\(a.name) timed out") }
        refreshBadge()
    }

    /// One animation frame while idle. Returns false when nothing is left to animate.
    private func animateActivities() -> Bool {
        pruneActivities()
        guard !activities.isEmpty else { return false }
        drawIdle()
        idleRendered = false        // the next setIdle must draw again
        return true
    }

    @objc private func copyRecent(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // ── Badge ──────────────────────────────────────────────────────────────────

    /// Redraws the idle icon if the badge state changed and re-arms the
    /// expiry timer for the oldest entry.
    private func refreshBadge() {
        recent.prune()
        idleRendered = false
        if case .idle = phase { setIdle() }

        expiryTimer?.invalidate()
        expiryTimer = nil
        guard let due = recent.nextExpiry else { return }
        let timer = Timer(fire: due, interval: 0, repeats: false) { [weak self] _ in
            self?.refreshBadge()
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }

    private func buildColorMenu() -> NSMenu {
        let menu    = NSMenu()
        let current = config.transparentColor.lowercased()
        // Nur die gängigen Grundfarben — \c[red] und \c[yellow] bleiben im Text
        // natürlich weiter möglich, sie brauchen nur keinen Menüeintrag.
        let entries = [("Adaptive (no colors)", "auto"),
                       ("Amber", "amber"),
                       ("Green", "green"),
                       ("White", "white"),
                       ("Black", "black")]
        for (title, key) in entries {
            let item = NSMenuItem(title: title, action: #selector(setTintColor(_:)), keyEquivalent: "")
            item.target           = self
            item.representedObject = key
            item.state            = (current == key) ? .on : .off
            menu.addItem(item)
            if key == "auto" { menu.addItem(.separator()) }
        }
        return menu
    }

    // ── Actions ────────────────────────────────────────────────────────────────

    @objc private func setTintColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        config.transparentColor = key
        saveConfig(config)
        applyTint()
        refreshDisplay()
    }

    /// "auto" (oder ein unbekannter Name) → Template, sonst gefärbt
    private func applyTint() {
        let key = config.transparentColor.lowercased()
        tintColor = key == "auto" ? nil : LEDColor(rawValue: key)
        renderColoredTransparent = renderTransparent && tintColor != nil
    }

    /// Zeichnet das aktuell Sichtbare in der neuen Farbe neu, ohne den Ablauf
    /// zu stören. Die laufende Nachricht wird neu aufgebaut, weil die Farben
    /// beim Erzeugen des Streams in die Spalten eingebacken werden.
    private func refreshDisplay() {
        idleRendered = false
        switch phase {
        case .idle:
            setIdle()

        case .standby:
            if let msg = currentMsg { showStandby(msg) }

        default:
            guard let msg = currentMsg, msg.kind == .scroll, !canvas.isEmpty else { break }
            let stream = buildScrollStream(text: msg.text, defaultColor: baseColor(),
                                           onClickCommand: msg.onClickCommand,
                                           customChars: config.customChars)
            let vc  = visCols(displayWidth: displayWidth)
            let pad = [ColoredColumn](repeating: ColoredColumn(value: 0, color: baseColor()), count: vc)
            let rebuilt = pad + stream.columns + pad
            // Gleicher Text, gleiche Breite → gleiche Geometrie; nur die Farben
            // ändern sich, Scrollposition und offene Pausen bleiben gültig.
            if rebuilt.count == canvas.count {
                canvas = rebuilt
                showScrollFrame()
            }
        }
    }

    @objc private func togglePill() {
        renderPill   = !renderPill
        config.style = renderPill ? "pill" : nil
        saveConfig(config)
        switch phase {
        case .opening(_, let msg):
            startMessage(msg)       // skip the animation, show the message
        case .closing:
            phase = .idle
        default:
            break
        }
        pillOpen = renderPill && !isIdle
        refreshDisplay()
    }

    private var isIdle: Bool {
        if case .idle = phase { return true }
        return false
    }

    @objc private func toggleTickerEnabled() {
        config.tickerEnabled.toggle()
        saveConfig(config)
        idleRendered = false
        if case .idle = phase { setIdle() }
        if config.tickerEnabled { startTimer() } else { stopTimer() }
    }

    @objc private func clearQueue() {
        clearAllMessages()
    }

    private func clearAllMessages() {
        queueLock.lock(); queue.removeAll(); queueLock.unlock()
        interrupted = nil
        currentMsg  = nil
        pillOpen    = false
        phase = .idle
        setIdle()
        stopTimer()
    }

    @objc private func togglePause() {
        userPaused = !userPaused
        pauseItem?.title = userPaused ? "Resume" : "Pause"
        if userPaused { stopTimer() } else { startTimer() }
    }

    @objc private func quit() {
        animTimer?.invalidate()
        unlink(socketPath)
        NSApp.terminate(nil)
    }

    // ── URL-Handler (milan://) ────────────────────────────────────────────────

    @objc func handleURL(_ event: NSAppleEventDescriptor,
                         withReply reply: NSAppleEventDescriptor) {
        guard let raw      = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let incoming = URL(string: raw),
              let host     = incoming.host
        else { return }
        let localPath = "/\(host)\(incoming.path)"
        let encoded   = localPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
                        ?? localPath
        guard let target = URL(string: "http://localhost:\(config.milanPort)\(encoded)") else { return }
        URLSession.shared.dataTask(with: target) { _, _, _ in }.resume()
    }

    // ── Empfang ────────────────────────────────────────────────────────────────

    @discardableResult
    private func receive(_ msg: TickerMessage) -> String {
        // getStatus und quit funktionieren auch bei deaktiviertem Ticker
        switch msg.kind {
        case .getStatus:
            return statusJSON()
        case .quit:
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return "ok"
        default:
            break
        }

        guard config.tickerEnabled else { return "disabled" }

        switch msg.kind {
        case .setWidth:
            if let w = msg.width, w >= 5 { displayWidth = w }
            return "ok"
        case .clearQueue:
            clearAllMessages()
            return "ok"
        case .begin, .state, .end:
            return handleActivity(msg)
        case .scroll, .standby:
            break
        case .getStatus, .quit:
            return "ok"   // bereits oben behandelt
        }

        var msg = msg
        msg.recentID = recent.add(msg.text)
        refreshBadge()

        switch msg.priority {
        case .normal:
            enqueue(msg)
        case .urgent:
            prependQueue(msg)
        case .veryUrgent:
            // Sofort starten statt einreihen — die unterbrochene Nachricht
            // wird danach von vorn wiederholt
            switch phase {
            case .scrolling, .pauseInStream, .defaultPause:
                interrupted = currentMsg
            case .opening(_, let waiting):
                interrupted = waiting
            default:
                break
            }
            beginMessage(msg)
        }
        startTimer()
        return "ok"
    }

    // ── Status ─────────────────────────────────────────────────────────────────

    private func statusJSON() -> String {
        let phaseName: String
        switch phase {
        case .idle:                    phaseName = "idle"
        case .scrolling:               phaseName = "scrolling"
        case .pauseInStream:           phaseName = "scrolling"
        case .defaultPause:            phaseName = "scrolling"
        case .stickyBlink, .stickyWait: phaseName = "sticky"
        case .standby:                 phaseName = "standby"
        case .opening:                 phaseName = "scrolling"
        case .closing:                 phaseName = "idle"
        }
        queueLock.lock()
        let count = queue.count
        queueLock.unlock()
        return "{\"phase\":\"\(phaseName)\",\"queue\":\(count),\"activities\":\(activities.items.count)}"
    }

    // ── Timer-Tick (Main-Thread) ───────────────────────────────────────────────

    private func tick() {
        guard config.tickerEnabled, !userPaused else { stopTimer(); return }

        switch phase {

        case .idle:
            if let saved = interrupted {
                interrupted = nil
                beginMessage(saved)
                return
            }
            guard let msg = dequeueNext() else {
                pillOpen = false
                if animateActivities() { return }
                setIdle(); stopTimer(); return
            }
            beginMessage(msg)

        case .scrolling:
            let vc = visCols(displayWidth: displayWidth)

            if let p = pendingPauses.first, p.at == scrollOffset {
                pendingPauses.removeFirst()
                triggerPause(p.kind)
                return
            }

            // Ende erst nach dem Pause-Check prüfen, sonst geht ein Marker
            // am Nachrichtenende verloren
            if canvas.count <= vc || scrollOffset >= canvas.count - vc {
                finishMessage()
                return
            }

            showScrollFrame()
            scrollOffset += 1

        case .pauseInStream(let until):
            if Date() >= until {
                phase = .scrolling
            }

        case .stickyBlink(let bphase, let until, let cmd, let blinks):
            if Date() >= until {
                let next = bphase + 1
                if next >= blinks * 2 {
                    showScrollFrame()
                    phase = .stickyWait(cmd: cmd)
                } else {
                    let on = (next % 2 != 0)
                    showScrollFrame(blank: !on)
                    phase = .stickyBlink(phase: next,
                                         until: Date().addingTimeInterval(blinkDuration),
                                         cmd: cmd, blinks: blinks)
                }
            }

        case .stickyWait:
            stopTimer()   // wartet auf Klick — statusItemClicked startet neu

        case .defaultPause(let until):
            if Date() >= until {
                phase = .scrolling
            }

        case .standby(let until):
            if Date() >= until {
                finishMessage()
            }

        case .opening(let step, let msg):
            let next = step + 1
            if next >= pillSteps {
                pillOpen = true
                startMessage(msg)
            } else {
                showPillTransition(step: next, opening: true)
                phase = .opening(step: next, msg: msg)
            }

        case .closing(let step):
            let next = step + 1
            if next >= pillSteps {
                pillOpen = false
                phase = .idle
                setIdle()
            } else {
                showPillTransition(step: next, opening: false)
                phase = .closing(step: next)
            }
        }
    }

    // ── Pill opening and closing ───────────────────────────────────────────────

    /// Starts a message; a closed pill opens first.
    private func beginMessage(_ msg: TickerMessage) {
        if renderPill && !pillOpen {
            idleRendered = false
            currentMsg   = nil
            showPillTransition(step: 0, opening: true)
            phase = .opening(step: 0, msg: msg)
        } else {
            startMessage(msg)
        }
    }

    /// End of a message. The pill stays open when another one is waiting.
    private func finishMessage() {
        queueLock.lock(); let waiting = !queue.isEmpty; queueLock.unlock()
        if renderPill && pillOpen && !waiting && interrupted == nil {
            showPillTransition(step: 0, opening: false)
            phase = .closing(step: 0)
        } else {
            phase = .idle
            if !renderPill { setIdle() }
        }
    }

    /// An empty pill between idle width and message width, eased out.
    private func showPillTransition(step: Int, opening: Bool) {
        let idleCols = pillIdleColumns(color: baseColor(), count: recent.unseenCount).count
        let fullCols = visCols(displayWidth: displayWidth)
        let t        = Double(step + 1) / Double(pillSteps)
        let eased    = 1 - (1 - t) * (1 - t)
        let f        = opening ? eased : 1 - eased
        let cols     = idleCols + Int((Double(fullCols - idleCols) * f).rounded())
        let blank    = [ColoredColumn](repeating: ColoredColumn(value: 0, color: baseColor()), count: cols)
        setImage(renderPillFrame(columns: blank, offset: 0, visibleCols: cols, widthCols: cols))
    }

    // ── Nachricht starten ──────────────────────────────────────────────────────

    private func startMessage(_ msg: TickerMessage) {
        idleRendered = false
        currentMsg = msg
        let defColor = baseColor()

        switch msg.kind {
        case .scroll:
            let stream   = buildScrollStream(text: msg.text, defaultColor: defColor,
                                              onClickCommand: msg.onClickCommand,
                                              customChars: config.customChars)
            let vc       = visCols(displayWidth: displayWidth)
            let pad      = [ColoredColumn](repeating: ColoredColumn(value: 0, color: defColor), count: vc)
            canvas       = pad + stream.columns + pad
            scrollOffset = 0

            var pauses   = stream.pauses.map { PauseMarker(at: $0.at + vc, kind: $0.kind) }
            let hasEarlyPause = pauses.contains { $0.at == vc }
            if !hasEarlyPause {
                pauses.insert(PauseMarker(at: vc, kind: .timed(seconds: config.defaultPause)), at: 0)
            }
            pendingPauses = pauses.sorted { $0.at < $1.at }
            phase         = .scrolling
            showScrollFrame()

        case .standby:
            showStandby(msg)
            phase = .standby(until: Date().addingTimeInterval(msg.duration))

        case .setWidth, .clearQueue, .getStatus, .quit, .begin, .state, .end:
            break
        }
    }

    private func showStandby(_ msg: TickerMessage) {
        if renderPill {
            let stream = buildScrollStream(text: msg.text, defaultColor: baseColor(),
                                           onClickCommand: nil, customChars: config.customChars)
            let vc   = visCols(displayWidth: displayWidth)
            var cols = Array(stream.columns.prefix(vc))
            cols += [ColoredColumn](repeating: ColoredColumn(value: 0, color: baseColor()),
                                    count: vc - cols.count)
            setImage(renderPillFrame(columns: cols, offset: 0, visibleCols: vc, widthCols: vc))
        } else {
            setImage(renderStandbyFrame(text: msg.text, displayWidth: displayWidth,
                                        defaultColor: baseColor(), customChars: config.customChars))
        }
    }

    // ── Pause auslösen ─────────────────────────────────────────────────────────

    private func triggerPause(_ kind: PauseKind) {
        switch kind {
        case .timed(let secs):
            phase = .pauseInStream(until: Date().addingTimeInterval(secs))
        case .sticky(let cmd, let blinks):
            if blinks == 0 {
                phase = .stickyWait(cmd: cmd)
            } else {
                showScrollFrame(blank: true)
                phase = .stickyBlink(phase: 0,
                                      until: Date().addingTimeInterval(blinkDuration),
                                      cmd: cmd, blinks: blinks)
            }
        }
    }

    // ── Darstellung ────────────────────────────────────────────────────────────

    private func showScrollFrame(blank: Bool = false) {
        if renderPill {
            let vc = visCols(displayWidth: displayWidth)
            setImage(renderPillFrame(columns: canvas, offset: scrollOffset, visibleCols: vc,
                                     widthCols: vc, blank: blank))
            return
        }
        let img = renderScrollFrame(columns: canvas, offset: scrollOffset,
                                     displayWidth: displayWidth, blank: blank)
        setImage(img)
    }

    private func setImage(_ img: NSImage) {
        statusItem.button?.image = img
        statusItem.button?.title = ""
    }

    private func setIdle() {
        guard !idleRendered else { return }
        idleRendered = true
        drawIdle()
    }

    /// The idle icon; a running activity takes the place of the arrow.
    private func drawIdle() {
        let lead = activities.shown.map { activityColumns($0, base: baseColor()) }
        if renderPill {
            setImage(renderPillIdle(color: baseColor(), count: recent.unseenCount, lead: lead))
        } else {
            setImage(renderIdleIcon(color: currentIdleColor(), badge: recent.hasUnseen, lead: lead))
        }
    }

    // ── Queue ──────────────────────────────────────────────────────────────────

    private func enqueue(_ msg: TickerMessage) {
        queueLock.lock()
        if queue.count >= maxPending { queue.removeFirst() }
        queue.append(msg)
        queueLock.unlock()
    }

    private func prependQueue(_ msg: TickerMessage) {
        queueLock.lock()
        queue.insert(msg, at: 0)
        queueLock.unlock()
    }

    private func dequeueNext() -> TickerMessage? {
        queueLock.lock()
        defer { queueLock.unlock() }
        return queue.isEmpty ? nil : queue.removeFirst()
    }
}

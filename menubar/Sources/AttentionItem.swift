import AppKit
import UserNotifications

// Third menu bar item: a bell with the number of Claude sessions waiting on the person (blue with
// the number at work when none waits), shown while one waits or works. Its menu lists the waiting
// ones, then those at work; a row opens its session in the Claude app. A session waiting five minutes brings one notification, which opens it too. Every
// 2 s the list also goes to ~/.claude/attention.json for the desktop mod.

enum AttentionFiles {
    static let claudeBundle = "com.anthropic.claudefordesktop"

    private static func url(_ variable: String, _ fallback: String) -> URL {
        let path = ProcessInfo.processInfo.environment[variable] ?? fallback
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    static let stateDir = url("CLAUDE_ATTENTION_DIR", "~/.claude/attention")
    static let externalDir = url("GEMINI_ATTENTION_DIR", "~/.gemini-limits/attention")
    static let listFile = url("CLAUDE_ATTENTION_FILE", "~/.claude/attention.json")
    /// When a turn that ended on screen was seen, by CLI id: `{"<cli id>": <epoch s>}`, kept across a relaunch.
    static let seenFile = url("CLAUDE_ATTENTION_SEEN_FILE", "~/.claude/attention-seen.json")
    static let appSessionsDir = url("CLAUDE_APP_SESSIONS_DIR",
                                    "~/Library/Application Support/Claude/claude-code-sessions")

    /// The mods' state files; an ended session's file is removed, as the mod cannot.
    static func readStates() -> [SessionStateFile] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: stateDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), let state = parseStateFile(data) else { return nil }
            if state.state == .ended {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return state
        }
    }

    static func readSeen() -> [String: TimeInterval] {
        guard let data = try? Data(contentsOf: seenFile) else { return [:] }
        return (try? JSONDecoder().decode([String: TimeInterval].self, from: data)) ?? [:]
    }

    static func writeSeen(_ seen: [String: TimeInterval]) {
        guard let data = try? JSONEncoder().encode(seen) else { return }
        try? data.write(to: seenFile, options: .atomic)
    }

    /// Antigravity hook state files (~/.gemini-limits/attention/*.json).
    static func readExternalStates() -> [ExternalSessionFile] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: externalDir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), let state = parseExternalStateFile(data) else { return nil }
            if state.state == .ended {
                try? FileManager.default.removeItem(at: file)
                return nil
            }
            return state
        }
    }

    static func markExternalSeen(id: String, at now: TimeInterval) {
        let file = externalDir.appendingPathComponent("\(id).json")
        guard let data = try? Data(contentsOf: file),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        object["seen_at"] = Int(now)
        if let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            try? encoded.write(to: file, options: .atomic)
        }
    }

    /// The Claude app's session files, parsed again only when one changed on disk.
    final class AppSessionCache {
        private var entries: [String: (modified: Date, session: AppSession?)] = [:]

        func sessions() -> [AppSession] {
            var seen: [String: (modified: Date, session: AppSession?)] = [:]
            let manager = FileManager.default
            let accounts = (try? manager.contentsOfDirectory(at: appSessionsDir, includingPropertiesForKeys: nil)) ?? []
            for account in accounts {
                for org in (try? manager.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                    let files = (try? manager.contentsOfDirectory(
                        at: org, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                    for file in files where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                            .contentModificationDate ?? .distantPast
                        if let cached = entries[file.path], cached.modified == modified {
                            seen[file.path] = cached
                        } else {
                            seen[file.path] = (modified, (try? Data(contentsOf: file)).flatMap(parseAppSession))
                        }
                    }
                }
            }
            entries = seen
            return seen.values.compactMap(\.session)
        }
    }

    /// Antigravity's own hook leaves a session `working` when the app quits without a Stop.
    static func antigravityIsRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.google.antigravity" }
    }

    static func claudeIsFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == claudeBundle
    }

    /// What `attention.json` lists: the waiting sessions, then those at work.
    static func listed(cache: AppSessionCache = AppSessionCache()) -> [WaitingSession] {
        let now = Date().timeIntervalSince1970
        let states = readStates()
        let apps = cache.sessions()
        let ext = readExternalStates()
        return mergeWaitingSessions(
                waitingSessions(states: states, apps: apps, claudeIsFrontmost: claudeIsFrontmost(), seen: readSeen()),
                externalWaitingSessions(states: ext, now: now))
            + mergeWorkingSessions(
                workingSessions(states: states, apps: apps, now: now),
                antigravityIsRunning() ? externalWorkingSessions(states: ext, now: now) : [])
    }

    static func open(_ link: String) {
        if link.hasPrefix("antigravity://open/") {
            let id = String(link.dropFirst("antigravity://open/".count))
            markExternalSeen(id: id, at: Date().timeIntervalSince1970)
            let appURL = URL(fileURLWithPath: "/Applications/Antigravity.app")
            if FileManager.default.fileExists(atPath: appURL.path) {
                NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
            }
            return
        }
        guard link.hasPrefix("claude://claude.ai/epitaxy/local_"), let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }
}

final class AttentionItem: NSObject, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let lang: Lang
    private let cache = AttentionFiles.AppSessionCache()
    private let startedAt = Date().timeIntervalSince1970
    private var timer: Timer?
    private var sessions: [WaitingSession] = []
    private var working: [WaitingSession] = []
    private var reminded: Set<String> = []
    private var seen = AttentionFiles.readSeen()

    init(lang: Lang) {
        self.lang = lang
        super.init()
    }

    func start() {
        statusItem.autosaveName = "claude-limits.attention"  // our own name, see AppDelegate
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        statusItem.isVisible = false
        statusItem.button?.toolTip = AttentionStrings.of(lang).tooltip
        UNUserNotificationCenter.current().delegate = self
        refresh()
        timer = Timer.scheduledTimer(timeInterval: 2, target: self, selector: #selector(tick),
                                     userInfo: nil, repeats: true)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        rebuildMenu()
    }

    @objc private func tick() {
        refresh()
    }

    private func refresh() {
        let now = Date().timeIntervalSince1970
        let states = AttentionFiles.readStates()
        let apps = cache.sessions()
        let ext = AttentionFiles.readExternalStates()
        let isFrontmost = AttentionFiles.claudeIsFrontmost()
        let marks = markSeen(seen, states: states, apps: apps, claudeIsFrontmost: isFrontmost, now: now)
        if marks != seen {
            seen = marks
            AttentionFiles.writeSeen(marks)
        }
        sessions = mergeWaitingSessions(
            waitingSessions(states: states, apps: apps, claudeIsFrontmost: isFrontmost, seen: marks),
            externalWaitingSessions(states: ext, now: now))
        working = mergeWorkingSessions(
            workingSessions(states: states, apps: apps, now: now),
            AttentionFiles.antigravityIsRunning() ? externalWorkingSessions(states: ext, now: now) : [])
        let json = attentionJSON(sessions + working, updatedAt: now)
        try? FileManager.default.createDirectory(at: AttentionFiles.listFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? Data((json + "\n").utf8).write(to: AttentionFiles.listFile, options: .atomic)
        draw(bell(sessions, working: working.count))
        remind(now: now)
    }

    private func draw(_ bell: Bell?) {
        guard let bell, let button = statusItem.button else {
            statusItem.isVisible = false
            return
        }
        button.image = RingIcon.bellImage(bell)
        seedStatusItemPosition("claude-limits.attention")
        statusItem.isVisible = true
    }

    private func remind(now: TimeInterval) {
        reminded.formIntersection(Set(sessions.map(\.episode)))
        for session in remindersDue(sessions, reminded: reminded, startedAt: startedAt, now: now) {
            reminded.insert(session.episode)
            let content = UNMutableNotificationContent()
            content.title = AttentionStrings.of(lang).reminderTitle
            content.body = attentionLine(session, now: now, lang: lang)
            content.sound = .default
            content.userInfo = ["link": session.link]
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "attention-\(session.episode)", content: content, trigger: nil))
        }
    }

    // Shown even while the menu holds the app active, as without a delegate.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // A press on a reminder opens its session; other notifications of the app carry no link.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let link = response.notification.request.content.userInfo["link"] as? String {
            AttentionFiles.open(link)
        }
        completionHandler()
    }

    private func rebuildMenu() {
        let now = Date().timeIntervalSince1970
        menu.removeAllItems()
        let strings = AttentionStrings.of(lang)
        let header = { (title: String) in
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            self.menu.addItem(item)
        }
        if !sessions.isEmpty { header(strings.waitingHeader(sessions.count)) }
        for session in sessions { addRow(session, now: now) }
        if !working.isEmpty {
            if !sessions.isEmpty { menu.addItem(.separator()) }
            header(strings.workingHeader(working.count))
        }
        for session in working { addRow(session, now: now) }
    }

    private func addRow(_ session: WaitingSession, now: TimeInterval) {
            let font = NSFont.menuFont(ofSize: 0)
            let line = attentionLine(session, now: now, lang: lang)
            let color: NSColor = session.state == .working ? .systemBlue
                : session.state == .permission ? .systemRed
                : session.state.isBlocking ? .systemOrange : .systemGreen
            let text = NSMutableAttributedString(string: "● ", attributes: [
                .font: font, .foregroundColor: color,
            ])
            text.append(NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            let item = NSMenuItem(title: line, action: #selector(openSession(_:)), keyEquivalent: "")
            item.attributedTitle = text
            item.representedObject = session.link
            item.target = self
            menu.addItem(item)
    }

    @objc private func openSession(_ sender: NSMenuItem) {
        if let link = sender.representedObject as? String { AttentionFiles.open(link) }
    }
}

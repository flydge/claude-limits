import Foundation

// Pure logic for the third menu bar item: Claude sessions waiting on the person. Each
// session's mod writes ~/.claude/attention/<cli id>.json; the Claude app keeps a file per
// session with its title, archive flag and when it was last opened. Gathered here into
// ~/.claude/attention.json for the desktop mod. No AppKit or system calls here.

enum AttentionState: String, Equatable {
    case working, permission, question, decision, done, ended

    /// Orange, at the head of the list: the person's answer or decision is wanted.
    var isBlocking: Bool { self == .permission || self == .question || self == .decision }
    /// Order in the lists: a permission prompt first (red), then a question or decision (orange),
    /// then a finished turn (green), then work.
    var rank: Int {
        switch self {
        case .permission: return 0
        case .question, .decision: return 1
        case .done: return 2
        case .working, .ended: return 3
        }
    }
}

/// `~/.claude/attention/<cli id>.json`, as the mod writes it.
struct SessionStateFile: Equatable {
    let cliId: String
    let state: AttentionState
    let since: TimeInterval
}

/// A session file of the Claude app (`claude-code-sessions/*/*/local_*.json`): only the
/// fields read here, `lastFocusedAt` in seconds.
struct AppSession: Equatable {
    let id: String
    let cliId: String
    let title: String
    let isArchived: Bool
    let lastFocusedAt: TimeInterval
    /// The app's last sign of the session doing anything, in seconds; 0 when the file has none.
    var lastActivityAt: TimeInterval = 0
    /// When a turn last opened or closed (`lastTurnEdgeAt`), in seconds; 0 when the file has none.
    var turnEdgeAt: TimeInterval = 0
    /// A turn is open now (`turnOpenAt` is set): the app drops the field when the turn closes.
    var isTurnOpen: Bool = false
    /// The app's own verdict on the last turn (`postTurnSummary.status_category`: completed,
    /// blocked, review_ready), only while it summarizes the last answer; nil while it is pending.
    var verdict: String? = nil
}

struct WaitingSession: Equatable {
    let id: String
    let cliId: String
    let title: String
    let state: AttentionState
    let since: TimeInterval
    var linkOverride: String? = nil

    /// Opens the session in the Claude app, or in Antigravity when `linkOverride` is set.
    var link: String { linkOverride ?? "claude://claude.ai/epitaxy/\(id)" }
    /// One waiting spell: a new state or a new start is a new one, reminded anew.
    var episode: String { "\(cliId)|\(state.rawValue)|\(Int(since))" }
}

/// The user's choice: one reminder once a session has waited five minutes.
let reminderAfter: TimeInterval = 300

func parseStateFile(_ data: Data) -> SessionStateFile? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let cliId = object["session_id"] as? String, !cliId.isEmpty,
          let state = (object["state"] as? String).flatMap(AttentionState.init(rawValue:)),
          let since = object["since"] as? Double else { return nil }
    return SessionStateFile(cliId: cliId, state: state, since: since)
}

func parseAppSession(_ data: Data) -> AppSession? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let id = object["sessionId"] as? String, id.hasPrefix("local_"),
          let cliId = object["cliSessionId"] as? String, !cliId.isEmpty else { return nil }
    let summary = object["postTurnSummary"] as? [String: Any]
    let lastAnswer = object["lastAssistantUuid"] as? String
    let summarized = summary?["summarizes_uuid"] as? String
    let verdict = lastAnswer != nil && summarized == lastAnswer ? summary?["status_category"] as? String : nil
    let turnOpenAt = object["turnOpenAt"]
    return AppSession(id: id, cliId: cliId, title: object["title"] as? String ?? "",
                      isArchived: object["isArchived"] as? Bool ?? false,
                      lastFocusedAt: (object["lastFocusedAt"] as? Double ?? 0) / 1000,
                      lastActivityAt: (object["lastActivityAt"] as? Double ?? 0) / 1000,
                      turnEdgeAt: (object["lastTurnEdgeAt"] as? Double ?? 0) / 1000,
                      isTurnOpen: turnOpenAt != nil && !(turnOpenAt is NSNull),
                      verdict: verdict)
}

/// A mod's `working` beside a closed turn is background work the turn left running (subagents,
/// shells): shown at work this long after the turn closed, then the app's verdict wins, so a
/// background loop that never ends cannot hold the session at work.
let backgroundWorkCeiling: TimeInterval = 1_800
/// A decision the app read from a turn that closed longer ago than this is no longer asked.
let decisionExpireAfter: TimeInterval = 86_400

/// The state to show for one Claude session and since when: the mod's state, corrected by the
/// app's verdict on a closed turn. The mod hears a decision only from the next-step box or a task
/// card; the app also hears one asked in prose (`blocked`). Permission prompts and questions are
/// the mod's alone.
func effectiveState(_ file: SessionStateFile, _ app: AppSession, now: TimeInterval) -> (AttentionState, TimeInterval) {
    guard !app.isTurnOpen, app.turnEdgeAt > 0, let verdict = app.verdict else { return (file.state, file.since) }
    let closedAt = app.turnEdgeAt
    switch file.state {
    case .done:
        break
    case .working:
        if now - closedAt < backgroundWorkCeiling { return (.working, file.since) }
    default:
        return (file.state, file.since)
    }
    if verdict == "blocked" {
        // An old question nobody answered is dropped (`ended` is never shown), not shown as done.
        return now - closedAt < decisionExpireAfter ? (.decision, closedAt) : (.ended, closedAt)
    }
    return (.done, closedAt)
}

/// The sessions to show. A session shows while it waits for permission, an answer, a decision
/// or a look at a finished turn, and only as a live session of the Claude app: one the app does not
/// know (a terminal session) or keeps archived is left out. A finished turn counts as seen
/// once the session was opened after it, or while it is the one on screen in a frontmost
/// Claude app. Permission prompts first, then questions and decisions, then finished ones; the longest
/// waiting first within each.
func waitingSessions(states: [SessionStateFile], apps: [AppSession], claudeIsFrontmost: Bool,
                     now: TimeInterval = Date().timeIntervalSince1970) -> [WaitingSession] {
    let byCli = latestByCli(apps)
    let onScreen = apps.max { $0.lastFocusedAt < $1.lastFocusedAt }?.id
    let withFile = Set(states.map(\.cliId))
    let fromFiles = states.compactMap { file -> WaitingSession? in
        guard let app = byCli[file.cliId], !app.isArchived else { return nil }
        let (state, since) = effectiveState(file, app, now: now)
        guard state.isBlocking || state == .done else { return nil }
        if state == .done {
            if app.lastFocusedAt > since { return nil }
            if claudeIsFrontmost && app.id == onScreen { return nil }
        }
        return WaitingSession(id: app.id, cliId: file.cliId, title: app.title, state: state, since: since)
    }
    // A decision the app still marks (`blocked`) for a session with no state file: the file was
    // lost, e.g. an app quit before mod 0.7.2 wrote `ended` over it. Read from the app alone.
    let orphans = byCli.values.compactMap { app -> WaitingSession? in
        guard !withFile.contains(app.cliId), !app.isArchived, !app.isTurnOpen, app.verdict == "blocked",
              app.turnEdgeAt > 0, now - app.turnEdgeAt < decisionExpireAfter else { return nil }
        return WaitingSession(id: app.id, cliId: app.cliId, title: app.title, state: .decision, since: app.turnEdgeAt)
    }
    return (fromFiles + orphans)
    .sorted {
        if $0.state.rank != $1.state.rank { return $0.state.rank < $1.state.rank }
        if $0.since != $1.since { return $0.since < $1.since }
        return $0.title < $1.title
    }
}

/// One app session per CLI session: the one focused last.
private func latestByCli(_ apps: [AppSession]) -> [String: AppSession] {
    var byCli: [String: AppSession] = [:]
    for app in apps where byCli[app.cliId].map({ app.lastFocusedAt > $0.lastFocusedAt }) ?? true {
        byCli[app.cliId] = app
    }
    return byCli
}

/// A `working` file older than this, with no activity in the app since, is a session that died
/// mid-turn (the app quit or crashed before `session.end`), not one still at work.
let workingStaleAfter: TimeInterval = 7200

/// Sessions of the Claude app at work now, for the band's second column and the bell's second list;
/// never counted as waiting, never reminded.
/// The longest at work first.
func workingSessions(states: [SessionStateFile], apps: [AppSession], now: TimeInterval) -> [WaitingSession] {
    let byCli = latestByCli(apps)
    return states.compactMap { file -> WaitingSession? in
        guard file.state == .working, let app = byCli[file.cliId], !app.isArchived,
              effectiveState(file, app, now: now).0 == .working,
              now - max(file.since, app.lastActivityAt) < workingStaleAfter else { return nil }
        return WaitingSession(id: app.id, cliId: file.cliId, title: app.title, state: .working, since: file.since)
    }
    .sorted { $0.since != $1.since ? $0.since < $1.since : $0.title < $1.title }
}

/// What the bell shows: nothing when no session waits or works; the number waiting, red while one
/// waits on a permission prompt, orange while one is otherwise blocked, green when they are only
/// done; blue with the number at work when none waits.
struct Bell: Equatable {
    let count: Int
    let isBlocking: Bool
    var working: Int = 0
    var needsPermission: Bool = false
}

func bell(_ sessions: [WaitingSession], working: Int = 0) -> Bell? {
    sessions.isEmpty && working == 0
        ? nil : Bell(count: sessions.count, isBlocking: sessions.contains { $0.state.isBlocking }, working: working,
                     needsPermission: sessions.contains { $0.state == .permission })
}

/// Sessions to remind of now: each waiting spell once, when it passes `reminderAfter`.
/// A spell that passed it before the app started is not reminded, so a login brings no burst.
func remindersDue(_ sessions: [WaitingSession], reminded: Set<String>, startedAt: TimeInterval,
                  now: TimeInterval) -> [WaitingSession] {
    sessions.filter {
        now - $0.since >= reminderAfter && $0.since + reminderAfter >= startedAt && !reminded.contains($0.episode)
    }
}

struct AttentionStrings {
    let permission, question, decision, done, working, minutes, untitled, tooltip, reminderTitle: String
    let waitingHeader, workingHeader: (Int) -> String

    static func of(_ lang: Lang) -> AttentionStrings {
        switch lang {
        case .ru:
            return AttentionStrings(permission: "нужно разрешение", question: "вопрос", decision: "ждёт решения",
                                    done: "готово", working: "в работе",
                                    minutes: "мин", untitled: "Сессия без названия",
                                    tooltip: "Сессии Claude: ждут ответа и в работе",
                                    reminderTitle: "Claude ждёт ответа",
                                    waitingHeader: { "Ждут \($0)" }, workingHeader: { "В работе \($0)" })
        case .en:
            return AttentionStrings(permission: "needs permission", question: "has a question",
                                    decision: "needs your decision", done: "done", working: "working",
                                    minutes: "min", untitled: "Untitled session",
                                    tooltip: "Claude sessions waiting for you and at work",
                                    reminderTitle: "Claude is waiting for you",
                                    waitingHeader: { "Waiting \($0)" }, workingHeader: { "Working \($0)" })
        }
    }

    func label(_ state: AttentionState) -> String {
        switch state {
        case .permission: return permission
        case .question: return question
        case .decision: return decision
        case .working: return working
        default: return done
        }
    }
}

/// `Пепельная дорога · нужно разрешение · 3 мин`
func attentionLine(_ session: WaitingSession, now: TimeInterval, lang: Lang) -> String {
    let text = AttentionStrings.of(lang)
    let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let minutes = max(0, Int((now - session.since) / 60))
    return "\(title.isEmpty ? text.untitled : title) · \(text.label(session.state)) · \(minutes) \(text.minutes)"
}

/// `~/.claude/attention.json` and `ClaudeLimits --attention-json`, read by the desktop mod.
func attentionJSON(_ sessions: [WaitingSession], updatedAt: TimeInterval? = nil) -> String {
    var object: [String: Any] = [:]
    if let updatedAt { object["updated_at"] = Int(updatedAt) }
    object["sessions"] = sessions.map {
        ["id": $0.id, "cli_id": $0.cliId, "title": $0.title, "state": $0.state.rawValue,
         "since": Int($0.since), "link": $0.link] as [String: Any]
    }
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return "{}" }
    return String(decoding: data, as: UTF8.self)
}

// MARK: - Antigravity (agy) sessions in the shared attention bell (~/.gemini-limits/attention/*.json)

struct ExternalSessionFile: Equatable {
    let id: String
    let title: String
    let state: AttentionState
    let since: TimeInterval
    var seenAt: TimeInterval = 0
}

let externalWorkingStaleAfter: TimeInterval = 900    // 15 min without hook activity
let externalDoneExpireAfter: TimeInterval = 7_200    // 2 h for unclicked finished turns
let externalBlockingExpireAfter: TimeInterval = 43_200  // 12 h: agy's hook never clears a decision

func parseExternalStateFile(_ data: Data) -> ExternalSessionFile? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let id = object["session_id"] as? String, !id.isEmpty,
          let state = (object["state"] as? String).flatMap(AttentionState.init(rawValue:)),
          let since = (object["since"] as? NSNumber)?.doubleValue else { return nil }
    let title = (object["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let seenAt = (object["seen_at"] as? NSNumber)?.doubleValue ?? 0
    return ExternalSessionFile(id: id, title: title, state: state, since: since, seenAt: seenAt)
}

private func externalTitle(_ raw: String) -> String {
    let clipped = raw.count > 38 ? String(raw.prefix(37)) + "…" : raw
    return "Antigravity · \(clipped)"
}

func externalWaitingSessions(states: [ExternalSessionFile], now: TimeInterval) -> [WaitingSession] {
    states.compactMap { file -> WaitingSession? in
        guard !file.title.isEmpty, file.state.isBlocking, file.seenAt < file.since,
              now - file.since < externalBlockingExpireAfter else { return nil }
        return WaitingSession(id: "agy_\(file.id)", cliId: "agy_\(file.id)",
                              title: externalTitle(file.title), state: file.state, since: file.since,
                              linkOverride: "antigravity://open/\(file.id)")
    }
}

func externalWorkingSessions(states: [ExternalSessionFile], now: TimeInterval) -> [WaitingSession] {
    states.compactMap { file -> WaitingSession? in
        guard !file.title.isEmpty, file.state == .working,
              now - file.since < externalWorkingStaleAfter else { return nil }
        return WaitingSession(id: "agy_\(file.id)", cliId: "agy_\(file.id)",
                              title: externalTitle(file.title), state: .working, since: file.since,
                              linkOverride: "antigravity://open/\(file.id)")
    }
}

func mergeWaitingSessions(_ a: [WaitingSession], _ b: [WaitingSession]) -> [WaitingSession] {
    (a + b).sorted {
        if $0.state.rank != $1.state.rank { return $0.state.rank < $1.state.rank }
        if $0.since != $1.since { return $0.since < $1.since }
        return $0.title < $1.title
    }
}

func mergeWorkingSessions(_ a: [WaitingSession], _ b: [WaitingSession]) -> [WaitingSession] {
    (a + b).sorted { $0.since != $1.since ? $0.since < $1.since : $0.title < $1.title }
}

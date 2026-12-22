import Foundation

// Pure logic for the third menu bar item: Claude sessions waiting on the person. Each
// session's mod writes ~/.claude/attention/<cli id>.json; the Claude app keeps a file per
// session with its title, archive flag and when it was last opened. Gathered here into
// ~/.claude/attention.json for the desktop mod. No AppKit or system calls here.

enum AttentionState: String, Equatable {
    case working, permission, question, decision, done, ended

    /// Orange, at the head of the list: the person's answer or decision is wanted.
    var isBlocking: Bool { self == .permission || self == .question || self == .decision }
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
    /// When the open turn began (`turnOpenAt`), in seconds; 0 while no turn is open.
    var turnOpenAt: TimeInterval = 0
    /// When the question the app still holds for the person was asked (`standingAsk.at`), in seconds; 0 for none.
    var standingAskAt: TimeInterval = 0
    /// The last turn did not finish: the person stopped it or its process died.
    var wasCutShort: Bool = false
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
    let standingAsk = object["standingAsk"] as? [String: Any]
    return AppSession(id: id, cliId: cliId, title: object["title"] as? String ?? "",
                      isArchived: object["isArchived"] as? Bool ?? false,
                      lastFocusedAt: (object["lastFocusedAt"] as? Double ?? 0) / 1000,
                      lastActivityAt: (object["lastActivityAt"] as? Double ?? 0) / 1000,
                      turnEdgeAt: (object["lastTurnEdgeAt"] as? Double ?? 0) / 1000,
                      isTurnOpen: turnOpenAt != nil && !(turnOpenAt is NSNull),
                      verdict: verdict,
                      turnOpenAt: (turnOpenAt as? Double ?? 0) / 1000,
                      standingAskAt: (standingAsk?["at"] as? Double ?? 0) / 1000,
                      wasCutShort: object["lastTurnStopped"] as? Bool ?? false || object["lastTurnCutShort"] as? Bool ?? false)
}

/// A mod's `working` beside a closed turn is background work the turn left running (subagents,
/// shells): shown at work this long after the turn closed, then the app's verdict wins, so a
/// background loop that never ends cannot hold the session at work.
let backgroundWorkCeiling: TimeInterval = 1_800
/// A decision the app read from a turn that closed longer ago than this is no longer asked.
let decisionExpireAfter: TimeInterval = 86_400

/// The app holds an unanswered question of the next-step box this long, then drops it.
let standingAskExpireAfter: TimeInterval = 7 * 86_400
/// The app's summary of a closed turn comes within seconds; past this it is not coming.
let verdictPendingFor: TimeInterval = 600

/// What to show for one Claude session. `goesOnceSeen`: opening the session is enough to drop it,
/// as with a finished turn or a proposed task card; a question put to the person is not.
struct EffectiveState: Equatable {
    let state: AttentionState
    let since: TimeInterval
    var goesOnceSeen = false
}

/// The mod's state, corrected by what the app knows of the session's turn. The mod hears a decision
/// only from the next-step box or a task card, and nothing once its process is gone; the app also
/// hears one asked in prose (`blocked`), a turn cut short, and whether a question still stands.
/// `ended` is never shown.
func effectiveState(_ file: SessionStateFile, _ app: AppSession, now: TimeInterval) -> EffectiveState {
    let asIs = EffectiveState(state: file.state, since: file.since, goesOnceSeen: file.state == .done)
    if app.isTurnOpen {
        switch file.state {
        case .working:
            // The mod's start moves with every prompt inside the turn; the app's does not.
            return EffectiveState(state: .working, since: app.turnOpenAt > 0 ? app.turnOpenAt : file.since)
        case .done, .decision:
            // Opened after the mod's last word: a start the mod missed, not the turn closing now.
            return app.turnOpenAt > file.since ? EffectiveState(state: .working, since: app.turnOpenAt) : asIs
        default:
            return asIs
        }
    }
    let closedAt = app.turnEdgeAt
    guard closedAt > 0 else { return asIs }
    switch file.state {
    case .permission, .question:
        // A prompt raised after the turn closed is a background subagent's; an older one died with its turn.
        if file.since >= closedAt { return asIs }
        if app.wasCutShort { return EffectiveState(state: .ended, since: closedAt) }
    case .working:
        if app.wasCutShort && closedAt >= file.since { return EffectiveState(state: .ended, since: closedAt) }
        if now - closedAt < backgroundWorkCeiling { return asIs }
    default:
        break
    }
    // The question of the next-step box: the app keeps it until it is answered. One the mod did not
    // mark shows for a day, like a question asked in prose.
    let askedFor = now - app.standingAskAt
    if app.standingAskAt > 0, askedFor < (file.state == .decision ? standingAskExpireAfter : decisionExpireAfter) {
        return EffectiveState(state: .decision, since: app.standingAskAt)
    }
    guard let verdict = app.verdict else {
        if file.state == .decision {
            return EffectiveState(state: .decision, since: file.since, goesOnceSeen: now - closedAt > verdictPendingFor)
        }
        return file.state == .done ? asIs : EffectiveState(state: .done, since: closedAt, goesOnceSeen: true)
    }
    if verdict == "blocked" {
        // An old question nobody answered is dropped, not shown as done.
        return EffectiveState(state: now - closedAt < decisionExpireAfter ? .decision : .ended, since: closedAt)
    }
    // Marked by the mod though nothing is asked: a proposed task card.
    return EffectiveState(state: file.state == .decision ? .decision : .done, since: closedAt, goesOnceSeen: true)
}

/// The session on screen: the one opened last, while the Claude app is frontmost.
private func onScreen(_ apps: [AppSession], claudeIsFrontmost: Bool) -> AppSession? {
    claudeIsFrontmost ? apps.max { $0.lastFocusedAt < $1.lastFocusedAt } : nil
}

/// Remembers a turn that ended in the session on screen as seen. The app stamps a session only when
/// it is opened, so without this a turn watched to its end came back as unseen on the switch to
/// another session. Marks of sessions without a state file are dropped.
func markSeen(_ seen: [String: TimeInterval], states: [SessionStateFile], apps: [AppSession], claudeIsFrontmost: Bool,
              now: TimeInterval) -> [String: TimeInterval] {
    let known = Set(states.map(\.cliId))
    var marks = seen.filter { known.contains($0.key) }
    guard let app = onScreen(apps, claudeIsFrontmost: claudeIsFrontmost),
          let file = states.first(where: { $0.cliId == app.cliId }) else { return marks }
    let shown = effectiveState(file, app, now: now)
    if shown.goesOnceSeen && (marks[app.cliId] ?? 0) < shown.since { marks[app.cliId] = now }
    return marks
}

/// The sessions to show. A session shows while it waits for permission, an answer, a decision
/// or a look at a finished turn, and only as a live session of the Claude app: one the app does not
/// know (a terminal session) or keeps archived is left out. A finished turn counts as seen
/// once the session was opened after it, while it is the one on screen in a frontmost
/// Claude app, or when it was on screen then (`seen`, by CLI id). In `waitingOrder`.
func waitingSessions(states: [SessionStateFile], apps: [AppSession], claudeIsFrontmost: Bool, seen: [String: TimeInterval] = [:],
                     now: TimeInterval = Date().timeIntervalSince1970) -> [WaitingSession] {
    let byCli = latestByCli(apps)
    let current = onScreen(apps, claudeIsFrontmost: claudeIsFrontmost)?.id
    let withFile = Set(states.map(\.cliId))
    let fromFiles = states.compactMap { file -> WaitingSession? in
        guard let app = byCli[file.cliId], !app.isArchived else { return nil }
        let shown = effectiveState(file, app, now: now)
        guard shown.state.isBlocking || shown.state == .done else { return nil }
        if shown.goesOnceSeen,
           app.lastFocusedAt > shown.since || (seen[file.cliId] ?? 0) >= shown.since || app.id == current { return nil }
        return WaitingSession(id: app.id, cliId: file.cliId, title: app.title, state: shown.state, since: shown.since)
    }
    // A decision the app still marks (`blocked`) for a session with no state file: the file was
    // lost, e.g. an app quit before mod 0.7.2 wrote `ended` over it. Read from the app alone.
    let orphans = byCli.values.compactMap { app -> WaitingSession? in
        guard !withFile.contains(app.cliId), !app.isArchived, !app.isTurnOpen, app.verdict == "blocked",
              app.turnEdgeAt > 0, now - app.turnEdgeAt < decisionExpireAfter else { return nil }
        return WaitingSession(id: app.id, cliId: app.cliId, title: app.title, state: .decision, since: app.turnEdgeAt)
    }
    return (fromFiles + orphans).sorted(by: waitingOrder)
}

/// The shortest time first, down to the longest (22.12.2026).
func newestFirst(_ a: WaitingSession, _ b: WaitingSession) -> Bool {
    a.since != b.since ? a.since > b.since : a.title < b.title
}

/// A permission prompt on top (09.12.2026), then the shortest wait first whatever its kind.
func waitingOrder(_ a: WaitingSession, _ b: WaitingSession) -> Bool {
    (a.state == .permission) != (b.state == .permission) ? a.state == .permission : newestFirst(a, b)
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
/// The shortest at work first.
func workingSessions(states: [SessionStateFile], apps: [AppSession], now: TimeInterval) -> [WaitingSession] {
    let byCli = latestByCli(apps)
    let withFile = Set(states.map(\.cliId))
    let fromFiles = states.compactMap { file -> WaitingSession? in
        guard let app = byCli[file.cliId], !app.isArchived else { return nil }
        let shown = effectiveState(file, app, now: now)
        guard shown.state == .working, now - max(file.since, app.lastActivityAt) < workingStaleAfter else { return nil }
        return WaitingSession(id: app.id, cliId: file.cliId, title: app.title, state: .working, since: shown.since)
    }
    // A turn the app has open for a session the mod wrote nothing for.
    let orphans = byCli.values.compactMap { app -> WaitingSession? in
        guard !withFile.contains(app.cliId), !app.isArchived, app.isTurnOpen, app.turnOpenAt > 0,
              now - max(app.turnOpenAt, app.lastActivityAt) < workingStaleAfter else { return nil }
        return WaitingSession(id: app.id, cliId: app.cliId, title: app.title, state: .working, since: app.turnOpenAt)
    }
    return (fromFiles + orphans).sorted(by: newestFirst)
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
    /// The hook's last sign of the session; `since` in files that lack it.
    var updatedAt: TimeInterval = 0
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
    let updatedAt = (object["updated_at"] as? NSNumber)?.doubleValue ?? since
    return ExternalSessionFile(id: id, title: title, state: state, since: since, seenAt: seenAt, updatedAt: updatedAt)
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
              now - max(file.since, file.updatedAt) < externalWorkingStaleAfter else { return nil }
        return WaitingSession(id: "agy_\(file.id)", cliId: "agy_\(file.id)",
                              title: externalTitle(file.title), state: .working, since: file.since,
                              linkOverride: "antigravity://open/\(file.id)")
    }
}

func mergeWaitingSessions(_ a: [WaitingSession], _ b: [WaitingSession]) -> [WaitingSession] {
    (a + b).sorted(by: waitingOrder)
}

func mergeWorkingSessions(_ a: [WaitingSession], _ b: [WaitingSession]) -> [WaitingSession] {
    (a + b).sorted(by: newestFirst)
}

import Foundation

var failures = 0

func check<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("ok   \(name)")
    } else {
        print("FAIL \(name)\n  expected: \(expected)\n  actual:   \(actual)")
        failures += 1
    }
}

var utc = Calendar(identifier: .gregorian)
utc.timeZone = TimeZone(identifier: "UTC")!
let now: TimeInterval = 1_760_958_000  // Mon 2025-10-20 11:00 UTC

let both = #"{"updated_at":1760958000,"five_hour":{"used_percentage":42.5,"resets_at":1760965800},"seven_day":{"used_percentage":18,"resets_at":1761314400}}"#
check("parse both", parseSnapshot(Data(both.utf8)),
      Snapshot(updatedAt: now,
               fiveHour: LimitWindow(usedPercentage: 42.5, resetsAt: 1_760_965_800),
               sevenDay: LimitWindow(usedPercentage: 18, resetsAt: 1_761_314_400)))
check("parse five hour only",
      parseSnapshot(Data(#"{"updated_at":1,"five_hour":{"used_percentage":1,"resets_at":2}}"#.utf8))?.sevenDay, nil)
check("parse invalid", parseSnapshot(Data("not json".utf8)), nil)
check("parse without updated_at",
      parseSnapshot(Data(#"{"five_hour":{"used_percentage":1,"resets_at":2}}"#.utf8)), nil)

check("59.9 ok", level(for: 59.9), .ok)
check("60 warn", level(for: 60), .warn)
check("84.9 warn", level(for: 84.9), .warn)
check("85 danger", level(for: 85), .danger)

let w62 = LimitWindow(usedPercentage: 62, resetsAt: now + 3_600)
check("ring normal", ringState(w62, updatedAt: now, now: now),
      .normal(fraction: 0.62, level: .warn, label: "62"))
check("ring exhausted",
      ringState(LimitWindow(usedPercentage: 104, resetsAt: now + 60), updatedAt: now, now: now), .exhausted)
check("ring stale", ringState(w62, updatedAt: now - 1_801, now: now), .stale(fraction: 0.62, label: "62"))
check("ring not yet stale", ringState(w62, updatedAt: now - 1_800, now: now),
      .normal(fraction: 0.62, level: .warn, label: "62"))
check("ring reset passed",
      ringState(LimitWindow(usedPercentage: 62, resetsAt: now), updatedAt: now, now: now), .empty)
check("ring no window", ringState(nil, updatedAt: now, now: now), .empty)
check("ring no file", ringState(w62, updatedAt: nil, now: now), .empty)
check("ring label caps at 99",
      ringState(LimitWindow(usedPercentage: 99.75, resetsAt: now + 60), updatedAt: now, now: now),
      .normal(fraction: 0.9975, level: .danger, label: "99"))

check("clock same day", formatClock(now + 7_800, now: now, calendar: utc, lang: .ru), "13:10")
check("clock other day", formatClock(now + 356_400, now: now, calendar: utc, lang: .ru), "пт 14:00")

let fast = LimitWindow(usedPercentage: 62, resetsAt: now + 10_800)  // 2h into the 5h window
check("forecast before reset",
      forecastExhaustion(fast, kind: .fiveHour, now: now).map { formatClock($0, now: now, calendar: utc, lang: .ru) }, "12:13")
check("no forecast early in window",
      forecastExhaustion(LimitWindow(usedPercentage: 30, resetsAt: now + 17_700), kind: .fiveHour, now: now), nil)
check("no forecast when it lasts",
      forecastExhaustion(LimitWindow(usedPercentage: 18, resetsAt: now + 356_400), kind: .sevenDay, now: now), nil)
check("no forecast at zero",
      forecastExhaustion(LimitWindow(usedPercentage: 0, resetsAt: now + 10_800), kind: .fiveHour, now: now), nil)

check("window line", windowLine(title: "5 часов", fast, now: now, calendar: utc, lang: .ru), "5 часов: 62% · сброс в 14:00")
check("window line reset",
      windowLine(title: "Неделя", LimitWindow(usedPercentage: 5, resetsAt: now - 1), now: now, calendar: utc, lang: .ru),
      "Неделя: сброшен")
check("window line missing", windowLine(title: "Неделя", nil, now: now, calendar: utc, lang: .ru), "Неделя: нет данных")
check("forecast line", forecastLine(fast, kind: .fiveHour, now: now, calendar: utc, lang: .ru), "в таком темпе кончится ~12:13")
check("updated just now", updatedLine(now - 30, now: now, lang: .ru), "обновлено только что")
check("updated minutes", updatedLine(now - 150, now: now, lang: .ru), "обновлено 2 мин назад")
check("updated hours", updatedLine(now - 7_300, now: now, lang: .ru), "обновлено 2 ч назад")
check("updated never", updatedLine(nil, now: now, lang: .ru), "нет данных: запустите Claude Code")

check("lang override wins", Lang.resolve(override: "ru", preferred: ["en-US"]), .ru)
check("lang from system", Lang.resolve(override: nil, preferred: ["ru-BY", "en-US"]), .ru)
check("empty override uses system", Lang.resolve(override: "", preferred: ["en-US"]), .en)
check("other languages are english", Lang.resolve(override: nil, preferred: ["de-DE"]), .en)
check("no languages is english", Lang.resolve(override: nil, preferred: []), .en)
check("english window line", windowLine(title: "5 hours", fast, now: now, calendar: utc, lang: .en),
      "5 hours: 62% · resets 14:00")
check("english other day", formatClock(now + 356_400, now: now, calendar: utc, lang: .en), "Fri 14:00")
check("english forecast", forecastLine(fast, kind: .fiveHour, now: now, calendar: utc, lang: .en),
      "at this pace runs out ~12:13")
check("english reset", windowLine(title: "Week", LimitWindow(usedPercentage: 5, resetsAt: now - 1), now: now,
                                  calendar: utc, lang: .en), "Week: reset")
check("english updated", updatedLine(now - 150, now: now, lang: .en), "updated 2 min ago")
check("english never", updatedLine(nil, now: now, lang: .en), "no data: run Claude Code")

// System item
let gib64: UInt64 = 1_073_741_824
func mem(used: UInt64, swap: UInt64 = 0, pressure: Pressure = .normal) -> MemoryReading {
    MemoryReading(total: 48 * gib64, used: used * gib64, compressed: 20 * gib64, swapUsed: swap * gib64,
                  pressure: pressure)
}
check("pressure from sysctl", [1, 2, 4, 0].map { Pressure(sysctlLevel: $0) }, [.normal, .warn, .critical, .normal])
check("memory ok", memoryLevel(mem(used: 40)), .ok)
check("memory pressure warn", memoryLevel(mem(used: 40, pressure: .warn)), .warn)
check("memory pressure critical", memoryLevel(mem(used: 40, pressure: .critical)), .danger)
check("swap quarter of ram warns", memoryLevel(mem(used: 40, swap: 12)), .warn)
check("swap half of ram is danger", memoryLevel(mem(used: 40, swap: 24, pressure: .warn)), .danger)
check("memory ring", memoryRing(mem(used: 42, swap: 29, pressure: .warn)),
      .normal(fraction: 0.875, level: .danger, label: "88"))
check("memory ring missing", memoryRing(nil), .empty)

let tb: UInt64 = 995_000_000_000
check("disk ok", diskLevel(DiskReading(total: tb, available: 50_000_000_000)), .ok)
check("disk warn", diskLevel(DiskReading(total: tb, available: 49_999_999_999)), .warn)
check("disk danger", diskLevel(DiskReading(total: tb, available: 19_200_000_000)), .danger)
check("disk ring", diskRing(DiskReading(total: tb, available: 19_200_000_000)),
      .normal(fraction: 1 - 19.2 / 995, level: .danger, label: "98"))
check("disk ring available above total", diskRing(DiskReading(total: 10, available: 20)),
      .normal(fraction: 0, level: .danger, label: "0"))

check("alert on fall into red", shouldAlert(previous: .warn, current: .danger, lastAlert: nil, now: now), true)
check("alert at launch in red", shouldAlert(previous: nil, current: .danger, lastAlert: nil, now: now), true)
check("no alert while staying red", shouldAlert(previous: .danger, current: .danger, lastAlert: nil, now: now), false)
check("no alert outside red", shouldAlert(previous: .ok, current: .warn, lastAlert: nil, now: now), false)
check("no alert within cooldown", shouldAlert(previous: .warn, current: .danger, lastAlert: now - 1_799, now: now), false)
check("alert after cooldown", shouldAlert(previous: .warn, current: .danger, lastAlert: now - 1_800, now: now), true)

check("app from helper", appName(fromPath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"), "Google Chrome")
check("app claude code in desktop", appName(fromPath: "/Users/u/Library/Application Support/Claude/claude-code/2.1.299/4fa9/claude.app/Contents/MacOS/claude"), "Claude Code")
check("app claude code cli", appName(fromPath: "/Users/u/.local/share/claude/versions/2.1.299"), "Claude Code")
check("app plain binary", appName(fromPath: "/opt/homebrew/Cellar/node/24.1.0/bin/node"), "node")
check("group processes", groupProcesses([
    (path: "/Applications/Claude.app/Contents/MacOS/Claude", footprint: 3),
    (path: "/usr/local/bin/node", footprint: 4),
    (path: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper", footprint: 2),
    (path: "/bin/zsh", footprint: 1),
], limit: 2), [ProcessGroup(name: "Claude", count: 2, footprint: 5), ProcessGroup(name: "node", count: 1, footprint: 4)])

check("size one decimal ru", formatSize(45_500_000_000, unit: gigabyte, lang: .ru), "45,5")
check("size whole", formatSize(48 * gib64, unit: gibibyte, lang: .en), "48")
check("size above hundred", formatSize(994_700_000_000, unit: gigabyte, lang: .en), "995")
check("memory line ru", memoryLine(mem(used: 42, swap: 29, pressure: .warn), lang: .ru),
      "Память: занято 42 из 48 ГБ · давление: высокое")
check("memory line en", memoryLine(mem(used: 42, pressure: .critical), lang: .en),
      "Memory: used 42 of 48 GB · pressure: critical")
check("memory detail", memoryDetailLine(mem(used: 42, swap: 29), lang: .ru), "сжато 20 ГБ · своп 29 ГБ")
check("disk line ru", diskLine(DiskReading(total: tb, available: 19_200_000_000), lang: .ru),
      "Диск: свободно 19,2 из 995 ГБ")
check("disk line missing", diskLine(nil, lang: .en), "Disk: no data")
check("process line", processLine(ProcessGroup(name: "ChatGPT", count: 292, footprint: 25_340_000_000), lang: .ru),
      "ChatGPT ×292 · 23,6 ГБ")
check("process line single", processLine(ProcessGroup(name: "Xogot", count: 1, footprint: 2 * gib64), lang: .en),
      "Xogot · 2 GB")

check("system json", systemJSON(memory: mem(used: 42, swap: 29, pressure: .warn),
                                disk: DiskReading(total: 100, available: 10),
                                top: [ProcessGroup(name: "node", count: 2, footprint: 5)]),
      #"{"disk":{"available":10,"level":"danger","total":100},"memory":{"compressed":21474836480,"level":"danger","pressure":"warn","swap_used":31138512896,"total":51539607552,"used":45097156608},"top":[{"count":2,"footprint":5,"name":"node"}]}"#)
check("system json empty", systemJSON(memory: nil, disk: nil, top: []), #"{"top":[]}"#)
check("system json stamped", systemJSON(memory: nil, disk: nil, top: [], updatedAt: 1_760_958_000.7),
      #"{"top":[],"updated_at":1760958000}"#)

// Attention: sessions waiting on the person.

check("state file", parseStateFile(Data(#"{"session_id":"cli-1","state":"permission","since":1760958000}"#.utf8)),
      SessionStateFile(cliId: "cli-1", state: .permission, since: now))
check("state file unknown state", parseStateFile(Data(#"{"session_id":"cli-1","state":"odd","since":1}"#.utf8)), nil)
check("state file not json", parseStateFile(Data("nope".utf8)), nil)
check("app session", parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"cli-1","title":"Зона","isArchived":false,"lastFocusedAt":1760958000500,"model":"x"}"#.utf8)),
      AppSession(id: "local_a", cliId: "cli-1", title: "Зона", isArchived: false, lastFocusedAt: now + 0.5))
check("app session without title", parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"cli-1"}"#.utf8))?.title, "")
check("app session without cli id", parseAppSession(Data(#"{"sessionId":"local_a"}"#.utf8)), nil)

func app(_ n: Int, focused: TimeInterval = now - 3_600, archived: Bool = false) -> AppSession {
    AppSession(id: "local_\(n)", cliId: "cli-\(n)", title: "S\(n)", isArchived: archived, lastFocusedAt: focused)
}
func state(_ n: Int, _ s: AttentionState, since: TimeInterval) -> SessionStateFile {
    SessionStateFile(cliId: "cli-\(n)", state: s, since: since)
}
let apps = [app(1), app(2), app(3), app(4, archived: true), app(5), app(6, focused: now - 60)]
let listed = waitingSessions(states: [
    state(1, .done, since: now - 600),          // finished, not looked at since
    state(2, .question, since: now - 120),
    state(3, .working, since: now - 30),        // working: not shown
    state(4, .permission, since: now - 900),    // archived in the app
    state(5, .permission, since: now - 300),
    state(7, .permission, since: now - 999),    // a terminal session: no app file
    state(6, .done, since: now - 120),          // opened after it finished
], apps: apps, claudeIsFrontmost: false)
check("waiting order and filter", listed.map(\.id), ["local_5", "local_2", "local_1"])
check("waiting goes from the shortest wait to the longest, whatever the kind",
      waitingSessions(states: [state(1, .done, since: now - 60), state(2, .question, since: now - 900),
                               state(3, .decision, since: now - 300)], apps: apps, claudeIsFrontmost: false).map(\.id),
      ["local_1", "local_3", "local_2"])
check("waiting link", listed.first?.link, "claude://claude.ai/epitaxy/local_5")
check("done on screen in a frontmost app is seen",
      waitingSessions(states: [state(6, .done, since: now - 30)], apps: apps, claudeIsFrontmost: true).count, 0)
check("done on screen in a background app waits",
      waitingSessions(states: [state(6, .done, since: now - 30)], apps: apps, claudeIsFrontmost: false).map(\.id),
      ["local_6"])
check("blocking on screen still waits",
      waitingSessions(states: [state(6, .permission, since: now - 30)], apps: apps, claudeIsFrontmost: true).count, 1)

check("bell hidden", bell([]), nil)
check("bell red while a permission waits", bell(listed), Bell(count: 3, isBlocking: true, needsPermission: true))
check("bell orange for a question alone", bell(listed.filter { $0.state != .permission }),
      Bell(count: 2, isBlocking: true))
check("a permission prompt tops an older question",
      waitingSessions(states: [state(2, .question, since: now - 900), state(1, .done, since: now - 999),
                               state(5, .permission, since: now - 10)], apps: apps, claudeIsFrontmost: false).map(\.id),
      ["local_5", "local_2", "local_1"])
check("merge keeps a permission first",
      mergeWaitingSessions([WaitingSession(id: "q", cliId: "q", title: "q", state: .question, since: now - 900)],
                           [WaitingSession(id: "p", cliId: "p", title: "p", state: .permission, since: now)]).map(\.id),
      ["p", "q"])
check("bell done only", bell(listed.filter { $0.state == .done }), Bell(count: 1, isBlocking: false))

let started = now - 3_600
let spell = waitingSessions(states: [state(5, .permission, since: now - 299)], apps: apps, claudeIsFrontmost: false)
check("no reminder before five minutes", remindersDue(spell, reminded: [], startedAt: started, now: now).count, 0)
check("reminder at five minutes", remindersDue(spell, reminded: [], startedAt: started, now: now + 1).map(\.id), ["local_5"])
check("one reminder per spell",
      remindersDue(spell, reminded: [spell[0].episode], startedAt: started, now: now + 600).count, 0)
let next = waitingSessions(states: [state(5, .question, since: now + 60)], apps: apps, claudeIsFrontmost: false)
check("a new spell is reminded anew",
      remindersDue(next, reminded: [spell[0].episode], startedAt: started, now: now + 360).map(\.state), [.question])
check("no reminder for a spell that passed five minutes before start",
      remindersDue(spell, reminded: [], startedAt: now + 2, now: now + 600).count, 0)

check("attention line ru", attentionLine(listed[0], now: now, lang: .ru), "S5 · нужно разрешение · 5 мин")
check("attention line en", attentionLine(listed[1], now: now, lang: .en), "S2 · has a question · 2 min")
check("attention line untitled",
      attentionLine(WaitingSession(id: "local_x", cliId: "c", title: " ", state: .done, since: now), now: now, lang: .ru),
      "Сессия без названия · готово · 0 мин")
check("attention json", attentionJSON([listed[0]], updatedAt: now + 0.4),
      #"{"sessions":[{"cli_id":"cli-5","id":"local_5","link":"claude://claude.ai/epitaxy/local_5","since":1760957700,"state":"permission","title":"S5"}],"updated_at":1760958000}"#)
check("attention json empty", attentionJSON([]), #"{"sessions":[]}"#)

let decided = waitingSessions(states: [
    state(1, .done, since: now - 900),
    state(2, .decision, since: now - 60),
    state(5, .question, since: now - 30),
], apps: apps, claudeIsFrontmost: false)
func blocked(_ n: Int, closed: TimeInterval, archived: Bool = false, open: Bool = false,
             verdict: String = "blocked") -> AppSession {
    AppSession(id: "local_\(n)", cliId: "cli-\(n)", title: "S\(n)", isArchived: archived, lastFocusedAt: now - 10,
               lastActivityAt: closed, turnEdgeAt: closed, isTurnOpen: open, verdict: verdict)
}
let orphanApps = [blocked(11, closed: now - 3_600), blocked(12, closed: now - 90_000), blocked(13, closed: now - 60, archived: true),
                  blocked(14, closed: now - 60, open: true), blocked(15, closed: now - 60, verdict: "completed"),
                  blocked(16, closed: now - 120)]
let orphans = waitingSessions(states: [state(16, .working, since: now - 30)], apps: orphanApps, claudeIsFrontmost: false, now: now)
check("a decision the app keeps shows without a state file", orphans.map(\.id), ["local_11"])
check("an orphan decision is a decision since the turn closed", orphans.first.map { [$0.state.rawValue, "\(Int($0.since))"] },
      ["decision", "\(Int(now - 3_600))"])
check("the newest wait first", decided.map(\.state), [.question, .decision, .done])
check("bell orange for a decision", bell(decided.filter { $0.state != .question }), Bell(count: 2, isBlocking: true))
check("external done excluded, blocking kept",
      externalWaitingSessions(states: [
          ExternalSessionFile(id: "a", title: "Done task", state: .done, since: now - 10),
          ExternalSessionFile(id: "b", title: "Ask user", state: .question, since: now - 20),
      ], now: now).map(\.state), [.question])
check("decision state file", parseStateFile(Data(#"{"session_id":"c","state":"decision","since":1}"#.utf8))?.state, .decision)
check("decision line ru", attentionLine(decided[1], now: now, lang: .ru), "S2 · ждёт решения · 1 мин")
check("decision line en", attentionLine(decided[1], now: now, lang: .en), "S2 · needs your decision · 1 min")

// Working sessions: the band's second column, never the bell.
check("app session activity", parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"cli-1","lastActivityAt":1760958000000}"#.utf8))?.lastActivityAt, now)
var busy = apps
busy.append(AppSession(id: "local_8", cliId: "cli-8", title: "S8", isArchived: false, lastFocusedAt: now - 9_000,
                       lastActivityAt: now - 60))
let working = workingSessions(states: [
    state(3, .working, since: now - 30),
    state(5, .working, since: now - 600),
    state(4, .working, since: now - 60),        // archived in the app
    state(7, .working, since: now - 60),        // a terminal session: no app file
    state(1, .working, since: now - 7_300),     // died mid-turn: no activity for two hours
    state(8, .working, since: now - 9_000),     // a long turn the app still sees active
    state(2, .done, since: now - 60),
], apps: busy, now: now)
check("working order and filter", working.map(\.id), ["local_3", "local_5", "local_8"])
check("working state", working.first?.state, .working)
check("working json state", attentionJSON([working[0]]).contains(#""state":"working""#), true)
check("bell blue while only at work", bell([], working: 3), Bell(count: 0, isBlocking: false, working: 3))
check("bell counts the waiting beside work", bell(listed, working: 2), Bell(count: 3, isBlocking: true, working: 2, needsPermission: true))
check("working line ru", attentionLine(working[2], now: now, lang: .ru), "S8 · в работе · 150 мин")


// CPU, GPU, queue, available memory
check("cpu percent", cpuPercent(previous: CPUTicks(busy: 100, total: 1000), current: CPUTicks(busy: 350, total: 2000)), 25.0)
check("cpu percent first sample", cpuPercent(previous: nil, current: CPUTicks(busy: 1, total: 2)), nil)
check("cpu percent no time passed", cpuPercent(previous: CPUTicks(busy: 1, total: 2), current: CPUTicks(busy: 1, total: 2)), nil)
check("load levels", [10.0, 60, 85].map(loadLevel), [.ok, .warn, .danger])
check("load ring", loadRing(76), .normal(fraction: 0.76, level: .warn, label: "76"))
check("load ring full", loadRing(100), .normal(fraction: 1, level: .danger, label: "99"))
check("load ring missing", loadRing(nil), .empty)
check("cpu line", cpuLine(23.4, lang: .ru), "CPU: 23%")
check("gpu line ru", gpuLine(GPUReading(utilization: 76, inUse: 4 * gib64, allocated: 6_982_451_200), lang: .ru),
      "GPU: 76% · держит 4 ГБ · выделено 6,5 ГБ")
check("gpu line missing", gpuLine(nil, lang: .en), "GPU: no data")
check("queue line", queueLine(QueueReading(running: 2, waiting: 2, runningGB: 22, budgetGB: 30), lang: .ru),
      "Очередь GPU: идут 2 (22 из 30 ГБ) · ждут 2")
check("queue line empty", queueLine(QueueReading(running: 0, waiting: 0, runningGB: 0, budgetGB: 30), lang: .ru), nil)
var withAvailable = mem(used: 42)
withAvailable.available = 19 * gib64
check("memory line available", memoryLine(withAvailable, lang: .ru),
      "Память: доступно 19 из 48 ГБ · давление: норма")
check("memory detail available", memoryDetailLine(withAvailable, lang: .ru),
      "в Мониторинге занято 42 ГБ · сжато 20 ГБ · своп 0 ГБ")
check("memory ring by macOS estimate", memoryRing(withAvailable), .normal(fraction: 29.0 / 48, level: .ok, label: "60"))
check("system json cpu gpu queue", systemJSON(memory: nil, disk: nil, top: [], cpu: 23.4,
                                              gpu: GPUReading(utilization: 90, inUse: 4, allocated: 7),
                                              queue: QueueReading(running: 1, waiting: 0, runningGB: 18, budgetGB: 30)),
      #"{"cpu":{"level":"ok","percent":23},"gpu":{"allocated":7,"in_use":4,"level":"danger","utilization":90},"queue":{"budget_gb":30,"running":1,"running_gb":18,"waiting":0},"top":[]}"#)
check("system json available", systemJSON(memory: withAvailable, disk: nil, top: []).contains(#""available":20401094656"#), true)

check("all rings by default", shownRings(stored: nil), [.cpu, .gpu, .memory, .disk])
check("stored rings in menu bar order", shownRings(stored: ["disk", "cpu", "odd"]), [.cpu, .disk])
check("empty choice shows all", shownRings(stored: []), SystemRing.allCases)
check("toggle off", toggled(.gpu, in: [.cpu, .gpu, .memory]), [.cpu, .memory])
check("toggle on keeps order", toggled(.gpu, in: [.cpu, .disk]), [.cpu, .gpu, .disk])
check("last ring stays", toggled(.memory, in: [.memory]), [.memory])
check("ring names", SystemRing.allCases.map { ringName($0, lang: .ru) }, ["CPU", "GPU", "Память", "Диск"])

// The app's verdict on a closed turn corrects the mod's state.
func turned(_ n: Int, verdict: String?, closed: TimeInterval, open: Bool = false,
            focused: TimeInterval = now - 90_000) -> AppSession {
    AppSession(id: "local_\(n)", cliId: "cli-\(n)", title: "S\(n)", isArchived: false, lastFocusedAt: focused,
               lastActivityAt: closed, turnEdgeAt: closed, isTurnOpen: open, verdict: verdict)
}
check("app verdict when it summarizes the last answer",
      parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"c","lastAssistantUuid":"u2","lastTurnEdgeAt":1760958000000,"postTurnSummary":{"status_category":"blocked","summarizes_uuid":"u2"}}"#.utf8))?.verdict, "blocked")
check("no verdict while the summary is of an older answer",
      parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"c","lastAssistantUuid":"u3","postTurnSummary":{"status_category":"blocked","summarizes_uuid":"u2"}}"#.utf8))?.verdict, nil)
check("open turn", parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"c","turnOpenAt":1760958000000}"#.utf8))?.isTurnOpen, true)
check("closed turn", parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"c","turnOpenAt":null}"#.utf8))?.isTurnOpen, false)
check("turn edge", parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"c","lastTurnEdgeAt":1760958000000}"#.utf8))?.turnEdgeAt, now)

let prose = waitingSessions(states: [state(1, .done, since: now - 60)],
                            apps: [turned(1, verdict: "blocked", closed: now - 60)], claudeIsFrontmost: false, now: now)
check("a question asked in prose is a decision", prose.map(\.state), [.decision])
check("pending summary keeps the mod's done",
      waitingSessions(states: [state(1, .done, since: now - 60)], apps: [turned(1, verdict: nil, closed: now - 60)],
                      claudeIsFrontmost: false, now: now).map(\.state), [.done])
check("a decision read after the turn still waits",
      waitingSessions(states: [state(1, .done, since: now - 60)],
                      apps: [turned(1, verdict: "blocked", closed: now - 60, focused: now - 10)],
                      claudeIsFrontmost: false, now: now).map(\.state), [.decision])
check("a month-old decision is dropped",
      waitingSessions(states: [state(1, .done, since: now - 30 * 86_400)],
                      apps: [turned(1, verdict: "blocked", closed: now - 30 * 86_400)], claudeIsFrontmost: false, now: now).count, 0)
check("review_ready is done",
      waitingSessions(states: [state(1, .done, since: now - 60)], apps: [turned(1, verdict: "review_ready", closed: now - 60)],
                      claudeIsFrontmost: false, now: now).map(\.state), [.done])

let bgApps = [turned(1, verdict: "review_ready", closed: now - 600)]
check("background work after the turn stays at work",
      workingSessions(states: [state(1, .working, since: now - 3_000)], apps: bgApps, now: now).map(\.id), ["local_1"])
check("background work is not waiting yet",
      waitingSessions(states: [state(1, .working, since: now - 3_000)], apps: bgApps, claudeIsFrontmost: false, now: now).count, 0)
let stuckApps = [turned(1, verdict: "review_ready", closed: now - 2_400)]
check("background past the ceiling follows the app",
      waitingSessions(states: [state(1, .working, since: now - 7_000)], apps: stuckApps, claudeIsFrontmost: false, now: now).map(\.state),
      [.done])
check("background past the ceiling leaves work",
      workingSessions(states: [state(1, .working, since: now - 7_000)], apps: stuckApps, now: now).count, 0)
check("a new prompt in a background session is at work",
      workingSessions(states: [state(1, .working, since: now - 7_000)],
                      apps: [turned(1, verdict: "review_ready", closed: now - 5, open: true)], now: now).map(\.id), ["local_1"])
check("a mod permission beats the verdict",
      waitingSessions(states: [state(1, .permission, since: now - 60)], apps: [turned(1, verdict: "completed", closed: now - 600)],
                      claudeIsFrontmost: false, now: now).map(\.state), [.permission])
check("external decision expires after 12 h",
      externalWaitingSessions(states: [ExternalSessionFile(id: "a", title: "Old", state: .decision, since: now - 50_000)], now: now).count, 0)
check("external decision hidden once opened",
      externalWaitingSessions(states: [ExternalSessionFile(id: "a", title: "Seen", state: .decision, since: now - 60, seenAt: now - 10)], now: now).count, 0)
check("external fresh decision shows",
      externalWaitingSessions(states: [ExternalSessionFile(id: "a", title: "Ask", state: .decision, since: now - 60)], now: now).count, 1)

// Statuses that hung (22.12.2026).
func live(_ n: Int, closed: TimeInterval = 0, opened: TimeInterval = 0, verdict: String? = nil, focused: TimeInterval = now - 90_000,
          ask: TimeInterval = 0, cut: Bool = false) -> AppSession {
    AppSession(id: "local_\(n)", cliId: "cli-\(n)", title: "S\(n)", isArchived: false, lastFocusedAt: focused,
               lastActivityAt: max(closed, opened), turnEdgeAt: max(closed, opened), isTurnOpen: opened > 0, verdict: verdict,
               turnOpenAt: opened, standingAskAt: ask, wasCutShort: cut)
}
func shown(_ s: SessionStateFile, _ a: AppSession, seen: [String: TimeInterval] = [:]) -> [String] {
    waitingSessions(states: [s], apps: [a], claudeIsFrontmost: false, seen: seen, now: now).map { "\($0.state.rawValue) \(Int(now - $0.since))" }
        + workingSessions(states: [s], apps: [a], now: now).map { "working \(Int(now - $0.since))" }
}
check("app session: open turn, standing question, cut short",
      parseAppSession(Data(#"{"sessionId":"local_a","cliSessionId":"c","turnOpenAt":1760958000000,"standingAsk":{"at":1760958000000},"lastTurnStopped":true}"#.utf8))
          .map { [$0.turnOpenAt, $0.standingAskAt, $0.wasCutShort ? 1 : 0] }, [now, now, 1])

// Finished on screen, then the person switched to another session: it was seen.
let watched = live(1, closed: now - 60, verdict: "completed", focused: now - 300)
let other = live(2, focused: now - 10)
let seenNow = markSeen([:], states: [state(1, .done, since: now - 60)], apps: [watched], claudeIsFrontmost: true, now: now - 30)
check("a turn finished on screen is remembered as seen", seenNow, ["cli-1": now - 30])
check("a seen turn stays hidden after a switch to another session",
      waitingSessions(states: [state(1, .done, since: now - 60)], apps: [watched, other], claudeIsFrontmost: true, seen: seenNow, now: now).count, 0)
check("a turn finished later waits again",
      shown(state(1, .done, since: now - 5), live(1, closed: now - 5, verdict: "completed", focused: now - 300), seen: seenNow), ["done 5"])
check("nothing is seen while Claude is in the background",
      markSeen([:], states: [state(1, .done, since: now - 60)], apps: [watched], claudeIsFrontmost: false, now: now), [:])
check("a session not on screen is not seen",
      markSeen([:], states: [state(1, .done, since: now - 60)], apps: [watched, other], claudeIsFrontmost: true, now: now), [:])
check("seen marks of gone sessions are dropped, a held one is not rewritten",
      markSeen(["cli-9": now, "cli-1": now - 30], states: [state(1, .done, since: now - 60)], apps: [watched],
               claudeIsFrontmost: true, now: now), ["cli-1": now - 30])

// A decision the mod marked: a standing question holds, a proposed card only until it is opened.
let days = now - 5 * 86_400
check("a standing question waits though it was opened",
      shown(state(1, .decision, since: days), live(1, closed: days, verdict: "blocked", focused: now - 60, ask: days)), ["decision 432000"])
check("a question older than a week no longer stands",
      shown(state(1, .decision, since: now - 8 * 86_400), live(1, closed: now - 8 * 86_400, verdict: "blocked", ask: now - 8 * 86_400)), [])
check("a proposed card goes once its session is opened",
      shown(state(1, .decision, since: days), live(1, closed: days, verdict: "completed", focused: days + 600)), [])
check("a proposed card nobody opened waits",
      shown(state(1, .decision, since: now - 900), live(1, closed: now - 900, verdict: "completed")), ["decision 900"])
check("a card decision expires after a day when the app reads the turn as blocked",
      shown(state(1, .decision, since: days), live(1, closed: days, verdict: "blocked", focused: days + 600)), [])
check("a fresh decision holds while the app still reads the turn",
      shown(state(1, .decision, since: now - 5), live(1, closed: now - 5, focused: now - 1)), ["decision 5"])
check("a question the mod lost to a background wake still stands",
      shown(state(1, .done, since: now - 60), live(1, closed: now - 60, verdict: "completed", focused: now - 5, ask: now - 900)), ["decision 900"])

// Work.
check("a turn the person stopped is not at work", shown(state(1, .working, since: now - 600), live(1, closed: now - 60, cut: true)), [])
check("work ends with its turn even when the app gives no verdict",
      shown(state(1, .working, since: now - 6_000), live(1, closed: now - 2_400)), ["done 2400"])
check("at work since the turn opened, not since the last prompt inside it",
      shown(state(1, .working, since: now - 5), live(1, opened: now - 1_200)), ["working 1200"])
check("a turn opened after the mod's last word is at work",
      shown(state(1, .done, since: now - 900), live(1, opened: now - 60)), ["working 60"])
check("a turn closing now is not taken for a new one",
      shown(state(1, .done, since: now - 1), live(1, opened: now - 60)), ["done 1"])
check("an open turn without a state file is at work",
      workingSessions(states: [], apps: [live(1, opened: now - 60)], now: now).map(\.id), ["local_1"])
check("an open turn dead for two hours is not",
      workingSessions(states: [], apps: [live(1, opened: now - 8_000)], now: now).count, 0)

// A permission prompt or a question dies with its turn.
check("a prompt left by a crash is gone", shown(state(1, .permission, since: now - 900), live(1, closed: now - 600, cut: true)), [])
check("a question outlived by its turn follows the app",
      shown(state(1, .question, since: now - 900), live(1, closed: now - 600, verdict: "completed")), ["done 600"])
check("a live question waits", shown(state(1, .question, since: now - 60), live(1, opened: now - 900)), ["question 60"])

// Antigravity: time at work from its start, staleness from the hook's last sign.
let agyFile = parseExternalStateFile(Data(#"{"session_id":"a","title":"T","state":"working","since":1760956200,"updated_at":1760957990}"#.utf8))!
check("a long Antigravity turn stays at work", externalWorkingSessions(states: [agyFile], now: now).map { Int(now - $0.since) }, [1_800])

// A plan without the 5-hour limit
let weekOnly = Snapshot(updatedAt: now, fiveHour: nil, sevenDay: LimitWindow(usedPercentage: 38, resetsAt: now + 3600))
check("week only hides 5 hours", hasFiveHour(weekOnly), false)
check("no reading keeps both", hasFiveHour(nil), true)

print(failures == 0 ? "\nall passed" : "\n\(failures) failed")
exit(failures == 0 ? 0 : 1)

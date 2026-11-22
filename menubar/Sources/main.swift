import AppKit

let app = NSApplication.shared

let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "--preview" {
    exit(Preview.render(to: arguments[2]) ? 0 : 1)
}
// Memory, disk and top apps as JSON for the desktop mod:  ClaudeLimits --system-json
if arguments.count == 2, arguments[1] == "--system-json" {
    let before = SystemProbe.cpuTicks()
    usleep(250_000)
    let cpu = SystemProbe.cpuTicks().flatMap { cpuPercent(previous: before, current: $0) }
    print(systemJSON(memory: SystemProbe.memory(), disk: SystemProbe.disk(),
                     top: groupProcesses(SystemProbe.processes(), limit: 7),
                     cpu: cpu, gpu: SystemProbe.gpu(), queue: SystemProbe.queue()))
    exit(0)
}
// Sessions waiting on the person as JSON for the desktop mod:  ClaudeLimits --attention-json
if arguments.count == 2, arguments[1] == "--attention-json" {
    print(attentionJSON(AttentionFiles.listed(), updatedAt: Date().timeIntervalSince1970))
    exit(0)
}
// Prints what the bell's menu would show, the waiting then those at work:  ClaudeLimits --attention
if arguments.count == 2, arguments[1] == "--attention" {
    let lang = Lang.resolve(override: ProcessInfo.processInfo.environment["CLAUDE_LIMITS_LANG"],
                            preferred: Locale.preferredLanguages)
    let now = Date().timeIntervalSince1970
    for session in AttentionFiles.listed() { print(attentionLine(session, now: now, lang: lang)) }
    exit(0)
}
// Prints what the system item's menu would show:  ClaudeLimits --system
if arguments.count == 2, arguments[1] == "--system" {
    let lang = Lang.resolve(override: ProcessInfo.processInfo.environment["CLAUDE_LIMITS_LANG"],
                            preferred: Locale.preferredLanguages)
    let memory = SystemProbe.memory(), disk = SystemProbe.disk(), gpu = SystemProbe.gpu()
    let before = SystemProbe.cpuTicks()
    usleep(250_000)
    let cpu = SystemProbe.cpuTicks().flatMap { cpuPercent(previous: before, current: $0) }
    print(cpuLine(cpu, lang: lang), loadRing(cpu))
    print(gpuLine(gpu, lang: lang), loadRing(gpu.map { Double($0.utilization) }))
    if let line = queueLine(SystemProbe.queue(), lang: lang) { print("  " + line) }
    print(memoryLine(memory, lang: lang), memoryRing(memory))
    if let memory { print("  " + memoryDetailLine(memory, lang: lang)) }
    print(diskLine(disk, lang: lang), diskRing(disk))
    for group in groupProcesses(SystemProbe.processes(), limit: 7) { print("  " + processLine(group, lang: lang)) }
    exit(0)
}

let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

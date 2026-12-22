import type { On } from 'claude-code'
import { expect, mock, test } from 'claude-code/testing'

import type { Attention } from '../types'
import { COLORS } from './limits'
import {
  ATTENTION_TEXT,
  asksOf,
  bandSessions,
  workingBand,
  markdownText,
  minutesWaiting,
  nextState,
  openArgv,
  parseAttention,
  seenStateText,
  shortTitle,
  stateColor,
  stateFileText,
  workInFlight,
  type AttentionEvent,
  type Tracker,
} from './attention'

const t0 = 1_760_958_000_000
const working: Tracker = { state: 'working', since: t0 }
const step = (t: Tracker, ev: AttentionEvent) => nextState(t, ev, t0 + 5000)

// One test per row of the transitions table in docs/specs/001-attention-bell.md.

test('a prompt or a main-loop turn start is work', () => {
  const done: Tracker = { state: 'done', since: t0 }
  expect(step(done, { kind: 'prompt.submit' })).toEqual({ state: 'working', since: t0 + 5000 })
  expect(step(done, { kind: 'turn.start' })).toEqual({ state: 'working', since: t0 + 5000 })
  expect(step(done, { kind: 'turn.start', agentId: 'a1' })).toBe(done)
})

test('a permission prompt waits for permission, a question tool for an answer', () => {
  expect(step(working, { kind: 'permission', tool: 'Bash' })).toEqual({
    state: 'permission', since: t0 + 5000, waitingTool: 'Bash',
  })
  expect(step(working, { kind: 'permission', tool: 'AskUserQuestion' }).state).toBe('question')
  expect(step(working, { kind: 'permission', tool: 'ExitPlanMode' }).state).toBe('question')
})

test('a question tool waits for an answer before it runs', () => {
  expect(step(working, { kind: 'tool.start', tool: 'AskUserQuestion' })).toEqual({
    state: 'question', since: t0 + 5000, waitingTool: 'AskUserQuestion',
  })
  expect(step(working, { kind: 'tool.start', tool: 'Bash' })).toBe(working)
})

test('the waiting call ending is the answer; another call ending is not', () => {
  const asked: Tracker = { state: 'permission', since: t0, waitingTool: 'Bash' }
  expect(step(asked, { kind: 'tool.end', tool: 'Bash' })).toEqual({ state: 'working', since: t0 + 5000 })
  expect(step(asked, { kind: 'tool.end', tool: 'Read' })).toBe(asked)
  expect(step(working, { kind: 'tool.end', tool: 'Bash' })).toBe(working)
})

test('an approved call that starts to run is work, not a permission prompt', () => {
  const asked: Tracker = { state: 'permission', since: t0, waitingTool: 'Bash' }
  expect(step(asked, { kind: 'tool.run', tool: 'Bash' })).toEqual({ state: 'working', since: t0 + 5000 })
  expect(step(asked, { kind: 'tool.run', tool: 'Read' })).toBe(asked)
  // An offered session asks while its call runs.
  const offered: Tracker = { state: 'question', since: t0, waitingTool: 'mcp__ccd_session__start_session' }
  expect(step(offered, { kind: 'tool.run', tool: 'mcp__ccd_session__start_session' })).toBe(offered)
})

test('a main-loop turn that ends is done unless the person stopped it', () => {
  for (const reason of ['answer', 'refusal', 'error']) {
    expect(step(working, { kind: 'turn.complete', reason }).state).toBe('done')
  }
  // Stopped by the person: nobody works and nobody waits, so the state file goes.
  expect(step(working, { kind: 'turn.complete', reason: 'aborted' }).state).toBe('ended')
  expect(step(working, { kind: 'turn.complete', reason: 'answer', agentId: 'a1' })).toBe(working)
})

test('what a call asks of the person', () => {
  expect(asksOf('AskUserQuestion', {})).toBe('answer')
  expect(asksOf('mcp__ccd_session__start_session', { initiation: 'offer', title: 'x' })).toBe('answer')
  expect(asksOf('mcp__ccd_session__start_session', { initiation: 'own_initiative' })).toBe('decision')
  expect(asksOf('mcp__ccd_session__start_session', { initiation: 'user_asked' })).toBe(undefined)
  expect(asksOf('mcp__ccd_turn__wrap_up', { recap: 'r', ask: 'Принять спеку?' })).toBe('decision')
  expect(asksOf('mcp__ccd_turn__wrap_up', { recap: 'r', actions: [{ label: 'Да' }] })).toBe('decision')
  expect(asksOf('mcp__ccd_turn__wrap_up', { recap: 'r', blocked: true })).toBe('decision')
  expect(asksOf('mcp__ccd_turn__wrap_up', { recap: 'r', ask: '  ', actions: [] })).toBe(undefined)
  expect(asksOf('mcp__ccd_turn__wrap_up', { recap: 'r' })).toBe(undefined)
  expect(asksOf('Bash', { command: 'ls' })).toBe(undefined)
})

test('a turn that put a choice to the person ends waiting for a decision', () => {
  const marked = step(working, { kind: 'tool.start', tool: 'mcp__ccd_turn__wrap_up', asks: 'decision' })
  expect(marked).toEqual({ state: 'working', since: t0, awaitsDecision: true })
  expect(step(marked, { kind: 'tool.end', tool: 'mcp__ccd_turn__wrap_up' })).toBe(marked)
  expect(step(marked, { kind: 'turn.complete', reason: 'answer' })).toEqual({ state: 'decision', since: t0 + 5000 })
  expect(step(marked, { kind: 'turn.complete', reason: 'answer', agentId: 'a1' })).toBe(marked)
  expect(step(marked, { kind: 'turn.complete', reason: 'aborted' })).toEqual({ state: 'ended', since: t0 + 5000 })
  expect(step(marked, { kind: 'prompt.submit' })).toEqual({ state: 'working', since: t0 })
  expect(step(working, { kind: 'tool.start', tool: 'mcp__ccd_turn__wrap_up' })).toBe(working)
  const offered = step(working, { kind: 'tool.start', tool: 'mcp__ccd_session__start_session', asks: 'answer' })
  expect(offered.state).toBe('question')
  expect(step(offered, { kind: 'tool.end', tool: 'mcp__ccd_session__start_session' }).state).toBe('working')
})

test('a main turn that stops with background work in flight stays at work', () => {
  const later = (t: Tracker, ev: AttentionEvent) => nextState(t, ev, t0 + 9000)
  // Stop heard before the turn's end.
  const flagged = step(working, { kind: 'stop', backgroundTasks: 2 })
  expect(flagged).toEqual({ state: 'working', since: t0, background: true })
  expect(step(flagged, { kind: 'turn.complete', reason: 'answer' })).toEqual({ state: 'working', since: t0, background: true })
  // Stop heard after the turn's end: done goes back to work.
  const done = step(working, { kind: 'turn.complete', reason: 'answer' })
  expect(done.state).toBe('done')
  expect(later(done, { kind: 'stop', backgroundTasks: 1 })).toEqual({ state: 'working', since: t0 + 9000, background: true })
  expect(later(done, { kind: 'stop', backgroundTasks: 0 })).toBe(done)
  // The work wakes the main loop; its next turn with nothing left in flight ends done.
  const woken = step(flagged, { kind: 'turn.start' })
  expect(woken).toEqual({ state: 'working', since: t0 })
  const clear = step(woken, { kind: 'stop', backgroundTasks: 0 })
  expect(clear).toBe(woken)
  expect(step(clear, { kind: 'turn.complete', reason: 'answer' }).state).toBe('done')
  // A subagent's own turn ending changes nothing.
  expect(step(flagged, { kind: 'turn.complete', reason: 'answer', agentId: 'a1' })).toBe(flagged)
})

test('a decision put to the person still waits while background work runs', () => {
  const marked = step(working, { kind: 'tool.start', tool: 'mcp__ccd_turn__wrap_up', asks: 'decision' })
  const flagged = step(marked, { kind: 'stop', backgroundTasks: 1 })
  expect(step(flagged, { kind: 'turn.complete', reason: 'answer' }).state).toBe('decision')
  const decided = step(marked, { kind: 'turn.complete', reason: 'answer' })
  expect(step(decided, { kind: 'stop', backgroundTasks: 1 })).toBe(decided)
})

test('only work that wakes the session counts as in flight', () => {
  expect(workInFlight(undefined)).toBe(0)
  expect(workInFlight([])).toBe(0)
  expect(workInFlight([{ type: 'subagent' }, { type: 'shell' }, { type: 'workflow' }])).toBe(3)
  expect(workInFlight([{ type: 'MCP task' }])).toBe(1)
  // A watched artifact is a monitor that lives as long as the session, a teammate stays running
  // while idle; nor do the CLI's own housekeeping tasks, a cloud session or a kind this mod does
  // not know hold the session at work.
  expect(workInFlight([{ type: 'teammate' }])).toBe(0)
  expect(workInFlight([{ type: 'monitor' }, { type: 'dream' }, { type: 'auto-mode scan' }])).toBe(0)
  expect(workInFlight([{ type: 'memory import' }, { type: 'memory save' }, { type: 'cloud session' }])).toBe(0)
  expect(workInFlight([{ type: 'something new' }, {}, { type: 'monitor' }, { type: 'shell' }])).toBe(1)
})

test('a session that ends is ended', () => {
  expect(step(working, { kind: 'session.end' }).state).toBe('ended')
  expect(step(working, { kind: 'session.end', reason: 'other' }).state).toBe('ended')
})

test('a decision or a finished turn outlives an app quit, not a /clear (0.7.2)', () => {
  const decision = { state: 'decision', since: t0 } as const
  const done = { state: 'done', since: t0 } as const
  for (const reason of ['other', 'prompt_input_exit', 'logout', undefined]) {
    expect(step(decision, { kind: 'session.end', reason })).toBe(decision)
    expect(step(done, { kind: 'session.end', reason })).toBe(done)
  }
  expect(step(decision, { kind: 'session.end', reason: 'clear' }).state).toBe('ended')
  expect(step({ state: 'permission', since: t0 }, { kind: 'session.end', reason: 'other' }).state).toBe('ended')
  expect(step({ state: 'question', since: t0 }, { kind: 'session.end', reason: 'other' }).state).toBe('ended')
})

test('since stays while the state does', () => {
  const asked: Tracker = { state: 'permission', since: t0, waitingTool: 'Bash' }
  expect(step(asked, { kind: 'permission', tool: 'Bash' })).toBe(asked)
  expect(step(asked, { kind: 'permission', tool: 'Write' })).toEqual({
    state: 'permission', since: t0, waitingTool: 'Write',
  })
})

test('the state file', () => {
  expect(JSON.parse(stateFileText('cli-1', { state: 'done', since: t0 + 400 }))).toEqual({
    session_id: 'cli-1', state: 'done', since: t0 / 1000,
  })
})

const AGY = 'fc0ccc08-6e52-4ed1-afb4-c4feb50097cd'
const link = (n: number) => `claude://claude.ai/epitaxy/local_0000000${n}-aaaa-bbbb-cccc-dddddddddddd`
const entry = (n: number, state = 'permission') => ({
  id: `local_${n}`, cli_id: `cli-${n}`, title: `Session ${n}`, state, since: t0 / 1000 - n, link: link(n),
})

test('reads the gathered list and keeps only links into the Claude app or Antigravity', () => {
  const text = JSON.stringify({
    updated_at: t0 / 1000,
    sessions: [
      entry(1),
      entry(2, 'done'),
      entry(6, 'decision'),
      { ...entry(3), link: 'file:///Applications/Calculator.app' },
      { ...entry(4), state: 'working' },
      { ...entry(5), title: 7 },
      { ...entry(7, 'working'), id: 'agy_7', cli_id: 'agy_7', link: `antigravity://open/${AGY}` },
      { ...entry(8), link: 'antigravity://open/../../x' },
    ],
  })
  const a = parseAttention(text, t0 + 1000)
  expect(a?.measuredAt).toBe(t0)
  expect(a?.sessions.map(s => s.cliId)).toEqual(['cli-1', 'cli-2', 'cli-6', 'cli-4', 'agy_7'])
  expect(a?.sessions[0]).toEqual({
    id: 'local_1', cliId: 'cli-1', title: 'Session 1', state: 'permission', since: t0 - 1000, link: link(1),
  })
  expect(parseAttention('nope', t0)).toBe(null)
  expect(parseAttention('{"sessions":3}', t0)).toBe(null)
  expect(parseAttention('{"sessions":[]}', t0)?.measuredAt).toBe(t0)
})

const five: Attention = parseAttention(JSON.stringify({ updated_at: t0 / 1000, sessions: [1, 2, 3, 4, 5].map(n => entry(n)) }), t0)!

test('the band leaves out its own session; a full column gives its last row to a count', () => {
  expect(bandSessions(five, 'cli-2')).toMatchObject({ hidden: 0, total: 4, isBlocking: true })
  expect(bandSessions(five, 'cli-2').shown.map(s => s.cliId)).toEqual(['cli-1', 'cli-3', 'cli-4', 'cli-5'])
  const { shown, hidden, total } = bandSessions(five, 'cli-other')
  expect(shown.map(s => s.cliId)).toEqual(['cli-1', 'cli-2', 'cli-3'])
  expect([hidden, total]).toEqual([2, 5])
  expect(bandSessions(null, 'cli-1')).toEqual({ shown: [], all: [], hidden: 0, total: 0, isBlocking: false, needsPermission: false, canCollapse: false })
})

const mixed: Attention = parseAttention(JSON.stringify({
  updated_at: t0 / 1000,
  sessions: [entry(1), entry(2, 'done'), entry(3, 'working'), entry(4, 'working'), entry(5, 'working')],
}), t0)!

test('a permission prompt is red, a question orange', () => {
  expect(stateColor('permission')).toBe(COLORS.danger)
  expect(stateColor('question')).toBe(COLORS.warn)
  expect(stateColor('decision')).toBe(COLORS.warn)
  expect(bandSessions(five, 'x').needsPermission).toBe(five.sessions.some(s => s.state === 'permission'))
  expect(bandSessions(parseAttention(JSON.stringify({ sessions: [entry(3, 'question')] }), t0), 'x').needsPermission).toBe(false)
})

test('sessions at work are a column of their own, never counted as waiting', () => {
  expect(bandSessions(mixed, 'cli-4').shown.map(s => s.cliId)).toEqual(['cli-1', 'cli-2'])
  expect(workingBand(mixed, 'cli-4')).toMatchObject({ hidden: 0, total: 2 })
  expect(workingBand(mixed, 'cli-4').shown.map(s => s.cliId)).toEqual(['cli-3', 'cli-5'])
  expect(bandSessions(parseAttention(JSON.stringify({ sessions: [entry(3, 'done'), entry(4, 'working')] }), t0), 'x'))
    .toMatchObject({ total: 1, isBlocking: false })
})

test('heading, minutes and the rest in both languages', () => {
  expect([1, 2, 5, 11, 21].map(ATTENTION_TEXT.ru.header)).toEqual(
    ['1 ждёт ответа', '2 ждут ответа', '5 ждут ответа', '11 ждут ответа', '21 ждёт ответа'])
  expect(ATTENTION_TEXT.en.header(3)).toBe('3 waiting for you')
  expect(ATTENTION_TEXT.ru.more(2)).toBe('ещё 2')
  expect(ATTENTION_TEXT.en.minutes(4)).toBe('4 min')
  expect(ATTENTION_TEXT.ru.minutes(65)).toBe('1 ч 5 мин')
  expect(ATTENTION_TEXT.en.minutes(120)).toBe('2 h')
  expect(ATTENTION_TEXT.ru.waitingHeader(5)).toBe('Ждут 5')
  expect(ATTENTION_TEXT.ru.workingHeader(4)).toBe('В работе 4')
  expect(minutesWaiting(t0, t0 + 119_000)).toBe(1)
  expect(minutesWaiting(t0, t0 - 5000)).toBe(0)
})

test('a title stays one link in markdown', () => {
  expect(markdownText('Fix [bug] (urgent) *now*')).toBe('Fix \\[bug\\] \\(urgent\\) \\*now\\*')
  expect(markdownText('Зона: анимации бойцов')).toBe('Зона: анимации бойцов')
})

test('titles', () => {
  expect(shortTitle('  ', 'ru')).toBe('Сессия без названия')
  expect(shortTitle('', 'en')).toBe('Untitled session')
  expect(shortTitle('База персонажей из конструктора Space Marine 2', 'ru')).toBe('База персонажей из конструктора Space Marine 2')
  expect(shortTitle('x'.repeat(70), 'en')).toBe('x'.repeat(59) + '…')
  expect(shortTitle('Пепельная дорога', 'ru')).toBe('Пепельная дорога')
})

// The engine beneath: HOME, the session's id and the file writes, recorded.
function engine(on: On, writes: { path: string; text: string }[]) {
  mock.clock(on)
  on('env.get', (_, e) => ({ value: e.name === 'HOME' ? '/Users/t' : undefined }))
  on('session.id', () => ({ value: 'cli-own' }))
  on('fs.write', (_, e) => {
    writes.push({ path: e.path, text: e.text })
    return { value: undefined }
  })
  on('tool.call', () => ({ result: {} }))
  on('tool.run', () => ({ result: {} }))
  on('session.end', () => ({ sessionId: 'cli-own' }) as any)
  on('classic.PermissionRequest', () => ({}))
}

test('a permission prompt and its answer reach the state file', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'ls' } })
  await $.tool.call({ tool: 'Bash', command: 'ls' })
  expect(writes.map(w => w.path)).toEqual(['/Users/t/.claude/attention/cli-own.json', '/Users/t/.claude/attention/cli-own.json'])
  expect(writes.map(w => JSON.parse(w.text).state)).toEqual(['permission', 'working'])
})

test('a long approved command stops waiting for permission when it starts', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  await $.classic.PermissionRequest({ tool_name: 'Bash', tool_input: { command: 'sleep 600' } })
  await $.tool.run({ tool: 'Bash', command: 'sleep 600', tool_use_id: 'toolu_1' } as any)
  expect(writes.map(w => JSON.parse(w.text).state)).toEqual(['permission', 'working'])
})

test('a process that only opened a session leaves its waiting decision on exit', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  await $.session.end({ reason: 'other' } as any)
  expect(writes).toEqual([])
  await $.session.end({ reason: 'clear' } as any)
  expect(writes.map(w => JSON.parse(w.text).state)).toEqual(['ended'])
})

test('an offered session waits for an answer while its call runs', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  await $.tool.call({ tool: 'mcp__ccd_session__start_session', initiation: 'offer', title: 'Fix the bell' })
  expect(writes.map(w => JSON.parse(w.text).state)).toEqual(['question', 'working'])
})

test('Stop with background work in flight keeps the session at work in the state file', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  on('classic.Stop', () => ({}))
  await $.classic.Stop({
    stop_hook_active: false,
    background_tasks: [{ id: 't1', type: 'subagent', status: 'running', description: 'Review' }],
  })
  await $.classic.Stop({ stop_hook_active: false, background_tasks: [] })
  expect(writes.map(w => JSON.parse(w.text).state)).toEqual(['working'])
})

test('a watched artifact does not keep a finished turn at work', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  on('classic.Stop', () => ({}))
  on('turn.complete', () => ({ text: '' }))
  on('prompt.submit', (_, e) => ({ text: e.text }))
  const ended = { reason: 'answer', answer: '', durationMs: 1, isAborted: false } as never
  const watch = [{ id: 'w1', type: 'monitor', status: 'running', description: 'Live: Пекин: недостающие шоты' }]
  const states = () => writes.map(w => JSON.parse(w.text).state)
  // Stop heard after the turn's end, and before it: the watch alone leaves the turn done.
  await $.turn.complete(ended)
  await $.classic.Stop({ stop_hook_active: false, background_tasks: watch })
  expect(states()).toEqual(['done'])
  await $.prompt.submit({ text: 'дальше' } as never)
  await $.classic.Stop({ stop_hook_active: false, background_tasks: watch })
  await $.turn.complete(ended)
  expect(states()).toEqual(['done', 'working', 'done'])
  // A subagent still at work beside the watch does hold the turn at work.
  await $.prompt.submit({ text: 'ещё' } as never)
  await $.classic.Stop({
    stop_hook_active: false,
    background_tasks: [...watch, { id: 't1', type: 'subagent', status: 'running', description: 'Review' }],
  })
  await $.turn.complete(ended)
  expect(states()).toEqual(['done', 'working', 'done', 'working'])
})

test('a question reaches the state file once', async ($, on) => {
  const writes: { path: string; text: string }[] = []
  engine(on, writes)
  await $.classic.PermissionRequest({ tool_name: 'AskUserQuestion', tool_input: {} })
  await $.tool.call({ tool: 'AskUserQuestion', questions: [] })
  expect(writes.map(w => JSON.parse(w.text).state)).toEqual(['question', 'working'])
})

test('the band lists the other waiting sessions as links that open them', async ($, on) => {
  const clock = mock.clock(on)
  const runs: (readonly string[])[] = []
  on('session.id', () => ({ value: 'cli-2' }))
  on('process.run', (_, e) => {
    runs.push(e.argv)
    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('state.get', ($, e, next) =>
    e.plugin === 'limit-rings' && e.key === 'attention'
      ? { value: { value: { ...five, measuredAt: clock.now() }, version: 1 } }
      : next(e))
  const ui = await $.ui.mount({
    plugin: 'limit-rings',
    surface: 'desktop',
    component: 'AbovePrompt',
    props: {
      hasSurvey: false, isWorking: false, maxRows: 20, bodyColumns: 120,
      scroll: { offset: 0, bodyRows: 19 }, view: {},
    },
  })
  expect((await ui.find({ type: 'Text', text: /Waiting/ }))?.text).toBe('Waiting 4')
  expect(await ui.find({ type: 'Text', text: /Working/ })).toBeUndefined()
  const rows = await ui.findAll({ type: 'Markdown' })
  expect(rows.map(r => r.key)).toEqual(
    ['attention-open-local_1', 'attention-open-local_3', 'attention-open-local_4', 'attention-open-local_5'])
  expect((rows[1]?.props as { text: string }).text).toBe('[Session 3](https://limit-rings.invalid/open/local_3)')
  await ui.press({ key: 'attention-open-local_3', link: { href: 'https://limit-rings.invalid/open/local_3' } })
  expect(runs).toEqual([['open', link(3)]])
  expect(await ui.find({ type: 'Text', text: /done|permission/ })).toBeUndefined()
  expect(await ui.find({ type: 'Text', text: /more$/ })).toBeUndefined()
  expect(await ui.findAll({ type: 'Button' })).toHaveLength(0)
  await ui.unmount()
})

test('the band draws the sessions at work beside the waiting ones', async ($, on) => {
  const clock = mock.clock(on)
  on('session.id', () => ({ value: 'cli-own' }))
  on('state.get', ($, e, next) =>
    e.plugin === 'limit-rings' && e.key === 'attention'
      ? { value: { value: { ...mixed, measuredAt: clock.now() }, version: 1 } }
      : next(e))
  const ui = await $.ui.mount({
    plugin: 'limit-rings',
    surface: 'desktop',
    component: 'AbovePrompt',
    props: {
      hasSurvey: false, isWorking: false, maxRows: 20, bodyColumns: 120,
      scroll: { offset: 0, bodyRows: 19 }, view: {},
    },
  })
  expect((await ui.find({ type: 'Text', text: /^Working/ }))?.text).toBe('Working 3')
  expect((await ui.find({ type: 'Text', text: /^Waiting/ }))?.text).toBe('Waiting 2')
  const rows = await ui.findAll({ type: 'Markdown' })
  expect(rows.map(r => r.key)).toEqual([
    'working-open-local_3', 'working-open-local_4', 'working-open-local_5',
    'attention-open-local_1', 'attention-open-local_2',
  ])
  await ui.unmount()
})

test('ещё N opens the column to every session, Свернуть closes it', async ($, on) => {
  const clock = mock.clock(on)
  on('session.id', () => ({ value: 'cli-other' }))
  on('state.get', ($, e, next) =>
    e.plugin === 'limit-rings' && e.key === 'attention'
      ? { value: { value: { ...five, measuredAt: clock.now() }, version: 1 } }
      : next(e))
  const ui = await $.ui.mount({
    plugin: 'limit-rings',
    surface: 'desktop',
    component: 'AbovePrompt',
    props: {
      hasSurvey: false, isWorking: false, maxRows: 20, bodyColumns: 120,
      scroll: { offset: 0, bodyRows: 19 }, view: {},
    },
  })
  const opens = async () => (await ui.findAll({ type: 'Markdown' }))
    .map(r => r.key).filter(k => String(k).startsWith('attention-open-'))
  expect(await opens()).toHaveLength(3)
  const more = await ui.find({ type: 'Markdown', key: 'attention-more' })
  expect((more?.props as { text: string }).text).toBe('[2 more](https://limit-rings.invalid/toggle/attention)')
  await ui.press({ key: 'attention-more', link: { href: 'https://limit-rings.invalid/toggle/attention' } })
  expect(await opens()).toHaveLength(5)
  const less = await ui.find({ type: 'Markdown', key: 'attention-more' })
  expect((less?.props as { text: string }).text).toBe('[Show less](https://limit-rings.invalid/toggle/attention)')
  await ui.press({ key: 'attention-more', link: { href: 'https://limit-rings.invalid/toggle/attention' } })
  expect(await opens()).toHaveLength(3)
  await ui.unmount()
})

test('an Antigravity link opens the Antigravity app, a Claude one itself, nothing else opens', () => {
  expect(openArgv(link(1))).toEqual(['open', link(1)])
  expect(openArgv(`antigravity://open/${AGY}`)).toEqual(['open', '-b', 'com.google.antigravity'])
  expect(openArgv('antigravity://open/x;rm')).toBeUndefined()
  expect(openArgv('file:///Applications/Calculator.app')).toBeUndefined()
  expect(JSON.parse(seenStateText('{"session_id":"a","state":"decision","since":5}', t0)!))
    .toEqual({ session_id: 'a', state: 'decision', since: 5, seen_at: t0 / 1000 })
  expect(seenStateText('nope', t0)).toBeUndefined()
})

test('the band shows an Antigravity session at work and a press opens Antigravity', async ($, on) => {
  const clock = mock.clock(on)
  const runs: (readonly string[])[] = []
  const writes: { path: string; text: string }[] = []
  const agy = parseAttention(JSON.stringify({
    updated_at: t0 / 1000,
    sessions: [
      entry(1, 'decision'),
      { ...entry(2, 'working'), id: 'agy_2', cli_id: 'agy_2', title: 'Antigravity · test', link: `antigravity://open/${AGY}` },
    ],
  }), t0)!
  on('session.id', () => ({ value: 'cli-own' }))
  on('env.get', (_, e) => ({ value: e.name === 'HOME' ? '/Users/t' : undefined }))
  on('fs.read', () => ({ value: '{"session_id":"x","state":"working","since":1}' }))
  on('fs.write', (_, e) => {
    writes.push({ path: e.path, text: e.text })
    return { value: undefined }
  })
  on('process.run', (_, e) => {
    runs.push(e.argv)
    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('state.get', ($, e, next) =>
    e.plugin === 'limit-rings' && e.key === 'attention'
      ? { value: { value: { ...agy, measuredAt: clock.now() }, version: 1 } }
      : next(e))
  const ui = await $.ui.mount({
    plugin: 'limit-rings',
    surface: 'desktop',
    component: 'AbovePrompt',
    props: {
      hasSurvey: false, isWorking: false, maxRows: 20, bodyColumns: 120,
      scroll: { offset: 0, bodyRows: 19 }, view: {},
    },
  })
  expect((await ui.find({ type: 'Text', text: /^Working/ }))?.text).toBe('Working 1')
  const rows = await ui.findAll({ type: 'Markdown' })
  expect(rows.map(r => r.key)).toEqual(['working-open-agy_2', 'attention-open-local_1'])
  await ui.press({ key: 'working-open-agy_2', link: { href: 'https://limit-rings.invalid/open/agy_2' } })
  await new Promise(r => setTimeout(r, 0))
  expect(runs).toEqual([['open', '-b', 'com.google.antigravity']])
  expect(writes.map(w => w.path)).toEqual([`/Users/t/.gemini-limits/attention/${AGY}.json`])
  expect(JSON.parse(writes[0]!.text).seen_at).toBe(Math.round(clock.now() / 1000))
  await ui.unmount()
})

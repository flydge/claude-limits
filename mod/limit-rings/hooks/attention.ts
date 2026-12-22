// Pure logic for sessions waiting on the person. Each session writes its own state to
// ~/.claude/attention/<session id>.json (`stateFileText`); the menu bar app gathers them with
// the Claude app's titles and links into ~/.claude/attention.json (AttentionCore.swift), which
// the band draws (`parseAttention`). Which sessions show, and in what order, is decided there.

import type { Attention, AttentionSession, AttentionState } from '../types'
import { COLORS, type Lang } from './limits'

export type SessionState = AttentionState | 'ended'

export const QUESTION_TOOLS: readonly string[] = ['AskUserQuestion', 'ExitPlanMode']
// The Claude app's own tools: the next-step box that ends a turn, and a proposed session.
export const WRAP_UP = 'mcp__ccd_turn__wrap_up'
export const START_SESSION = 'mcp__ccd_session__start_session'
export const ATTENTION_POLL_MS = 2_000
export const ATTENTION_STALE_MS = 10_000
export const MAX_ROWS = 4
const TITLE_MAX = 60
/** A title in one of the band's two columns. */
export const COLUMN_TITLE_MAX = 42

// The state words are the dots' alt text: the band shows a state by its color alone.
export const ATTENTION_TEXT = {
  en: {
    permission: 'needs permission', question: 'has a question', decision: 'needs your decision', done: 'done',
    working: 'working', untitled: 'Untitled session',
    header: (n: number) => `${n} waiting for you`,
    waitingHeader: (n: number) => `Waiting ${n}`,
    workingHeader: (n: number) => `Working ${n}`,
    more: (n: number) => `${n} more`,
    less: 'Show less',
    minutes: (m: number) => (m < 60 ? `${m} min` : `${Math.floor(m / 60)} h${m % 60 ? ` ${m % 60} min` : ''}`),
  },
  ru: {
    permission: 'нужно разрешение', question: 'вопрос', decision: 'ждёт решения', done: 'готово',
    working: 'в работе', untitled: 'Сессия без названия',
    header: (n: number) => `${n} ${n % 10 === 1 && n % 100 !== 11 ? 'ждёт' : 'ждут'} ответа`,
    waitingHeader: (n: number) => `Ждут ${n}`,
    workingHeader: (n: number) => `В работе ${n}`,
    more: (n: number) => `ещё ${n}`,
    less: 'Свернуть',
    minutes: (m: number) => (m < 60 ? `${m} мин` : `${Math.floor(m / 60)} ч${m % 60 ? ` ${m % 60} мин` : ''}`),
  },
} as const

// The session's state as the hooks hear it. `waitingTool` is the tool a permission prompt
// or a question is held on: its call ending is the person's answer. `awaitsDecision` marks a
// turn that put a choice to the person: when it ends, it waits for a decision, not a look.
// `background` marks a main turn that stopped with background work still in flight
// (subagents, shells, workflows): the session is still at work until that work wakes it.
export type Tracker = {
  state: SessionState
  since: number
  waitingTool?: string
  awaitsDecision?: true
  background?: true
}

// The kinds of background work that wake the session when they end, as the Stop hook's
// `background_tasks` names them. Every other entry is left out: a watched artifact (a `monitor`
// that runs as long as the session does), a `teammate` (it stays `running` while idle between
// messages, and the hook does not say which), the CLI's own housekeeping (`dream`,
// `auto-mode scan`, `memory import`, `memory save`), a `cloud session`, and any kind this mod
// does not know, so a task that never ends cannot hold every turn at work.
export const WAKING_WORK: readonly string[] = ['subagent', 'shell', 'workflow', 'MCP task']

/** How many of the Stop hook's background tasks will wake the session. */
export function workInFlight(tasks: readonly { type?: unknown }[] | undefined): number {
  return (tasks ?? []).filter(t => typeof t?.type === 'string' && WAKING_WORK.includes(t.type)).length
}

/** What a tool call asks of the person: an answer while it runs, or a decision once the turn ends. */
export type Asks = 'answer' | 'decision'

export type AttentionEvent =
  | { kind: 'turn.start'; agentId?: string }
  | { kind: 'prompt.submit' }
  | { kind: 'permission'; tool: string }
  | { kind: 'tool.start'; tool: string; asks?: Asks }
  | { kind: 'tool.run'; tool: string }
  | { kind: 'tool.end'; tool: string }
  | { kind: 'turn.complete'; reason: string; agentId?: string }
  | { kind: 'stop'; backgroundTasks: number }
  | { kind: 'session.end'; reason?: string }

// A question tool, and a session offered for the person to start, hold the call for an answer;
// a next-step box with a question, buttons or `blocked`, and a proposed task card, leave the
// choice to the person once the turn ends.
export function asksOf(tool: string, input: Readonly<Record<string, unknown>>): Asks | undefined {
  if (QUESTION_TOOLS.includes(tool)) return 'answer'
  if (tool === START_SESSION) {
    if (input.initiation === 'offer') return 'answer'
    return input.initiation === 'own_initiative' ? 'decision' : undefined
  }
  if (tool === WRAP_UP) {
    const hasAsk = typeof input.ask === 'string' && input.ask.trim() !== ''
    const hasActions = Array.isArray(input.actions) && input.actions.length > 0
    return hasAsk || hasActions || input.blocked === true ? 'decision' : undefined
  }
  return undefined
}

// A permission prompt or a question holds the person whichever loop raised it; a turn's start
// and end count on the main loop only, as a subagent's turns end inside the main one.
// A main turn that stops with background work in flight (the Stop hook's `background_tasks`)
// stays at work rather than done, whichever of Stop and the turn's end is heard first; a
// decision it put to the person still waits for them. The next main turn clears the mark.
export function nextState(t: Tracker, ev: AttentionEvent, now: number): Tracker {
  const to = (state: SessionState, waitingTool: string | undefined, awaitsDecision: boolean, background = false): Tracker =>
    state === t.state && waitingTool === t.waitingTool && awaitsDecision === !!t.awaitsDecision &&
    background === !!t.background
      ? t
      : {
          state,
          since: state === t.state ? t.since : now,
          ...(waitingTool ? { waitingTool } : {}),
          ...(awaitsDecision ? { awaitsDecision: true as const } : {}),
          ...(background ? { background: true as const } : {}),
        }
  const marked = !!t.awaitsDecision
  const isWaiting = t.state === 'permission' || t.state === 'question'
  switch (ev.kind) {
    case 'turn.start':
      return ev.agentId ? t : to('working', undefined, false)
    case 'prompt.submit':
      return to('working', undefined, false)
    case 'permission':
      return to(QUESTION_TOOLS.includes(ev.tool) ? 'question' : 'permission', ev.tool, marked, !!t.background)
    case 'tool.start':
      if (ev.asks === 'answer' || QUESTION_TOOLS.includes(ev.tool)) return to('question', ev.tool, marked, !!t.background)
      return ev.asks === 'decision' ? to(t.state, t.waitingTool, true, !!t.background) : t
    case 'tool.run':
      // Allowed and about to run: a long command is work, not a permission prompt, while it runs.
      return t.state === 'permission' && t.waitingTool === ev.tool ? to('working', undefined, marked, !!t.background) : t
    case 'tool.end':
      return isWaiting && t.waitingTool === ev.tool ? to('working', undefined, marked, !!t.background) : t
    case 'stop': {
      const inFlight = ev.backgroundTasks > 0
      // Heard after the turn's end: a done turn with work in flight is back at work.
      if (t.state === 'done') return inFlight ? to('working', undefined, false, true) : t
      return t.state === 'working' ? to('working', t.waitingTool, marked, inFlight) : t
    }
    case 'turn.complete':
      if (ev.agentId) return t
      // Stopped by the person: neither at work nor waiting; the next prompt is work again.
      if (ev.reason === 'aborted') return to('ended', undefined, false)
      if (marked) return to('decision', undefined, false)
      return t.background ? to('working', undefined, false, true) : to('done', undefined, false)
    case 'session.end':
      // Quitting or restarting the app ends every session's process, yet a decision or a finished
      // turn still waits on the person: keep it (0.7.2). Only /clear drops the conversation itself;
      // a permission prompt, a question or work in flight dies with the process.
      if (ev.reason !== 'clear' && (t.state === 'decision' || t.state === 'done')) return t
      return to('ended', undefined, false)
  }
}

export function stateFileText(sessionId: string, t: Tracker): string {
  return JSON.stringify({ session_id: sessionId, state: t.state, since: Math.round(t.since / 1000) }) + '\n'
}

const LINK = /^claude:\/\/claude\.ai\/epitaxy\/local_[0-9a-f-]+$/
// An Antigravity session the menu bar app lists beside the Claude ones (`antigravity://open/<id>`).
const AGY_LINK = /^antigravity:\/\/open\/([0-9a-f-]+)$/
const STATES: readonly string[] = ['permission', 'question', 'decision', 'done', 'working']

// Only a link into the Claude app or to an Antigravity session is kept: the band opens it (`openArgv`).
export function parseAttention(text: string, now: number): Attention | null {
  let raw: any
  try {
    raw = JSON.parse(text)
  } catch {
    return null
  }
  if (!raw || typeof raw !== 'object' || !Array.isArray(raw.sessions)) return null
  const sessions: AttentionSession[] = raw.sessions
    .filter(
      (s: any) =>
        typeof s?.id === 'string' && typeof s.cli_id === 'string' && typeof s.title === 'string' &&
        STATES.includes(s.state) && typeof s.since === 'number' && Number.isFinite(s.since) &&
        typeof s.link === 'string' && isOpenableLink(s.link),
    )
    .map((s: any) => ({ id: s.id, cliId: s.cli_id, title: s.title, state: s.state, since: s.since * 1000, link: s.link }))
  const updated = typeof raw.updated_at === 'number' ? raw.updated_at : undefined
  return { measuredAt: updated ? updated * 1000 : now, sessions }
}

export const sameSessions = (a: Attention | null, b: Attention | null) =>
  JSON.stringify(a?.sessions ?? []) === JSON.stringify(b?.sessions ?? [])

// A column of at most `max` rows: all its sessions when they fit, else one row less and a count.
// An opened column (`ещё N` pressed) shows every session.
function column(sessions: readonly AttentionSession[], max: number) {
  const shown = sessions.length <= max ? sessions : sessions.slice(0, Math.max(0, max - 1))
  return { shown: [...shown], hidden: sessions.length - shown.length, canCollapse: false }
}

/** All of a column when the person opened it and it holds more than `max`, else the column as usual. */
export function openedColumn<T extends { shown: AttentionSession[]; hidden: number; canCollapse: boolean }>(
  band: T, all: readonly AttentionSession[], isOpen: boolean, max = MAX_ROWS): T {
  return isOpen && all.length > max ? { ...band, shown: [...all], hidden: 0, canCollapse: true } : band
}

/** The sessions waiting on the person, all but the band's own, in the app's order. */
export function bandSessions(a: Attention | null, ownId: string, max = MAX_ROWS) {
  const others = (a?.sessions ?? []).filter(s => s.cliId !== ownId && s.state !== 'working')
  return {
    ...column(others, max), all: others, total: others.length, isBlocking: others.some(s => s.state !== 'done'),
    needsPermission: others.some(s => s.state === 'permission'),
  }
}

/** The other sessions at work now, in the app's order. */
export function workingBand(a: Attention | null, ownId: string, max = MAX_ROWS) {
  const others = (a?.sessions ?? []).filter(s => s.cliId !== ownId && s.state === 'working')
  return { ...column(others, max), all: others, total: others.length }
}

export const minutesWaiting = (since: number, now: number) => Math.max(0, Math.floor((now - since) / 60_000))

export function shortTitle(title: string, lang: Lang, max = TITLE_MAX): string {
  const t = title.trim()
  if (!t) return ATTENTION_TEXT[lang].untitled
  return t.length > max ? t.slice(0, max - 1).trimEnd() + '…' : t
}

export function stateColor(state: AttentionState): string {
  return state === 'done' ? COLORS.ok : state === 'working' ? COLORS.work
    : state === 'permission' ? COLORS.danger : COLORS.warn
}

export function dotSvg(color: string): string {
  return `<svg xmlns="http://www.w3.org/2000/svg" width="12" height="12" viewBox="0 0 12 12">` +
    `<circle cx="6" cy="6" r="4" fill="${color}"/></svg>`
}

// Tabler's bell outline (MIT), stroked in the state's color like the menu bar's bell.
export function bellSvg(color: string): string {
  return `<svg xmlns="http://www.w3.org/2000/svg" width="14" height="14" viewBox="0 0 24 24" fill="none" ` +
    `stroke="${color}" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">` +
    `<path d="M10 5a2 2 0 1 1 4 0a7 7 0 0 1 4 6v3a4 4 0 0 0 2 3h-16a4 4 0 0 0 2 -3v-3a7 7 0 0 1 4 -6"/>` +
    `<path d="M9 17v1a3 3 0 0 0 6 0v-1"/></svg>`
}

/** The band's link to a session: https, so the desktop draws it, and answered by the mod. */
export const openHref = (s: AttentionSession) => `https://limit-rings.invalid/open/${s.id}`
/** The `ещё N` / `Свернуть` link of a column: a press opens the column to all its sessions or closes it. */
export const toggleHref = (column: BandColumn) => `https://limit-rings.invalid/toggle/${column}`
export type BandColumn = 'working' | 'attention'

/** A title as markdown text: its markdown characters escaped, so it stays one link's text. */
export const markdownText = (t: string) => t.replace(/[\\`*_[\]()<>#!|~]/g, c => `\\${c}`)

export const isOpenableLink = (link: string) => LINK.test(link) || AGY_LINK.test(link)

/** The Antigravity conversation a link names, or undefined for a Claude app link. */
export const antigravityId = (link: string) => AGY_LINK.exec(link)?.[1]

/** How a pressed link opens: a Claude app link as itself, an Antigravity one by opening the app,
 * as its own URL scheme is not registered (the menu bar app does the same). */
export function openArgv(link: string): string[] | undefined {
  if (LINK.test(link)) return ['open', link]
  if (AGY_LINK.test(link)) return ['open', '-b', 'com.google.antigravity']
  return undefined
}

/** Its state file with `seen_at`, so the bell and the band stop listing a turn the person opened. */
export function seenStateText(text: string, nowMs: number): string | undefined {
  try {
    const raw = JSON.parse(text)
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined
    return JSON.stringify({ ...raw, seen_at: Math.round(nowMs / 1000) }) + '\n'
  } catch {
    return undefined
  }
}

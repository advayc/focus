export type Session = {
  id: string;
  name: string;
  start: number; // milliseconds since Unix epoch
  plannedEnd: number;
  actualEnd?: number;
};

const APPLE_EPOCH = 978307200;

function swiftDate(seconds: unknown): number | undefined {
  if (typeof seconds !== "number") return;
  const ms = (seconds + APPLE_EPOCH) * 1000;
  // JavaScript dates are limited to 100 million days on either side of 1970.
  if (Math.abs(ms) <= 8.64e15) return ms;
}

export function readSession(raw: unknown): Session | null {
  if (!raw || typeof raw !== "object") return null;
  const value = raw as Record<string, unknown>;
  if (typeof value.id !== "string" || typeof value.name !== "string") return null;
  const start = swiftDate(value.start);
  const plannedEnd = swiftDate(value.plannedEnd);
  const actualEnd = swiftDate(value.actualEnd);
  if (start === undefined || plannedEnd === undefined || (value.actualEnd != null && actualEnd === undefined)) return null;
  return {
    id: value.id, name: value.name.trim() || "Focus session", start, plannedEnd,
    ...(actualEnd === undefined ? {} : { actualEnd }),
  };
}

function endOf(session: Session, now: number): number {
  return Math.max(session.start, session.actualEnd ?? Math.min(now, session.plannedEnd));
}

export function elapsed(session: Session, now = session.actualEnd ?? Date.now()): number {
  return endOf(session, now) - session.start;
}

export function duration(milliseconds: number): string {
  const minutes = Math.floor(Math.max(0, milliseconds) / 60000);
  const hours = Math.floor(minutes / 60);
  return hours ? `${hours}h ${minutes % 60}m` : `${minutes}m`;
}

export function blockHold(raw: unknown): number | null {
  if (!raw || typeof raw !== "object") return null;
  const value = raw as Record<string, unknown>;
  if (value.running !== true || value.paused !== true) return null;
  if (typeof value.remaining !== "number" || !Number.isFinite(value.remaining) || value.remaining < 0) return null;
  return value.remaining * 1000;
}

export function countdown(milliseconds: number): string {
  const seconds = Math.max(0, Math.ceil(milliseconds / 1000));
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor((seconds % 3600) / 60);
  const rest = String(seconds % 60).padStart(2, "0");
  return `${String(hours).padStart(2, "0")}:${String(minutes).padStart(2, "0")}:${rest}`;
}

type Day = { date: Date; ms: number };

/** Use local midnight boundaries so 23- and 25-hour days work across clock changes. */
function addToWeek(days: Day[], sessions: Session[], now: number, end: number) {
  const start = days[0].date.getTime();
  for (const session of sessions) {
    const stop = endOf(session, now);
    if (stop <= start || session.start >= end) continue;
    for (let i = 0; i < days.length; i++) {
      const from = days[i].date.getTime();
      if (from >= stop) break;
      const to = days[i + 1]?.date.getTime() ?? end;
      if (session.start < to) days[i].ms += Math.min(stop, to) - Math.max(session.start, from);
    }
  }
}

export function lastSevenDays(sessions: Session[], now = new Date()): Day[] {
  const cursor = new Date(now);
  cursor.setHours(0, 0, 0, 0);
  cursor.setDate(cursor.getDate() - 6);
  const days = Array.from({ length: 7 }, () => {
    const date = new Date(cursor);
    cursor.setDate(cursor.getDate() + 1);
    return { date, ms: 0 };
  });
  addToWeek(days, sessions, now.getTime(), cursor.getTime());
  return days;
}

export function normalizeName(value: string): string {
  return value.trim().normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLocaleLowerCase();
}

export const defaultName = normalizeName("Focus session");

// Match Swift String.count for names containing emoji or combining marks.
function exceedsGroupLimit(name: string): boolean {
  let count = 0;
  for (const _ of new Intl.Segmenter().segment(name)) if (++count > 120) return true;
  return false;
}

export function validateName(input: string): string {
  const name = input.trim();
  if (!name) throw new Error("Enter a subject or group.");
  if (/[\p{Cc}\p{Cf}]/u.test(name) || (name.length > 120 && exceedsGroupLimit(name))) {
    throw new Error("Use a single line of at most 120 characters.");
  }
  if (normalizeName(name) === defaultName) throw new Error("Choose a name other than the default ‘Focus session’.");
  return name;
}

/** Sending setGroupColor replaces the Mac app's custom color, even on a rename. */
export function groupEdits(names: string[], input: string, original?: string, colorIndex?: number) {
  const name = validateName(input);
  const key = normalizeName(name);
  const existing = names.find((item) => normalizeName(item) === key);
  const commands = [];
  if (original !== undefined) {
    const oldName = validateName(original);
    const oldKey = normalizeName(oldName);
    if (!names.some((item) => normalizeName(item) === oldKey)) throw new Error("That group no longer exists.");
    if (oldKey !== key && existing) throw new Error("A group with that name already exists.");
    if (name !== oldName) commands.push({ type: "renameGroup", oldName, name });
  } else {
    if (existing) return { name: existing, existing: true, commands: [] };
    commands.push({ type: "addGroup", name });
  }
  if (colorIndex !== undefined) commands.push({ type: "setGroupColor", name, colorIndex });
  return { name, existing: false, commands };
}

export function uniqueGroups(names: string[]): string[] {
  const unique = new Map<string, string>();
  for (const name of new Set(names)) {
    const trimmed = name.trim();
    const key = normalizeName(trimmed);
    if (trimmed && key !== defaultName && !unique.has(key)) unique.set(key, trimmed);
  }
  const result = [...unique.values()];
  if (result.length > 1) result.sort(new Intl.Collator(undefined, { sensitivity: "base" }).compare);
  return result;
}

/** Index completed work once per archive. Only open sessions change on a clock tick. */
export function prepareStatistics(sessions: Session[]) {
  type Group = { name: string; ms: number; open: Session[] };
  const groups = new Map<string, Group>();
  const spellings = new Map<string, Group>();
  const open: Session[] = [];
  const completed: Session[] = [];
  for (const session of sessions) {
    let group = spellings.get(session.name);
    if (!group) {
      const key = normalizeName(session.name);
      group = groups.get(key) ?? { name: session.name, ms: 0, open: [] };
      groups.set(key, group);
      spellings.set(session.name, group);
    }
    if (session.actualEnd === undefined) {
      open.push(session);
      group.open.push(session);
    } else {
      completed.push(session);
      group.ms += elapsed(session);
    }
  }
  let week: Day[] | undefined;
  return (now: number) => {
    const today = new Date(now);
    today.setHours(0, 0, 0, 0);
    if (!week || week[6].date.getTime() !== today.getTime()) week = lastSevenDays(completed, today);
    const days = week.map(day => ({ ...day }));
    addToWeek(days, open, now, now);
    const totals = Array.from(groups.values(), (group) => ({
      name: group.name,
      ms: group.open.reduce((sum, session) => sum + elapsed(session, now), group.ms),
    })).sort((a, b) => b.ms - a.ms || a.name.localeCompare(b.name));
    return { days, totals };
  };
}

export type Session = {
  id: string;
  name: string;
  start: number; // milliseconds since Unix epoch
  plannedEnd: number;
  actualEnd?: number;
};

const APPLE_EPOCH = 978307200;

export function readSession(raw: unknown): Session | null {
  if (!raw || typeof raw !== "object") return null;
  const value = raw as Record<string, unknown>;
  if (
    typeof value.id !== "string" || typeof value.name !== "string" ||
    typeof value.start !== "number" || typeof value.plannedEnd !== "number" ||
    !Number.isFinite(value.start) || !Number.isFinite(value.plannedEnd) ||
    (value.actualEnd != null && (typeof value.actualEnd !== "number" || !Number.isFinite(value.actualEnd)))
  ) return null;
  return {
    id: value.id,
    name: value.name.trim() || "Focus session",
    start: (value.start + APPLE_EPOCH) * 1000,
    plannedEnd: (value.plannedEnd + APPLE_EPOCH) * 1000,
    ...(typeof value.actualEnd === "number" ? { actualEnd: (value.actualEnd + APPLE_EPOCH) * 1000 } : {}),
  };
}

export function endOf(session: Session, now = Date.now()): number {
  return Math.max(session.start, session.actualEnd ?? Math.min(now, session.plannedEnd));
}

export function elapsed(session: Session, now = session.actualEnd ?? Date.now()): number {
  return Math.max(0, endOf(session, now) - session.start);
}

export function duration(milliseconds: number): string {
  const minutes = Math.floor(Math.max(0, milliseconds) / 60000);
  const hours = Math.floor(minutes / 60);
  return hours ? `${hours}h ${minutes % 60}m` : `${minutes}m`;
}

/** Seconds left while a block is paused. Missing or inactive status means the countdown is live. */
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

export function lastSevenDays(sessions: Session[], now = new Date()): { date: Date; ms: number }[] {
  const today = new Date(now); today.setHours(0, 0, 0, 0);
  return Array.from({ length: 7 }, (_, i) => {
    const start = new Date(today); start.setDate(start.getDate() - (6 - i));
    const end = new Date(start); end.setDate(end.getDate() + 1);
    const ms = sessions.reduce((sum, session) => sum + Math.max(0, Math.min(end.getTime(), endOf(session, now.getTime())) - Math.max(start.getTime(), session.start)), 0);
    return { date: start, ms };
  });
}

export function normalizeName(value: string): string {
  return value.trim().normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLocaleLowerCase();
}

export function uniqueGroups(names: string[]): string[] {
  const unique = new Map<string, string>();
  const defaultName = normalizeName("Focus session");
  for (const name of names) {
    const trimmed = name.trim();
    const key = normalizeName(trimmed);
    if (trimmed && key !== defaultName && !unique.has(key)) unique.set(key, trimmed);
  }
  return [...unique.values()].sort((a, b) => a.localeCompare(b, undefined, { sensitivity: "base" }));
}

/** Index completed work once per archive. Only open sessions change on a clock tick. */
export function prepareStatistics(sessions: Session[]) {
  const groups = new Map<string, { name: string; ms: number; open: Session[] }>();
  const open: Session[] = [];
  const completed: Session[] = [];
  for (const session of sessions) {
    const key = normalizeName(session.name);
    let group = groups.get(key);
    if (!group) {
      group = { name: session.name, ms: 0, open: [] };
      groups.set(key, group);
    }
    if (session.actualEnd === undefined) {
      open.push(session);
      group.open.push(session);
    } else {
      completed.push(session);
      group.ms += elapsed(session);
    }
  }
  let week: ReturnType<typeof lastSevenDays> | undefined;
  return (now: number) => {
    const today = new Date(now);
    today.setHours(0, 0, 0, 0);
    if (!week || week[6].date.getTime() !== today.getTime()) week = lastSevenDays(completed, today);
    const currentWeek = week;
    const days = currentWeek.map(({ date, ms }, i) => {
      const end = currentWeek[i + 1]?.date.getTime() ?? now;
      for (const session of open) {
        ms += Math.max(0, Math.min(end, endOf(session, now)) - Math.max(date.getTime(), session.start));
      }
      return { date, ms };
    });
    const totals = Array.from(groups.values(), (group) => ({
      name: group.name,
      ms: group.open.reduce((sum, session) => sum + elapsed(session, now), group.ms),
    })).sort((a, b) => b.ms - a.ms || a.name.localeCompare(b.name));
    return { days, totals };
  };
}

export function groupTotals(sessions: Session[], now = Date.now()): { name: string; ms: number }[] {
  return prepareStatistics(sessions)(now).totals;
}

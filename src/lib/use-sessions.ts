import { useCallback, useEffect, useMemo, useState } from "react";
import { pausedRemaining, root, sessions } from "./storage";
import { watchFolder } from "./watch";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
const run = promisify(execFile);
import type { Session } from "./model";

async function trackerIsRunning(): Promise<boolean> {
  try {
    // Finder and the Dock can launch Focus directly after a clean quit.
    const { stdout } = await run("/usr/bin/lsappinfo", ["find", "bundleID=local.controltrack.tracker"]);
    return stdout.includes("ASN:");
  } catch { return false; }
}

export function useSessions() {
  const [data, setData] = useState<Session[]>([]);
  const [isLoading, setLoading] = useState(true);
  const [error, setError] = useState<string>();
  const [now, setNow] = useState(Date.now);
  const [trackerRunning, setTrackerRunning] = useState<boolean | undefined>();
  const [heldRemaining, setHeldRemaining] = useState<number | null>(null);
  /** `sessions()` returns the same array while the file is unchanged, so React skips the render. */
  const current = useMemo(() => data.find((session) => session.actualEnd === undefined), [data]);
  const load = useCallback(async () => {
    try {
      const [history, held] = await Promise.all([sessions(), pausedRemaining()]);
      setData(history);
      setHeldRemaining(held);
      // The existing file check also advances idle charts past midnight without a second timer.
      const time = Date.now();
      setNow((previous) => new Date(previous).toDateString() === new Date(time).toDateString() ? previous : time);
      setError(undefined);
    }
    catch (err) { setError(err instanceof Error ? err.message : "Could not read session history."); }
    finally { setLoading(false); }
  }, []);
  const refresh = useCallback(async () => {
    await load();
    setTrackerRunning(await trackerIsRunning());
  }, [load]);
  useEffect(() => {
    void refresh();
    // File events refresh the archive without launching a process.
    return watchFolder(root, () => void load(), { debounce: 150, fallback: 60_000 });
  }, [load, refresh]);
  useEffect(() => {
    const check = setInterval(() => void trackerIsRunning().then(setTrackerRunning), 60_000);
    return () => clearInterval(check);
  }, []);
  useEffect(() => {
    const start = Date.now();
    setNow(start);
    if (!current || heldRemaining !== null || trackerRunning === false || current.plannedEnd <= start) return;
    const clock = setInterval(() => {
      const time = Date.now();
      setNow(time);
      if (time >= current.plannedEnd) clearInterval(clock);
    }, 1000);
    return () => clearInterval(clock);
  }, [current, trackerRunning, heldRemaining]);
  return { data, current, isLoading, error, now, refresh, trackerRunning, heldRemaining };
}

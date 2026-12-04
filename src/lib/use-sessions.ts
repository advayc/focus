import { useEffect, useState } from "react";
import { pausedRemaining, root, sessions } from "./storage";
import { watchFolder } from "./watch";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
const run = promisify(execFile);
import type { Session } from "./model";

async function trackerIsRunning(): Promise<boolean> {
  try {
    const { stdout } = await run("/bin/launchctl", ["print", `gui/${process.getuid?.()}/local.focusledger.tracker`]);
    return /state = running/.test(stdout);
  } catch { return false; }
}

export function useSessions() {
  const [data, setData] = useState<Session[]>([]);
  const [isLoading, setLoading] = useState(true);
  const [error, setError] = useState<string>();
  const [now, setNow] = useState(Date.now());
  const [trackerRunning, setTrackerRunning] = useState<boolean | undefined>();
  const [heldRemaining, setHeldRemaining] = useState<number | null>(null);
  /** `sessions()` returns the same array while the file is unchanged, so React skips the render. */
  async function load() {
    try {
      const [history, held] = await Promise.all([sessions(), pausedRemaining()]);
      setData(history);
      setHeldRemaining(held);
      setError(undefined);
    }
    catch (err) { setError(err instanceof Error ? err.message : "Could not read session history."); }
    finally { setLoading(false); }
  }
  async function refresh() {
    await load();
    setTrackerRunning(await trackerIsRunning());
  }
  useEffect(() => {
    void refresh();
    // File events replace the old 5 second poll. The slow fallback also rechecks the tracker.
    return watchFolder(root, () => void load(), { debounce: 150, fallback: 60_000 });
  }, []);
  useEffect(() => {
    const check = setInterval(() => void trackerIsRunning().then(setTrackerRunning), 60_000);
    return () => clearInterval(check);
  }, []);
  useEffect(() => {
    if (heldRemaining !== null || trackerRunning === false || !data.some((session) => session.actualEnd === undefined)) return;
    setNow(Date.now());
    const clock = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(clock);
  }, [data, trackerRunning, heldRemaining]);
  return { data, isLoading, error, now, refresh, trackerRunning, heldRemaining };
}

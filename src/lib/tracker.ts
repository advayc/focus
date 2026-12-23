import { execFile } from "node:child_process";
import { promisify } from "node:util";

const run = promisify(execFile);

export async function startTracker(): Promise<void> {
  const uid = process.getuid?.();
  if (uid === undefined) throw new Error("Could not identify the current macOS user.");
  await run("/bin/launchctl", ["kickstart", `gui/${uid}/local.focusledger.tracker`]);
}

export async function trackerIsRunning(): Promise<boolean> {
  try {
    // Finder and the Dock can launch Focus directly after a clean quit.
    const { stdout } = await run("/usr/bin/lsappinfo", ["find", "bundleID=local.controltrack.tracker"]);
    return stdout.includes("ASN:");
  } catch { return false; }
}

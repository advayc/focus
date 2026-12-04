import { watch, promises as fs, type FSWatcher, type Stats } from "node:fs";
import path from "node:path";

/** Changes when a file is replaced or rewritten. Used to skip parsing an unchanged file. */
export function fileSignature(stat: Stats): string {
  return `${stat.ino}:${stat.size}:${stat.mtimeMs}`;
}

type WatchOptions = {
  /** Folds a burst of events into one call. */
  debounce?: number;
  /** A slow safety check in case the watcher misses something or fails. */
  fallback?: number;
};

/**
 * Calls `onChange` after anything in `folder` changes. Returns a function that stops watching.
 * If the folder can't be watched, the fallback interval keeps `onChange` running.
 */
export function watchFolder(folder: string, onChange: () => void, options: WatchOptions = {}): () => void {
  const { debounce = 150, fallback = 60_000 } = options;
  let timer: NodeJS.Timeout | undefined;
  let watcher: FSWatcher | undefined;
  let stopped = false;
  const fire = () => {
    if (stopped) return;
    clearTimeout(timer);
    timer = setTimeout(onChange, debounce);
  };
  try {
    watcher = watch(folder, { persistent: false }, fire);
    watcher.on("error", () => {
      watcher?.close();
      watcher = undefined;
    });
  } catch {
    watcher = undefined;
  }
  const interval = setInterval(onChange, watcher ? fallback : Math.min(fallback, 5_000));
  return () => {
    stopped = true;
    clearTimeout(timer);
    clearInterval(interval);
    watcher?.close();
  };
}

/**
 * Resolves with the text of `file` once it exists, or `undefined` after `timeout` ms.
 * It watches the folder rather than polling, with a slow poll as a backstop.
 */
export function waitForFile(file: string, timeout: number, poll = 1_000): Promise<string | undefined> {
  return new Promise((resolve, reject) => {
    let done = false;
    let reading = false;
    let again = false;
    let expired = false;
    let watcher: FSWatcher | undefined;
    const finish = (error: unknown, text?: string) => {
      if (done) return;
      done = true;
      clearTimeout(deadline);
      clearInterval(interval);
      watcher?.close();
      if (error) reject(error);
      else resolve(text);
    };
    const attempt = async () => {
      if (done) return;
      if (reading) {
        again = true;
        return;
      }
      reading = true;
      try {
        finish(undefined, await fs.readFile(file, "utf8"));
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") finish(error);
        else if (expired) finish(undefined, undefined);
      } finally {
        reading = false;
        if (again && !done) {
          again = false;
          void attempt();
        }
      }
    };
    try {
      // Atomic writers rename a temporary file into place, so any event in the folder counts.
      watcher = watch(path.dirname(file), { persistent: false }, () => void attempt());
      watcher.on("error", () => undefined);
    } catch {
      watcher = undefined;
    }
    const interval = setInterval(() => void attempt(), poll);
    const deadline = setTimeout(() => {
      expired = true;
      void attempt();
    }, timeout);
    void attempt();
  });
}

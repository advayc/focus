import { closeMainWindow, showToast, Toast } from "@raycast/api";
import { openFocus } from "./lib/storage";

export default async function showFocus() {
  try {
    await openFocus();
    await closeMainWindow();
  } catch (error) {
    await showToast({ style: Toast.Style.Failure, title: "Could not open Focus", message: error instanceof Error ? error.message : undefined });
  }
}

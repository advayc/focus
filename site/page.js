const video = document.querySelector("video");
const chapters = document.querySelector(".chapters");
const buttons = [...chapters.querySelectorAll("button")];

function playFrom(seconds) {
  video.controls = true;
  video.currentTime = seconds;
  // Native controls remain available if automatic playback is denied.
  video.play().catch(() => video.focus());
}

const playButton = document.querySelector(".play");
video.controls = false;
playButton.hidden = false;
playButton.addEventListener("click", () => playFrom(0));
video.addEventListener("play", () => { video.controls = true; playButton.hidden = true; });
video.addEventListener("ended", () => { video.controls = false; playButton.hidden = false; });

chapters.hidden = false;
for (const button of buttons) {
  button.addEventListener("click", () => playFrom(Number(button.dataset.start)));
}
document.querySelector(".watch").addEventListener("click", () => playFrom(0));

function updateChapter() {
  const active = buttons.findLast(button => Number(button.dataset.start) <= video.currentTime);
  for (const button of buttons) {
    if (button === active && !video.ended) button.setAttribute("aria-current", "true");
    else button.removeAttribute("aria-current");
  }
}
video.addEventListener("timeupdate", updateChapter);
video.addEventListener("ended", updateChapter);

const copyInstall = document.querySelector("#copy-install");
const installScript = document.querySelector("#install-script");
const copyStatus = document.querySelector("#copy-status");
copyInstall.hidden = false;
copyInstall.addEventListener("click", async () => {
  try {
    await navigator.clipboard.writeText(installScript.textContent.trim());
    copyStatus.textContent = "Command copied.";
  } catch {
    const range = document.createRange();
    range.selectNodeContents(installScript);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    copyStatus.textContent = "Command selected. Press Command-C to copy.";
  }
});

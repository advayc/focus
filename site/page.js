function setupPlayer() {
  const player = document.querySelector(".player");
  const video = player.querySelector("video");
  const cover = player.querySelector(".play");
  const controls = player.querySelector(".transport");
  const toggle = controls.querySelector(".toggle");
  const clock = controls.querySelector(".clock");
  const seek = controls.querySelector(".timeline input");
  const preview = controls.querySelector(".preview-time");
  const mute = controls.querySelector(".mute");
  const volume = controls.querySelector(".volume");
  const speed = controls.querySelector(".speed");
  const expand = controls.querySelector(".expand");
  const chapters = document.querySelector(".chapters");
  const buttons = [...chapters.querySelectorAll("button")];
  const hover = matchMedia("(hover: hover)");
  let idleTimer;
  let activeChapter;

  function showControls() {
    player.classList.remove("idle");
    clearTimeout(idleTimer);
    if (video.paused) return;
    idleTimer = setTimeout(() => {
      if (video.paused || controls.matches(":active") || controls.querySelector(":focus-visible")) return;
      if (hover.matches && controls.matches(":hover")) return;
      player.classList.add("idle");
    }, 2500);
  }

  function label(button, text) {
    button.setAttribute("aria-label", text);
    button.title = text;
  }

  function format(seconds) {
    return Math.floor(seconds / 60) + ":" + String(Math.floor(seconds % 60)).padStart(2, "0");
  }

  function chapterAt(seconds) {
    return buttons.findLast(button => Number(button.dataset.start) <= seconds);
  }

  function updateTime() {
    if (Number.isFinite(video.duration) && Number(seek.max) !== video.duration) {
      seek.max = video.duration;
      clock.lastElementChild.textContent = " / " + format(seek.max);
    }
    seek.value = video.currentTime;
    seek.style.setProperty("--fill", video.currentTime / seek.max * 100 + "%");
    const time = format(video.currentTime);
    clock.firstElementChild.textContent = time;
    seek.setAttribute("aria-valuetext", time + " of " + format(seek.max));
    const chapter = video.ended ? undefined : chapterAt(video.currentTime);
    if (chapter !== activeChapter) {
      activeChapter?.removeAttribute("aria-current");
      chapter?.setAttribute("aria-current", "true");
      activeChapter = chapter;
    }
  }

  function updatePlayback() {
    const previousFocus = document.activeElement;
    cover.hidden = !video.ended;
    controls.hidden = video.ended;
    toggle.classList.toggle("playing", !video.paused);
    label(toggle, video.paused ? "Play" : "Pause");
    if (video.ended) {
      label(cover, "Replay the Focus walkthrough");
      if (controls.contains(previousFocus)) cover.focus({ preventScroll: true });
    } else if (previousFocus === cover) toggle.focus({ preventScroll: true });
    showControls();
    updateTime();
  }

  function showError() {
    controls.hidden = cover.hidden = true;
    player.querySelector(".player-error").hidden = false;
  }

  function playFrom(seconds) {
    if (video.error || video.networkState === video.NETWORK_NO_SOURCE) video.load();
    if (seconds !== undefined) video.currentTime = seconds;
    video.play().catch(error => {
      if (error.name === "AbortError") return;
      if (error.name === "NotAllowedError") {
        cover.hidden = false;
        controls.hidden = true;
        cover.focus({ preventScroll: true });
      } else showError();
    });
  }

  function togglePlayback() {
    if (video.paused) playFrom(video.ended ? 0 : undefined);
    else video.pause();
  }

  function updateVolume() {
    const silent = video.muted || video.volume === 0;
    mute.classList.toggle("muted", silent);
    label(mute, silent ? "Unmute" : "Mute");
    volume.value = silent ? 0 : Math.round(video.volume * 100);
    volume.style.setProperty("--fill", volume.value + "%");
    volume.setAttribute("aria-valuetext", volume.value + "%");
  }

  function toggleMute() {
    if (video.volume === 0) {
      video.volume = 1;
      video.muted = false;
    } else video.muted = !video.muted;
  }

  async function toggleFullscreen() {
    try {
      if (document.fullscreenElement === player) await document.exitFullscreen();
      else if (document.fullscreenEnabled) await player.requestFullscreen();
      else video.webkitEnterFullscreen();
    } catch {
      // Some embedded browsers disallow fullscreen even when the API is present.
      expand.hidden = true;
    }
  }

  cover.addEventListener("click", togglePlayback);
  toggle.addEventListener("click", togglePlayback);
  video.addEventListener("click", () => {
    if (player.classList.contains("idle") && !hover.matches) showControls();
    else togglePlayback();
  });
  player.addEventListener("pointermove", event => {
    if (event.pointerType === "mouse") showControls();
  });
  controls.addEventListener("pointerleave", showControls);
  controls.addEventListener("pointerup", showControls);
  controls.addEventListener("focusin", showControls);
  controls.addEventListener("focusout", () => {
    // A tap on the film can blur a previously used slider before the click.
    if (!player.classList.contains("idle")) showControls();
  });
  video.addEventListener("play", updatePlayback);
  video.addEventListener("playing", () => { player.querySelector(".player-error").hidden = true; });
  video.addEventListener("pause", updatePlayback);
  video.addEventListener("ended", updatePlayback);
  video.addEventListener("error", showError);
  video.querySelector("source").addEventListener("error", showError);
  video.addEventListener("timeupdate", updateTime);
  video.addEventListener("durationchange", updateTime);
  video.addEventListener("volumechange", updateVolume);
  mute.addEventListener("click", toggleMute);
  volume.addEventListener("input", () => {
    video.volume = volume.valueAsNumber / 100;
    video.muted = video.volume === 0;
  });
  seek.addEventListener("input", () => {
    video.currentTime = seek.valueAsNumber;
    updateTime();
  });
  seek.addEventListener("pointermove", event => {
    if (event.pointerType !== "mouse") return;
    const rect = seek.getBoundingClientRect();
    const fraction = Math.max(0, Math.min(1, (event.clientX - rect.left) / rect.width));
    const seconds = fraction * seek.max;
    preview.textContent = format(seconds) + " · " + chapterAt(seconds).lastChild.textContent;
    preview.style.setProperty("--position", fraction * 100 + "%");
    preview.hidden = false;
  });
  seek.addEventListener("pointerleave", () => { preview.hidden = true; });

  const rates = [1, 1.25, 1.5, 2, 0.75];
  speed.addEventListener("click", () => {
    video.playbackRate = rates[(rates.indexOf(video.playbackRate) + 1) % rates.length];
  });
  video.addEventListener("ratechange", () => {
    speed.textContent = video.playbackRate + "×";
    label(speed, "Change playback speed (" + speed.textContent + ")");
  });
  expand.hidden = !document.fullscreenEnabled && !video.webkitEnterFullscreen;
  expand.addEventListener("click", toggleFullscreen);
  document.addEventListener("fullscreenchange", () => {
    label(expand, document.fullscreenElement === player ? "Exit fullscreen" : "Enter fullscreen");
    showControls();
  });

  player.addEventListener("keydown", event => {
    if (controls.hidden || event.altKey || event.ctrlKey || event.metaKey) return;
    const key = event.key.toLowerCase();
    if (key === "m") toggleMute();
    else if (key === "f" && !expand.hidden) toggleFullscreen();
    else if (key === "k" || (key === " " && event.target.matches("input"))) togglePlayback();
    else if (event.target !== volume && (key === "arrowleft" || key === "arrowright")) {
      video.currentTime = Math.max(0, Math.min(seek.max, video.currentTime + (key === "arrowleft" ? -5 : 5)));
    } else return;
    event.preventDefault();
    showControls();
  });

  for (const button of buttons) {
    button.addEventListener("click", () => playFrom(Number(button.dataset.start)));
  }
  document.querySelector(".watch").addEventListener("click", () => playFrom(0));
  video.controls = false;
  cover.hidden = chapters.hidden = false;
  updateVolume();
}

setupPlayer();

const copyInstall = document.querySelector("#copy-install");
const installScript = document.querySelector("#install-script");
const copyStatus = document.querySelector("#copy-status");

async function copyInstallCommand() {
  copyStatus.textContent = "";
  try {
    await navigator.clipboard.writeText(installScript.textContent.trim());
    copyStatus.textContent = "Command copied.";
  } catch {
    // Let the jump to #install finish before selecting the command.
    await new Promise(requestAnimationFrame);
    const range = document.createRange();
    range.selectNodeContents(installScript);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    copyStatus.textContent = "Command selected. Press Command-C to copy.";
  }
}

copyInstall.hidden = false;
copyInstall.addEventListener("click", copyInstallCommand);
document.querySelector('.primary[href="#install"]').addEventListener("click", copyInstallCommand);

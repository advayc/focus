(() => {
  const panel = document.querySelector(".music");
  const find = selector => panel.querySelector(selector);
  const audio = find("audio");
  const video = document.querySelector("#demo video");
  const queue = find(".music-queue");
  const tracks = find("#music-tracks");
  const loop = find(".music-loop");
  const toggle = find(".music-toggle");
  const mute = find(".music-mute");
  const seek = find(".music-seek");
  const volume = find(".music-volume");
  const artist = find(".music-artist");

  // Only load the walkthrough's audio when the visitor interacts with playback.
  audio.src = video.querySelector("source").src;
  video.addEventListener("play", () => audio.pause());
  audio.addEventListener("play", () => {
    video.pause();
    artist.textContent = "Madvillain";
    updatePlayback();
  });
  audio.addEventListener("pause", updatePlayback);

  function updatePlayback() {
    toggle.title = audio.paused ? "Play music" : "Pause music";
    toggle.setAttribute("aria-label", toggle.title);
    find(".music-toggle path").setAttribute("d", audio.paused ? "M4 2v12l10-6Z" : "M4 3h3v10H4zm5 0h3v10H9Z");
  }

  function play() {
    audio.play().catch(error => {
      if (error.name !== "AbortError") artist.textContent = "Audio unavailable. Try the walkthrough.";
    });
  }

  function progress() {
    const seconds = Math.floor(audio.currentTime);
    const label = "0:" + String(seconds).padStart(2, "0");
    seek.value = seconds;
    seek.previousElementSibling.textContent = label;
    seek.setAttribute("aria-valuetext", label);
    seek.style.setProperty("--fill", audio.currentTime / seek.max * 100 + "%");
  }

  function updateVolume() {
    const silent = audio.muted || audio.volume === 0;
    volume.value = silent ? 0 : Math.round(audio.volume * 100);
    volume.style.setProperty("--fill", volume.value + "%");
    mute.title = silent ? "Unmute music" : "Mute music";
    mute.setAttribute("aria-label", mute.title);
    const icon = find(".music-mute path");
    icon.setAttribute("d", "M2 6h3l5-4v12l-5-4H2Z" + (silent ? "M11 6l1-1 4 5-1 1zm0 4 4-5 1 1-4 5z" : ""));
  }

  function showQueue(show) {
    queue.setAttribute("aria-expanded", show);
    tracks.hidden = !show;
    find(".music-cover").hidden = show;
  }

  queue.addEventListener("click", () => showQueue(tracks.hidden));
  find("#music-tracks button").addEventListener("click", () => {
    showQueue(false);
    queue.focus();
    audio.currentTime = 0;
    play();
  });
  loop.addEventListener("click", () => {
    audio.loop = !audio.loop;
    loop.setAttribute("aria-pressed", audio.loop);
  });
  toggle.addEventListener("click", () => audio.paused ? play() : audio.pause());
  find(".music-stop").addEventListener("click", () => {
    audio.pause();
    audio.currentTime = 0;
    progress();
  });
  find(".music-restart").addEventListener("click", () => {
    audio.currentTime = 0;
    play();
  });
  find(".music-skip").addEventListener("click", () => {
    audio.currentTime = Math.min(audio.currentTime + 10, Number(seek.max));
    progress();
  });
  seek.addEventListener("input", () => {
    audio.currentTime = seek.valueAsNumber;
    progress();
  });
  audio.addEventListener("timeupdate", progress);
  volume.addEventListener("input", () => {
    audio.volume = volume.valueAsNumber / 100;
    audio.muted = false;
  });
  mute.addEventListener("click", () => {
    if (!audio.volume) audio.volume = 0.65;
    else audio.muted = !audio.muted;
  });
  audio.addEventListener("volumechange", updateVolume);
  audio.volume = volume.valueAsNumber / 100;
  // Some mobile browsers reserve volume changes for hardware controls.
  volume.hidden = audio.volume !== volume.valueAsNumber / 100;
  updateVolume();
  progress();
})();

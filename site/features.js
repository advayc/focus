function duration(minutes) {
  if (minutes < 60) return minutes + "m";
  return Math.floor(minutes / 60) + "h" + (minutes % 60 ? " " + minutes % 60 + "m" : "");
}

function setupPlanner() {
  const controls = document.querySelector(".lengths");
  const inputs = controls.querySelectorAll("input");
  const [work, rest, long, rounds] = inputs;
  const schedule = document.querySelector(".schedule");
  function update() {
    for (const input of inputs) {
      const label = input.value + (input === rounds ? "" : " min");
      input.labels[0].querySelector("span").textContent = label;
      input.setAttribute("aria-valuetext", label);
      const ratio = (input.valueAsNumber - input.min) / (input.max - input.min);
      input.style.setProperty("--fill", ratio * 100 + "%");
    }
    const count = rounds.valueAsNumber;
    const focus = work.valueAsNumber * count;
    const breaks = rest.valueAsNumber * (count - 1) + long.valueAsNumber;
    const total = focus + breaks;
    const arcs = [];
    let angle = 0;
    function segment(minutes, color) {
      const end = angle + minutes / total * 360;
      const gap = Math.min(1.1, (end - angle) / 4);
      arcs.push("var(--" + color + ") " + angle + "deg " + (end - gap) + "deg",
        "transparent " + (end - gap) + "deg " + end + "deg");
      angle = end;
    }
    for (let i = 1; i <= count; i++) {
      segment(work.valueAsNumber, "blue");
      if (i === count) segment(long.valueAsNumber, "orange");
      else segment(rest.valueAsNumber, "green");
    }
    schedule.querySelector(".ring").style.background = "conic-gradient(" + arcs.join(",") + ")";
    schedule.querySelector("strong").textContent = duration(total);
    const [workLabel, breakLabel] = schedule.querySelectorAll("span");
    workLabel.textContent = duration(focus) + " focus";
    breakLabel.textContent = duration(breaks) + " breaks";
  }
  controls.addEventListener("input", update);
  controls.hidden = false;
  update();
}

function setupBlocklist() {
  const list = document.querySelector(".blocklist");
  function update() {
    const blocked = list.querySelectorAll(":checked").length;
    const allowed = list.querySelectorAll("input").length - blocked;
    list.querySelector("output").textContent = blocked + " blocked · " + allowed + " allowed";
  }
  list.addEventListener("change", update);
  list.hidden = false;
  update();
}

function setupHistory() {
  const chart = document.querySelector(".history-chart");
  const filters = document.querySelector(".filters");
  const groups = [...filters.querySelectorAll("button")];
  const days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"];
  // Example minutes by day. The chart scale stays fixed when filtering.
  const series = [
    [65, 100, 45, 95, 90, 30, 35],
    [30, 35, 55, 70, 20, 35, 0],
    [25, 20, 0, 20, 35, 25, 15],
  ];
  let selectedGroup = 0;
  let selectedDay = null;
  groups.slice(1).forEach(group => {
    group.style.setProperty("--tint", "var(--" + group.textContent.toLowerCase() + ")");
  });
  const columns = days.map((day, i) => {
    const column = document.createElement("button");
    column.dataset.day = day;
    for (const group of groups.slice(1)) {
      const bar = document.createElement("span");
      bar.style.setProperty("--tint", group.style.getPropertyValue("--tint"));
      column.append(bar);
    }
    column.addEventListener("click", () => {
      selectedDay = selectedDay === i ? null : i;
      render();
    });
    chart.querySelector(".bars").append(column);
    return column;
  });

  function render() {
    const totals = columns.map((column, day) => {
      let total = 0;
      series.forEach((values, i) => {
        const minutes = selectedGroup === 0 || selectedGroup === i + 1 ? values[day] : 0;
        column.children[i].style.height = minutes / 2 + "%";
        total += minutes;
      });
      column.setAttribute("aria-label", days[day] + ", " + duration(total));
      column.setAttribute("aria-pressed", selectedDay === day);
      return total;
    });
    groups.forEach((button, i) => button.setAttribute("aria-pressed", i === selectedGroup));
    chart.querySelector("output").textContent = selectedDay === null
      ? duration(totals.reduce((a, b) => a + b)) + " total"
      : days[selectedDay] + " · " + duration(totals[selectedDay]);
  }
  groups.forEach((button, i) => button.addEventListener("click", () => {
    selectedGroup = i;
    selectedDay = null;
    render();
  }));
  filters.hidden = chart.hidden = false;
  render();
}

function setupSoundtrack() {
  const section = document.querySelector("#sound");
  const sample = section.querySelector(".sample");
  const audio = sample.querySelector("audio");
  const film = document.querySelector("#demo video");
  const play = sample.querySelector("button");
  const seek = sample.querySelector("input");
  const time = sample.querySelector("span");
  audio.src = film.querySelector("source").src;

  // Relative amplitudes from the 45-second walkthrough.
  const heights = [5, 5, 28, 23, 20, 18, 23, 26, 28, 29, 28, 21, 23, 23, 24, 22, 26, 30, 30, 28, 29, 30, 27, 26, 29, 26, 29, 23, 30, 25, 34, 26, 36, 32, 11, 22, 31, 29, 20, 10, 20, 29, 36, 37, 33, 34, 43, 46, 33, 35, 39, 37, 23, 33, 35, 35, 30, 33, 34, 33, 30, 33, 31, 9];
  const waveform = sample.querySelector(".waveform svg");
  let played = 0;
  const bars = heights.map((height, i) => {
    const bar = document.createElementNS("http://www.w3.org/2000/svg", "rect");
    bar.setAttribute("x", i * 4);
    bar.setAttribute("y", 24 - height / 2);
    bar.setAttribute("height", height);
    bar.setAttribute("width", 2.5);
    bar.setAttribute("rx", 1.25);
    waveform.append(bar);
    return bar;
  });
  function update() {
    const position = Math.floor(audio.currentTime);
    seek.value = position;
    seek.setAttribute("aria-valuetext", position + " seconds");
    time.textContent = "0:" + String(seek.max - position).padStart(2, "0");
    const progress = Math.max(0, Math.min(1, audio.currentTime / seek.max));
    const filled = Math.ceil(progress * bars.length);
    while (played < filled) bars[played++].setAttribute("fill", "var(--blue)");
    while (played > filled) bars[--played].removeAttribute("fill");
  }
  function playback() {
    if (!audio.paused) film.pause();
    section.classList.toggle("playing", !audio.paused);
    play.setAttribute("aria-label", (audio.paused ? "Play" : "Pause") + " the demo soundtrack");
    play.querySelector("path").setAttribute("d", audio.paused ? "M6 3v18l15-9Z" : "M5 3h5v18H5zM14 3h5v18h-5z");
  }
  play.addEventListener("click", () => {
    if (!audio.paused) return audio.pause();
    audio.play().catch(error => {
      if (error.name !== "AbortError") section.querySelector("small").textContent = "Audio unavailable. Try the video above.";
    });
  });
  seek.addEventListener("input", () => {
    audio.currentTime = seek.valueAsNumber;
    update();
  });
  film.addEventListener("play", () => audio.pause());
  audio.addEventListener("play", playback);
  audio.addEventListener("pause", playback);
  audio.addEventListener("timeupdate", update);
  audio.addEventListener("ended", () => { audio.currentTime = 0; });
  update();
  sample.hidden = false;
}

setupPlanner();
setupBlocklist();
setupHistory();
setupSoundtrack();

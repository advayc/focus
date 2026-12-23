(() => {
  const planner = document.querySelector("#planner");
  const find = selector => planner.querySelector(selector);
  const all = selector => planner.querySelectorAll(selector);
  const views = all(".views button");
  const [block, pomodoro] = all(".segmented button");
  const plan = find(".plan fieldset");
  const group = find(".group select");
  const dial = find(".dial");
  const start = find("#start-timer");
  const next = find("#next-phase");
  const reset = find("#reset-timer");
  const work = find("#work-minutes");
  const rest = find("#break-minutes");
  const long = find("#long-minutes");
  const rounds = find("#work-rounds");
  const length = find("#block-minutes");
  const size = find("#size");
  const music = find("#show-music");
  const compact = find("#compact");
  let blockMinutes = 35;
  let cycle = false;
  let phases;
  let index = 0;
  let remaining;
  let deadline;
  let interval;

  function show(button) {
    for (const view of views) {
      view.setAttribute("aria-pressed", view === button);
      find("#" + view.getAttribute("aria-controls")).hidden = view !== button;
    }
    find(".tools").hidden = button !== views[0];
    if (button !== views[0]) find("audio").pause();
  }

  for (const view of views) view.addEventListener("click", () => show(view));
  for (const trigger of all("[data-sheet]")) {
    trigger.addEventListener("click", () => find("#" + trigger.dataset.sheet).showModal());
  }
  for (const button of all(".done")) {
    button.addEventListener("click", () => button.closest("dialog").close());
  }

  function layout() {
    dial.style.setProperty("--scale", size.valueAsNumber / 100);
    size.labels[0].querySelector("span").textContent = size.value + "%";
    const small = compact.getAttribute("aria-pressed") === "true";
    find(".dashboard").classList.toggle("compact", small);
    find(".music").hidden = small || !music.checked;
    if (find(".music").hidden) find("audio").pause();
  }
  compact.addEventListener("click", () => {
    compact.setAttribute("aria-pressed", compact.getAttribute("aria-pressed") !== "true");
    layout();
  });
  find("#layout").addEventListener("input", layout);
  find("#restore").addEventListener("click", () => {
    compact.setAttribute("aria-pressed", "false");
    size.value = 100;
    music.checked = true;
    layout();
  });

  function duration(minutes) {
    if (minutes < 60) return minutes + "m";
    return Math.floor(minutes / 60) + "h" + (minutes % 60 ? " " + minutes % 60 + "m" : "");
  }

  function updateClock() {
    const digits = find(".digits");
    const seconds = Math.ceil(remaining / 1000);
    const fields = [Math.floor(seconds / 60) % 60, seconds % 60];
    if (seconds >= 3600) fields.unshift(Math.floor(seconds / 3600));
    digits.classList.toggle("hours", fields.length === 3);
    digits.textContent = fields.map(value => String(value).padStart(2, "0")).join(":");
    dial.style.setProperty("--remaining", 100 * remaining / phases[index].ms + "%");
  }

  function prepare() {
    const phase = phases[index];
    remaining = phase.ms;
    find(".clock").style.setProperty("--accent", "var(--" + phase.color + ")");
    const round = Math.floor(index / 2) + 1;
    const label = find(".phase");
    label.hidden = !cycle;
    label.textContent = reset.hidden ? rounds.value + " rounds per set" :
      phase.title + " · Round " + round + " of " + rounds.value;
    for (const choice of all(".phases button")) {
      choice.setAttribute("aria-pressed", choice.textContent === phase.title);
    }
    start.textContent = "Start " + phase.title;
    next.textContent = phase.isBreak ? "Skip Break" : cycle ? "Finish round" : "Finish block";
    next.hidden = true;
    find(".simulation").hidden = true;
    find(".shield").close();
    for (const button of all(".extend")) button.hidden = true;
    updateClock();
  }

  function phase(title, minutes, color) {
    return { title, ms: minutes * 60000, color, isBreak: title === "Long Break" || title === "Short Break" };
  }

  function updatePlan() {
    for (const input of plan.querySelectorAll("input")) {
      const value = input === rounds ? input.value : duration(input.valueAsNumber);
      input.labels[0].querySelector("span").textContent = value;
      input.setAttribute("aria-valuetext", value);
      const fraction = (input.valueAsNumber - input.min) / (input.max - input.min);
      input.style.setProperty("--fill", fraction * 100 + "%");
    }
    const count = rounds.valueAsNumber;
    const focusMinutes = work.valueAsNumber * count;
    const breakMinutes = rest.valueAsNumber * (count - 1) + long.valueAsNumber;
    const schedule = [];
    for (let i = 1; i <= count; i++) {
      schedule.push(phase("Focus", work.valueAsNumber, "blue"));
      schedule.push(i === count ? phase("Long Break", long.valueAsNumber, "indigo")
        : phase("Short Break", rest.valueAsNumber, "teal"));
    }
    find(".work-time").textContent = duration(focusMinutes) + " focus";
    find(".break-time").textContent = duration(breakMinutes) + " breaks";
    find(".total-time").textContent = duration(focusMinutes + breakMinutes) + " total";
    find(".timeline").replaceChildren(...schedule.map(item => {
      const span = document.createElement("span");
      span.style.flexGrow = item.ms / 60000;
      return span;
    }));
    phases = cycle ? schedule : [phase("Block", blockMinutes, "blue")];
    index = 0;
    prepare();
  }

  // Same piecewise slider as BlockStartControls in FocusMode.swift.
  const stops = [[0, 5], [120, 60], [850, 600], [1000, 1440]];
  function convert(value, from) {
    const right = stops.findIndex((point, i) => i > 0 && point[from] >= value);
    const a = stops[right - 1];
    const b = stops[right];
    const ratio = (value - a[from]) / (b[from] - a[from]);
    return a[1 - from] + ratio * (b[1 - from] - a[1 - from]);
  }
  function setLength(minutes) {
    blockMinutes = Math.max(5, Math.min(1440, minutes));
    length.value = Math.round(convert(blockMinutes, 1));
    length.setAttribute("aria-valuetext", duration(blockMinutes));
    length.style.setProperty("--fill", length.value / 10 + "%");
    find(".block-controls output").textContent = duration(blockMinutes);
    updatePlan();
  }
  length.addEventListener("input", () => {
    const value = convert(length.valueAsNumber, 0);
    setLength(value > 600 ? Math.round(value / 15) * 15 : Math.round(value));
  });
  length.addEventListener("keydown", event => {
    if (!["ArrowRight", "ArrowLeft", "ArrowUp", "ArrowDown"].includes(event.key)) return;
    event.preventDefault();
    setLength(blockMinutes + (["ArrowRight", "ArrowUp"].includes(event.key) ? 1 : -1));
  });
  all(".stepper button").forEach((button, i) => {
    button.addEventListener("click", () => setLength(blockMinutes + (i ? -1 : 1)));
  });

  function setMode(isCycle) {
    cycle = isCycle;
    block.setAttribute("aria-pressed", !cycle);
    pomodoro.setAttribute("aria-pressed", cycle);
    find(".phases").hidden = !cycle;
    find(".block-controls").hidden = cycle;
    updatePlan();
  }
  block.addEventListener("click", () => setMode(false));
  pomodoro.addEventListener("click", () => setMode(true));
  plan.addEventListener("input", updatePlan);
  find("#apply-plan").addEventListener("click", () => {
    setMode(true);
    show(views[0]);
    find("#settings").close();
    start.focus();
  });
  for (const choice of all(".phases button")) {
    choice.addEventListener("click", () => {
      updatePlan();
      if (choice.textContent !== "Focus") {
        phases = [phases.find(item => item.title === choice.textContent)];
        prepare();
      }
    });
  }

  function setActive(active) {
    plan.disabled = block.disabled = pomodoro.disabled = group.disabled = active;
    find("#apply-plan").disabled = active;
    find(".block-controls").hidden = cycle || active;
    find(".phases").hidden = !cycle || active;
    reset.hidden = !active;
  }

  function stopClock() {
    clearInterval(interval);
    deadline = null;
  }

  function end() {
    stopClock();
    setActive(false);
    updatePlan();
  }

  function advance(showResults = false) {
    stopClock();
    const focused = !phases[index].isBreak;
    if (focused) {
      document.dispatchEvent(new CustomEvent("focus-complete", {
        detail: { group: group.value, minutes: phases[index].ms / 60000 },
      }));
    }
    index++;
    if (index === phases.length) {
      const completed = focused || phases.length > 1;
      end();
      if (showResults && completed) {
        show(views[1]);
        views[1].focus({ preventScroll: true });
      }
      return;
    }
    prepare();
    if (focused) run(); // Breaks start automatically, new rounds wait.
  }

  function tick() {
    remaining = Math.max(0, deadline - Date.now());
    if (!remaining) advance();
    else updateClock();
  }

  function run() {
    setActive(true);
    const focus = !phases[index].isBreak;
    if (next.hidden) {
      find(".simulation").hidden = !focus;
      for (const button of all(".extend")) button.hidden = !focus;
      find(".phase").textContent = phases.length === 1 ? phases[index].title :
        phases[index].title + " · Round " + (Math.floor(index / 2) + 1) + " of " + rounds.value;
    }
    next.hidden = false;
    start.textContent = "Pause";
    deadline = Date.now() + remaining;
    interval = setInterval(tick, 1000);
  }

  for (const button of all(".extend")) {
    button.addEventListener("click", () => {
      const extra = Number(button.dataset.add) * 60000;
      phases[index].ms += extra;
      remaining += extra;
      if (deadline) deadline += extra;
      updateClock();
    });
  }
  start.addEventListener("click", () => {
    if (!deadline) return run();
    remaining = deadline - Date.now();
    if (remaining <= 0) return advance();
    stopClock();
    start.textContent = "Resume";
    updateClock();
  });
  next.addEventListener("click", () => advance(true));
  reset.addEventListener("click", end);
  function updateGroup() {
    find(".group").style.setProperty("--group", ["#ff315d", "#bf8aff", "#44d8b1"][group.selectedIndex]);
  }
  group.addEventListener("change", updateGroup);
  updateGroup();
  setLength(blockMinutes);
  planner.hidden = false;
  document.querySelectorAll('a[href="#planner"]').forEach(link => { link.hidden = false; });
})();

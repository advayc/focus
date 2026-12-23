(() => {
  const planner = document.querySelector("#planner");
  const find = selector => planner.querySelector(selector);
  const views = planner.querySelectorAll(".views button");
  const [block, pomodoro] = planner.querySelectorAll(".segmented button");
  const plan = find(".plan fieldset");
  const heading = find(".plan h2");
  const simulation = find(".simulation");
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
  let cycle = true;
  let phases = [];
  let index = 0;
  let remaining;
  let deadline;
  let interval;

  function show(button) {
    for (const view of views) {
      view.setAttribute("aria-pressed", view === button);
      find("#" + view.getAttribute("aria-controls")).hidden = view !== button;
    }
  }

  for (const view of views) view.addEventListener("click", () => show(view));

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
    dial.style.setProperty("--accent", "var(--" + phase.color + ")");
    const round = Math.floor(index / 2) + 1;
    find(".phase").textContent = phase.title + (cycle ? " · " + round + "/" + rounds.value : "");
    start.textContent = "Start " + phase.title;
    next.textContent = index % 2 ? "Finish break" : cycle ? "Finish round" : "Finish block";
    next.hidden = true;
    if (index) {
      heading.textContent = index % 2 ? phase.title : "Ready for the next round?";
      simulation.querySelector("p").hidden = false;
      simulation.querySelector("p").textContent = index % 2
        ? "Your completed round is in Statistics. Finish the break to move on."
        : "Start the next focus round when you’re ready.";
      find(".targets").hidden = find(".shield").hidden = true;
    }
    updateClock();
  }

  function updatePlan() {
    for (const input of plan.querySelectorAll("input")) {
      const value = input === rounds ? input.value : duration(input.valueAsNumber);
      input.labels[0].querySelector("span").textContent = value;
      input.setAttribute("aria-valuetext", value);
      const fraction = (input.valueAsNumber - input.min) / (input.max - input.min);
      input.style.setProperty("--fill", fraction * 100 + "%");
    }

    phases = [];
    function add(title, minutes, color) {
      phases.push({ title, ms: minutes * 60000, color });
    }
    const count = rounds.valueAsNumber;
    const focusMinutes = cycle ? work.valueAsNumber * count : length.valueAsNumber;
    const breakMinutes = cycle ? rest.valueAsNumber * (count - 1) + long.valueAsNumber : 0;

    if (cycle) {
      for (let i = 1; i <= count; i++) {
        add("Focus", work.valueAsNumber, "blue");
        if (i === count) add("Long Break", long.valueAsNumber, "indigo");
        else add("Short Break", rest.valueAsNumber, "teal");
      }
    } else {
      add("Block", focusMinutes, "blue");
    }

    find(".work-time").textContent = duration(focusMinutes) + " focus";
    find(".break-time").textContent = cycle ? duration(breakMinutes) + " breaks" : "No breaks";
    find(".total-time").textContent = duration(focusMinutes + breakMinutes) + " total";
    find(".timeline").replaceChildren(...phases.map(phase => {
      const span = document.createElement("span");
      span.style.flexGrow = phase.ms / 60000;
      return span;
    }));
    prepare();
  }

  function setMode(isCycle) {
    cycle = isCycle;
    block.setAttribute("aria-pressed", !cycle);
    pomodoro.setAttribute("aria-pressed", cycle);
    find(".pomodoro-controls").hidden = !cycle;
    find(".block-controls").hidden = cycle;
    updatePlan();
  }

  function setActive(active) {
    plan.disabled = block.disabled = pomodoro.disabled = group.disabled = active;
    reset.hidden = !active;
    plan.hidden = active;
    simulation.hidden = !active;
    if (!active) heading.textContent = "Plan a session";
  }

  function stopClock() {
    clearInterval(interval);
    deadline = null;
  }

  function end() {
    stopClock();
    index = 0;
    setActive(false);
    prepare();
  }

  function advance(showResults = false) {
    stopClock();
    if (index % 2 === 0) {
      document.dispatchEvent(new CustomEvent("focus-complete", {
        detail: { group: group.value, minutes: phases[index].ms / 60000 },
      }));
    }
    index++;
    if (index === phases.length) {
      end();
      if (showResults) {
        show(views[1]);
        views[1].focus({ preventScroll: true });
      }
      return;
    }
    prepare();
    // Match the Mac defaults. Breaks start automatically, focus rounds wait.
    if (index % 2) run();
  }

  function tick() {
    remaining = Math.max(0, deadline - Date.now());
    if (!remaining) advance();
    else updateClock();
  }

  function run() {
    setActive(true);
    if (index % 2 === 0 && next.hidden) {
      heading.textContent = "Blocking distractions";
      find(".targets").hidden = false;
      document.dispatchEvent(new Event("focus-preview-start"));
    }
    next.hidden = false;
    start.textContent = "Pause";
    deadline = Date.now() + remaining;
    interval = setInterval(tick, 1000);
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
  plan.addEventListener("input", updatePlan);
  block.addEventListener("click", () => setMode(false));
  pomodoro.addEventListener("click", () => setMode(true));
  for (const preset of plan.querySelectorAll("[data-length]")) {
    preset.addEventListener("click", () => {
      length.value = preset.dataset.length;
      updatePlan();
    });
  }

  function updateGroup() {
    find(".group").style.setProperty("--group", ["#ff6961", "#bf8aff", "#44d8b1"][group.selectedIndex]);
  }
  group.addEventListener("change", updateGroup);
  updateGroup();
  updatePlan();
  planner.hidden = false;
  document.querySelectorAll('a[href="#planner"]').forEach(link => { link.hidden = false; });
})();

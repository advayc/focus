(() => {
  const planner = document.querySelector("#planner");
  const work = planner.querySelector("#work-minutes");
  const rest = planner.querySelector("#break-minutes");
  const rounds = planner.querySelector("#work-rounds");
  const timeline = planner.querySelector(".timeline");
  const longBreak = 15;

  function duration(minutes) {
    const hours = Math.floor(minutes / 60);
    const remainder = minutes % 60;
    if (!hours) return `${minutes}m`;
    return remainder ? `${hours}h ${remainder}m` : `${hours}h`;
  }

  function phase(minutes) {
    const segment = document.createElement("span");
    segment.style.flexGrow = minutes;
    return segment;
  }

  function update() {
    for (const input of [work, rest, rounds]) {
      const suffix = input === rounds ? "" : " min";
      input.labels[0].querySelector("span").textContent = input.value + suffix;
      input.setAttribute("aria-valuetext", input.value + suffix);
      const fraction = (input.valueAsNumber - input.min) / (input.max - input.min);
      input.style.setProperty("--fill", `${fraction * 100}%`);
    }

    const count = rounds.valueAsNumber;
    const focusMinutes = work.valueAsNumber * count;
    const breakMinutes = rest.valueAsNumber * (count - 1) + longBreak;
    planner.querySelector(".work-time").textContent = `${duration(focusMinutes)} focus`;
    planner.querySelector(".break-time").textContent = `${duration(breakMinutes)} breaks`;
    planner.querySelector(".total-time").textContent = `${duration(focusMinutes + breakMinutes)} total`;

    const segments = [];
    for (let i = 1; i <= count; i++) {
      segments.push(phase(work.valueAsNumber), phase(i === count ? longBreak : rest.valueAsNumber));
    }
    timeline.replaceChildren(...segments);
  }

  planner.addEventListener("input", update);
  update();
  planner.hidden = false;
  document.querySelector('a[href="#planner"]').hidden = false;
})();

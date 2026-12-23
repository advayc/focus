(() => {
  const panel = document.querySelector("#statistics-panel");
  const colors = { Mathematics: "#ff6961", Design: "#bf8aff", Reading: "#44d8b1" };
  const filters = panel.querySelectorAll(".stats-groups button");
  const week = panel.querySelector(".stats-week");
  const clearDay = panel.querySelector(".stats-title button");
  const list = panel.querySelector("ul");
  const sessions = [
    { day: 0, group: "Mathematics", minutes: 75, time: "9:00 AM" },
    { day: 1, group: "Reading", minutes: 120, time: "2:00 PM" },
    { day: 2, group: "Design", minutes: 90, time: "11:00 AM" },
    { day: 4, group: "Mathematics", minutes: 150, time: "3:00 PM" },
    { day: 5, group: "Reading", minutes: 100, time: "8:30 AM" },
  ];
  let group = null;
  let selected = null;

  function duration(minutes) {
    if (minutes < 60) return minutes + "m";
    return Math.floor(minutes / 60) + "h" + (minutes % 60 ? " " + minutes % 60 + "m" : "");
  }

  function total(blocks) {
    return blocks.reduce((sum, block) => sum + block.minutes, 0);
  }

  const days = Array.from({ length: 7 }, (_, day) => {
    const date = new Date();
    date.setDate(date.getDate() - (6 - day));
    const button = document.createElement("button");
    button.type = "button";
    button.addEventListener("click", () => {
      selected = selected === day ? null : day;
      render();
    });
    week.append(button);
    return {
      button,
      weekday: date.toLocaleDateString("en-US", { weekday: "short" }),
      number: date.getDate(),
      label: date.toLocaleDateString("en-US", { weekday: "short", month: "short", day: "numeric" }),
    };
  });

  function render() {
    const blocks = sessions.filter(block => !group || block.group === group);
    const focused = total(blocks);
    const metrics = [
      duration(focused),
      duration(Math.round(focused / 7)),
      new Set(blocks.map(block => block.day)).size + " / 7",
      blocks.length,
      duration(Math.max(0, ...blocks.map(block => block.minutes))),
    ];
    panel.querySelectorAll("dd").forEach((dd, i) => { dd.textContent = metrics[i]; });
    filters.forEach((button, i) => {
      button.setAttribute("aria-pressed", i ? button.textContent === group : !group);
    });

    days.forEach(({ button, weekday, number, label }, day) => {
      const daily = blocks.filter(block => block.day === day);
      const grouped = Object.keys(colors).map(group => ({
        group, minutes: total(daily.filter(block => block.group === group)),
      })).filter(block => block.minutes);
      const value = duration(total(daily));
      button.setAttribute("aria-label", label + ", " + value);
      button.setAttribute("aria-pressed", selected === day);
      button.innerHTML = `
        <span>${weekday}</span><b>${number}</b>
        <span class="stats-duration">${daily.length ? value : "–"}</span>
        <span class="stats-bars">${grouped.map(block => `
          <span style="--tint:${colors[block.group]}; --length:${block.minutes}">
            <span>${block.group}</span><span>${duration(block.minutes)}</span>
          </span>`).join("")}</span>`;
    });

    const visible = blocks.filter(block => selected === null || block.day === selected).reverse();
    clearDay.hidden = selected === null;
    const period = selected === null ? "Last 7 days" : days[selected].label;
    panel.querySelector(".stats-detail .stats-caption").textContent = period + " · " + duration(total(visible));
    list.innerHTML = visible.map(block => `
      <li style="--tint:${colors[block.group]}">
        <strong>${block.group}</strong><span>${duration(block.minutes)}</span>
        <span class="stats-caption">${days[block.day].label} · ${block.time}</span>
      </li>`).join("") || "<li>No sessions</li>";
    list.scrollTop = 0;
  }

  filters.forEach((button, i) => {
    const name = button.textContent;
    if (i) button.style.setProperty("--tint", colors[name]);
    button.addEventListener("click", () => {
      group = i && name !== group ? name : null;
      selected = null;
      render();
    });
  });
  clearDay.addEventListener("click", () => {
    days[selected].button.focus();
    selected = null;
    render();
  });
  document.addEventListener("focus-complete", event => {
    const { group: name, minutes } = event.detail;
    if (!Object.hasOwn(colors, name) || !Number.isFinite(minutes) || minutes <= 0) return;
    const time = new Date().toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit" });
    sessions.push({ day: 6, group: name, minutes: Math.round(minutes), time });
    group = null;
    selected = 6;
    render();
  });
  render();
})();

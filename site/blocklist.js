// Sample entries live in the page only. Never fetch or store the domains.
(() => {
  const panel = document.querySelector("#blocklist-panel");
  const edit = document.querySelector(".edit-blocklist");
  const form = panel.querySelector("form");
  const field = form.querySelector("input");
  const websites = panel.querySelector("#websites");
  const apps = panel.querySelector("#apps");

  function add(list, name, checked) {
    const row = document.createElement("label");
    const checkbox = document.createElement("input");
    checkbox.type = "checkbox";
    checkbox.checked = checked;
    checkbox.value = name;
    row.append(checkbox, name);
    list.append(row);
  }

  const targets = document.querySelector(".targets");
  const prompt = document.querySelector(".simulation p");
  const shield = document.querySelector(".shield");
  const back = shield.querySelector("button");
  let lastTarget;

  function showTargets() {
    const choices = panel.querySelectorAll(":checked");
    shield.hidden = true;
    prompt.hidden = targets.hidden = false;
    prompt.textContent = choices.length
      ? "Choose a site or app to preview a block."
      : "Your blocklist is empty. Add a site or app to try blocking it.";
    targets.replaceChildren();
    for (const item of choices) {
      const button = document.createElement("button");
      button.textContent = item.value;
      button.addEventListener("click", () => {
        lastTarget = button;
        targets.hidden = prompt.hidden = true;
        shield.hidden = false;
        shield.querySelector("strong").textContent = item.value + " is blocked";
        shield.querySelector("span").textContent = apps.contains(item)
          ? "Switch to another app to continue."
          : "This site is unavailable during your focus session.";
        back.focus({ preventScroll: true });
      });
      targets.append(button);
    }
  }

  back.addEventListener("click", () => {
    shield.hidden = true;
    prompt.hidden = targets.hidden = false;
    lastTarget.focus({ preventScroll: true });
  });
  document.addEventListener("focus-preview-start", showTargets);

  function update() {
    if (!targets.hidden || !shield.hidden) showTargets();
    const sites = websites.querySelectorAll(":checked").length;
    const count = apps.querySelectorAll(":checked").length;
    edit.textContent = "Blocklist · " + sites + (sites === 1 ? " site" : " sites") +
      " and " + count + (count === 1 ? " app" : " apps") + " ›";
  }

  add(websites, "reddit.com", true);
  add(websites, "youtube.com", true);
  add(websites, "instagram.com", false);
  add(apps, "Messages", true);
  add(apps, "Discord", true);
  add(apps, "Mail", false);
  update();

  panel.addEventListener("change", update);
  field.addEventListener("input", () => field.setCustomValidity(""));
  form.addEventListener("submit", event => {
    event.preventDefault();
    const name = field.value.trim().toLowerCase().replace(/^https?:\/\//, "").split("/")[0];
    if (!/^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/.test(name)) {
      field.setCustomValidity("Enter a domain such as example.com.");
      field.reportValidity();
      return;
    }
    const match = [...websites.querySelectorAll("input")].find(input => input.value === name);
    if (match) match.checked = true;
    else add(websites, name, true);
    field.value = "";
    field.focus();
    update();
  });

  function switchView(id) {
    const view = document.querySelector('[aria-controls="' + id + '"]');
    view.click();
    view.focus();
  }
  edit.addEventListener("click", () => switchView("blocklist-panel"));
  panel.querySelector(".done").addEventListener("click", () => switchView("timer-panel"));
})();

// Keep the preview in memory. Never open or send the entered domains.
(() => {
  const panel = document.querySelector("#blocklist-panel");
  const form = panel.querySelector("form");
  const field = form.querySelector("input");
  const picker = panel.querySelector("#add-app");
  const websites = panel.querySelector("#websites");
  const apps = panel.querySelector("#apps");
  const targets = document.querySelector(".targets");
  const shield = document.querySelector(".shield");

  function add(list, name) {
    const row = document.createElement("div");
    const remove = document.createElement("button");
    remove.textContent = "×";
    remove.setAttribute("aria-label", "Remove " + name);
    row.dataset.name = name;
    row.append(name, remove);
    list.append(row);
    remove.addEventListener("click", () => {
      row.remove();
      update();
      (list === websites ? field : picker).focus();
    });
    update();
  }

  function update() {
    const sites = websites.childElementCount;
    const count = apps.childElementCount;
    panel.querySelector(".edit-blocklist").textContent = sites + (sites === 1 ? " website" : " websites") +
      " · " + count + (count === 1 ? " app" : " apps") + " · Preview only";
    for (const option of picker.options) {
      option.disabled = [...apps.children].some(row => row.dataset.name === option.value);
    }
    targets.replaceChildren();
    document.querySelector(".simulation > span").textContent = count + sites ? "Try opening" : "Your blocklist is empty.";
    for (const row of panel.querySelectorAll("[data-name]")) {
      const button = document.createElement("button");
      button.textContent = row.dataset.name;
      button.addEventListener("click", () => {
        shield.querySelector("strong").textContent = row.dataset.name + " is blocked";
        shield.querySelector("span").textContent = apps.contains(row)
          ? "Switch to another app to continue."
          : "This site is unavailable during your focus session.";
        shield.showModal();
      });
      targets.append(button);
    }
  }

  add(websites, "youtube.com");
  add(websites, "instagram.com");
  add(apps, "Messages");
  picker.addEventListener("change", () => {
    if (picker.value) add(apps, picker.value);
    picker.value = "";
  });
  field.addEventListener("input", () => field.setCustomValidity(""));
  form.addEventListener("submit", event => {
    event.preventDefault();
    const name = field.value.trim().toLowerCase().replace(/^https?:\/\//, "").split("/")[0];
    if (!/^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/.test(name)) {
      field.setCustomValidity("Enter a domain such as example.com.");
      field.reportValidity();
      return;
    }
    if (![...websites.children].some(row => row.dataset.name === name)) add(websites, name);
    field.value = "";
    field.focus();
  });
})();

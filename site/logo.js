(() => {
  const icon = document.querySelector("header .brand img");
  if (!icon) return;

  // Keep the PNG in the layout and layer a miniature text version over it.
  const mark = document.createElement("span");
  mark.className = "brand-mark is-starting";
  mark.setAttribute("aria-hidden", "true");
  const art = document.createElement("span");
  art.textContent = [
    "     ^",
    "   /###\\",
    "  /#   #\\",
    " /%     %\\",
    "|## @ @ ##|",
    "|##  ^  ##|",
    " \\##|||##/",
    "  '-/#\\-'",
    "    /_\\",
  ].join("\n");
  icon.replaceWith(mark);
  mark.append(icon, art);
  setTimeout(() => mark.classList.remove("is-starting"), 400);
})();

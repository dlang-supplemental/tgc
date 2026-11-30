(function () {
  "use strict";

  var STORAGE_KEY = "tgc-bench-theme";
  var root = document.documentElement;
  var button = document.getElementById("theme-toggle");
  var media = window.matchMedia("(prefers-color-scheme: dark)");

  function systemTheme() {
    return media.matches ? "dark" : "light";
  }

  function currentTheme() {
    var override = root.getAttribute("data-theme");
    if (override === "light" || override === "dark") return override;
    return systemTheme();
  }

  function syncToggle() {
    if (!button) return;
    var dark = currentTheme() === "dark";
    button.setAttribute("aria-pressed", dark ? "true" : "false");
    button.setAttribute("aria-label", dark ? "Switch to light theme" : "Switch to dark theme");
    button.setAttribute("title", dark ? "Switch to light theme" : "Switch to dark theme");
  }

  function setOverride(theme) {
    root.setAttribute("data-theme", theme);
    try { localStorage.setItem(STORAGE_KEY, theme); } catch (e) {}
    syncToggle();
  }

  function followSystem() {
    try { localStorage.removeItem(STORAGE_KEY); } catch (e) {}
    root.removeAttribute("data-theme");
    syncToggle();
  }

  if (button) {
    button.addEventListener("click", function () {
      setOverride(currentTheme() === "dark" ? "light" : "dark");
    });
  }

  if (typeof media.addEventListener === "function") {
    media.addEventListener("change", followSystem);
  } else if (typeof media.addListener === "function") {
    media.addListener(followSystem);
  }

  syncToggle();
})();

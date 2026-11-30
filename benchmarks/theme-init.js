(function () {
  try {
    var saved = localStorage.getItem("tgc-bench-theme");
    if (saved === "light" || saved === "dark") {
      document.documentElement.setAttribute("data-theme", saved);
    }
  } catch (e) {}
})();

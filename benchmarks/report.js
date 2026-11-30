(function () {
  "use strict";

  var dataEl = document.getElementById("tgc-report-data");
  if (!dataEl) return;
  var data;
  try {
    data = JSON.parse(dataEl.textContent);
  } catch (err) {
    return;
  }

  var state = {
    compareOn: false,
    compareVersion: null,
    scale: "item"
  };

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c];
    });
  }

  function fmtNum(value, unit) {
    if (value == null || value === "") return "—";
    var x = Number(value);
    if (!isFinite(x)) return "—";
    if (unit === "ms") {
      if (Math.abs(x) >= 100) return x.toFixed(0) + " ms";
      if (Math.abs(x) >= 10) return x.toFixed(1) + " ms";
      return x.toFixed(2) + " ms";
    }
    if (unit === "allocs_per_sec") {
      if (Math.abs(x) >= 1000000) return (x / 1000000).toFixed(2) + " M/s";
      if (Math.abs(x) >= 1000) return (x / 1000).toFixed(1) + " k/s";
      return x.toFixed(0) + "/s";
    }
    return String(x);
  }

  function ratioText(tgc, cons, higher, kind) {
    if (tgc == null || cons == null || tgc <= 0 || cons <= 0) return "—";
    var r = higher ? tgc / cons : cons / tgc;
    var better = r >= 1;
    var shown = better ? r : 1 / r;
    var label;
    if (kind === "responsiveness_stall") {
      label = better ? "× less stall" : "× more stall";
    } else {
      label = better ? "× faster" : "× slower";
    }
    return formatTimes(shown) + label;
  }

  function formatTimes(r) {
    if (r >= 100) return r.toFixed(0);
    if (r >= 10) return r.toFixed(1);
    return r.toFixed(2);
  }

  function formatPct(pct) {
    var sign = pct > 0 ? "+" : "";
    if (Math.abs(pct) >= 100) return sign + pct.toFixed(0) + "%";
    return sign + pct.toFixed(1) + "%";
  }

  function deltaParts(current, other, higher) {
    if (current == null || other == null || other === 0 || !isFinite(Number(current)) || !isFinite(Number(other))) {
      return null;
    }
    var cur = Number(current);
    var old = Number(other);
    var pct = ((cur - old) / old) * 100;
    var times, improved;
    if (higher) {
      var r = cur / old;
      improved = r >= 1;
      times = formatTimes(improved ? r : (old / cur)) + (improved ? "× faster" : "× slower");
    } else {
      if (cur <= 0) return null;
      var r2 = old / cur;
      improved = r2 >= 1;
      times = formatTimes(improved ? r2 : (cur / old)) + (improved ? "× faster" : "× slower");
    }
    return { times: times, percent: formatPct(pct), improved: improved };
  }

  function medianOf(side, bench) {
    if (!side || !side[bench] || !side[bench].summary) return null;
    var v = side[bench].summary.median;
    return v == null ? null : Number(v);
  }

  function unitOf(side, bench, fallback) {
    if (side && side[bench] && side[bench].unit) return side[bench].unit;
    return fallback || "";
  }

  function indexPlatforms(platforms) {
    var map = {};
    (platforms || []).forEach(function (p) { map[p.id] = p; });
    return map;
  }

  function otherBundle() {
    if (!state.compareOn || !state.compareVersion) return null;
    var list = data.compare || [];
    for (var i = 0; i < list.length; i++) {
      if (list[i].id === state.compareVersion) return list[i];
    }
    return null;
  }

  function otherPlatform(id) {
    var bundle = otherBundle();
    if (!bundle) return null;
    return indexPlatforms(bundle.platforms)[id] || null;
  }

  function availableCompare() {
    var cur = data.version;
    return (data.compare || []).filter(function (v) { return v.id && v.id !== cur; });
  }

  function versionTuple(name) {
    var out = [];
    String(name || "").replace(/^v/i, "").replace(/-/g, ".").split(".").forEach(function (piece) {
      out.push(/^\d+$/.test(piece) ? [0, Number(piece)] : [1, piece]);
    });
    return out;
  }

  function versionAtLeast(name, min) {
    if (!name || !min) return false;
    var a = versionTuple(name);
    var b = versionTuple(min);
    var n = Math.max(a.length, b.length);
    for (var i = 0; i < n; i++) {
      var av = a[i] || [0, 0];
      var bv = b[i] || [0, 0];
      if (av[0] !== bv[0]) return av[0] > bv[0];
      if (av[1] < bv[1]) return false;
      if (av[1] > bv[1]) return true;
    }
    return true;
  }

  function caveatApplies(caveat, version, bench, collector) {
    if (!caveat) return false;
    var benches = caveat.benchmarks || [];
    if (bench && benches.length && benches.indexOf(bench) < 0) return false;
    var collectors = caveat.collectors || [];
    if (collector && collectors.length && collectors.indexOf(collector) < 0) return false;
    var ids = caveat.applies_to_versions || [];
    if (ids.length) return ids.indexOf(version) >= 0;
    if (caveat.since_version && !versionAtLeast(version, caveat.since_version)) return false;
    if (caveat.until_version && versionAtLeast(version, caveat.until_version)) return false;
    return !!version || (!caveat.since_version && !ids.length);
  }

  function caveatsFor(version, bench, collector) {
    return (data.caveats || []).filter(function (c) {
      return caveatApplies(c, version, bench, collector);
    });
  }

  function caveatPills(caveats) {
    var html = [];
    caveats.forEach(function (c) {
      var badge = c.badge || "Caveat";
      var title = c.title || "";
      html.push("<span class='caveat-pill'>" + esc(badge) + "</span>");
      if (title && title !== badge) {
        html.push("<span class='caveat-pill'>" + esc(title) + "</span>");
      }
    });
    return html.length ? "<span class='caveat-pills'>" + html.join("") + "</span>" : "";
  }

  function deltaBadge(cur, other, higher) {
    var d = deltaParts(cur, other, higher);
    if (!d) return "<span class='muted'>—</span>";
    return "<span class='delta-badge'><span class='times'>" + esc(d.times) +
      "</span><span class='pct'>" + esc(d.percent) + "</span></span>";
  }

  function whoSpan(cls, name, ver) {
    var extra = ver ? "<span class='who-ver'>" + esc(ver) + "</span>" : "";
    return "<span class='who " + cls + "'>" + esc(name) + extra + "</span>";
  }

  function formatTgcVersion(version) {
    var v = String(version || "").trim();
    if (!v) return "";
    if (/^v\d/i.test(v)) return "v" + v.slice(1);
    if (/^\d/.test(v)) return "v" + v;
    return v;
  }

  function barLine(name, cls, value, unit, peak, caveat, version, ratio) {
    var extra = caveat ? " caveat" : "";
    var ratioHtml = "<div class='bar-ratio'>" + (ratio ? esc(ratio) : "") + "</div>";
    if (value == null || !isFinite(value)) {
      return "<div class='bar-line'>" + whoSpan(cls, name, version || "") +
        "<div class='bar-track'><span class='bar missing'></span></div>" +
        "<span class='bar-value muted'>no data</span>" + ratioHtml + "</div>";
    }
    var width = peak > 0 ? Math.max(2, Math.min(100, (value / peak) * 100)) : 2;
    return "<div class='bar-line'>" + whoSpan(cls, name, version || "") +
      "<div class='bar-track'><span class='bar " + cls + extra + "' style='width:" +
      width.toFixed(1) + "%'></span></div>" +
      "<span class='bar-value'>" + esc(fmtNum(value, unit)) + "</span>" +
      ratioHtml + "</div>";
  }

  function sectionPeak(benchName, unit) {
    var peak = 0;
    function consider(side, fallbackUnit) {
      if (!side || !side[benchName]) return;
      var u = side[benchName].unit || fallbackUnit;
      if (u !== unit) return;
      var v = medianOf(side, benchName);
      if (v != null && v > peak) peak = v;
    }
    (data.platforms || []).forEach(function (p) {
      consider(p.tgc, unit);
      consider(p.conservative, unit);
      var other = otherPlatform(p.id);
      if (other) consider(other.tgc, unit);
    });
    return peak || 1;
  }

  function renderBars() {
    (data.benches || []).forEach(function (bench) {
      var name = bench.name;
      var unit = bench.unit || "";
      var higher = !!bench.higher_is_better;
      var host = document.querySelector('.bars[data-bench="' + name + '"]');
      if (!host) return;
      var sectionPeakVal = sectionPeak(name, unit);
      var html = [];
      (data.platforms || []).forEach(function (p) {
        var tgc = medianOf(p.tgc, name);
        var cons = medianOf(p.conservative, name);
        var other = otherPlatform(p.id);
        var cmp = other ? medianOf(other.tgc, name) : null;
        var itemVals = [tgc, cons];
        if (state.compareOn && cmp != null) itemVals.push(cmp);
        itemVals = itemVals.filter(function (v) { return v != null && v > 0; });
        var peak = state.scale === "section" ? sectionPeakVal : (itemVals.length ? Math.max.apply(null, itemVals) : 1);
        var tgcCaveat = caveatsFor(data.version, name, "tgc").length > 0;
        var cmpCaveat = state.compareOn && caveatsFor(state.compareVersion, name, "tgc").length > 0;
        var tgcVer = p.tgc_version || formatTgcVersion(data.tgc_version || data.version) || "";
        var consVer = p.conservative_version || "";
        var tgcRatio = ratioText(tgc, cons, higher, name);
        if (tgcRatio === "—") tgcRatio = "";
        var lines = barLine("tgc", "tgc", tgc, unit, peak, tgcCaveat, tgcVer, tgcRatio);
        if (state.compareOn) {
          var cmpVer = formatTgcVersion(state.compareVersion || "");
          var cmpRatio = ratioText(cmp, cons, higher, name);
          if (cmpRatio === "—") cmpRatio = "";
          lines += barLine("tgc", "cmp", cmp, unit, peak, cmpCaveat, cmpVer, cmpRatio);
        }
        lines += barLine("conservative", "cons", cons, unit, peak, false, consVer, "");
        var pairClass = (tgcCaveat || cmpCaveat) ? "bar-pair caveat" : "bar-pair";
        html.push(
          "<div class='" + pairClass + "'>" +
            "<div class='bar-label'>" + esc(p.label) + "</div>" +
            "<div class='bar-lines'>" + lines + "</div>" +
          "</div>"
        );
      });
      host.innerHTML = html.join("");
    });
  }

  function renderCards() {
    document.querySelectorAll("[data-card-platform]").forEach(function (card) {
      var slot = card.querySelector(".card-compare");
      if (!slot) return;
      if (!state.compareOn) {
        slot.innerHTML = "";
        return;
      }
      var id = card.getAttribute("data-card-platform");
      var plat = null;
      (data.platforms || []).forEach(function (p) { if (p.id === id) plat = p; });
      var other = otherPlatform(id);
      var cons = plat ? medianOf(plat.conservative, "responsiveness_stall") : null;
      var old = other ? medianOf(other.tgc, "responsiveness_stall") : null;
      var cmpVer = formatTgcVersion(state.compareVersion || "");
      var cmpRatio = ratioText(old, cons, false, "responsiveness_stall");
      if (cmpRatio === "—") cmpRatio = "";
      slot.innerHTML = "<div class='card-line'>" +
        whoSpan("cmp", "tgc", cmpVer) +
        "<span class='big cmp'>" + esc(fmtNum(old, "ms")) + "</span>" +
        "<span class='ratio'>" + esc(cmpRatio) + "</span>" +
        "</div>";
    });
  }

  function renderCompareCells() {
    document.querySelectorAll("td.compare-col[data-bench]").forEach(function (td) {
      var name = td.getAttribute("data-bench");
      var id = td.getAttribute("data-platform");
      var higher = td.getAttribute("data-higher") === "1";
      var unit = td.getAttribute("data-unit") || "";
      var plat = null;
      (data.platforms || []).forEach(function (p) { if (p.id === id) plat = p; });
      var cur = plat ? medianOf(plat.tgc, name) : null;
      var other = otherPlatform(id);
      var old = other ? medianOf(other.tgc, name) : null;
      td.innerHTML = "<div>" + esc(fmtNum(old, unit)) + "</div>" + deltaBadge(cur, old, higher);
    });
    document.querySelectorAll(".compare-ver-label").forEach(function (el) {
      el.textContent = state.compareOn && state.compareVersion ? state.compareVersion : "other version";
    });
  }

  function renderAll() {
    document.body.classList.toggle("compare-on", !!(state.compareOn && state.compareVersion));
    renderBars();
    renderCards();
    renderCompareCells();
    renderCaveatChrome();
  }

  function renderCaveatChrome() {
    document.querySelectorAll("section.bench[data-bench]").forEach(function (section) {
      var name = section.getAttribute("data-bench");
      var applied = caveatsFor(data.version, name, "tgc");
      if (state.compareOn) {
        applied = applied.concat(caveatsFor(state.compareVersion, name, "tgc"));
      }
      var seen = {};
      applied = applied.filter(function (c) {
        if (seen[c.id]) return false;
        seen[c.id] = true;
        return true;
      });
      section.classList.toggle("caveat", applied.length > 0);
    });
  }

  function setScale(scale) {
    state.scale = scale;
    var item = document.getElementById("scale-item");
    var section = document.getElementById("scale-section");
    if (item) item.setAttribute("aria-selected", scale === "item" ? "true" : "false");
    if (section) section.setAttribute("aria-selected", scale === "section" ? "true" : "false");
    renderAll();
  }

  var COMPARE_UNAVAILABLE = "No other saved versions are available to compare.";

  function isMuted(el) {
    return !!(el && el.getAttribute("aria-disabled") === "true");
  }

  function setMuted(el, muted) {
    if (!el) return;
    if (muted) el.setAttribute("aria-disabled", "true");
    else el.removeAttribute("aria-disabled");
    if (el.hasAttribute("disabled")) el.removeAttribute("disabled");
  }

  function showCompareStatus() {
    var status = document.getElementById("compare-status");
    if (!status) return;
    status.hidden = false;
    status.textContent = COMPARE_UNAVAILABLE;
    clearTimeout(showCompareStatus._timer);
    showCompareStatus._timer = setTimeout(function () {
      status.textContent = "";
      status.hidden = true;
    }, 4000);
  }

  function syncCompareAvailability() {
    var muted = !availableCompare().length;
    var toggle = document.getElementById("compare-toggle");
    var select = document.getElementById("compare-version");
    var tip = document.getElementById("compare-unavailable-tip");
    setMuted(toggle, muted);
    setMuted(select, muted);
    if (tip) {
      tip.hidden = !muted;
      if (!muted) {
        if (toggle) toggle.removeAttribute("aria-describedby");
        if (select) select.removeAttribute("aria-describedby");
      } else {
        if (toggle) toggle.setAttribute("aria-describedby", "compare-unavailable-tip");
        if (select) select.setAttribute("aria-describedby", "compare-unavailable-tip");
      }
    }
  }

  function setCompare(on, version) {
    var options = availableCompare();
    if (version) state.compareVersion = version;
    if (!state.compareVersion && options.length) state.compareVersion = options[0].id;
    state.compareOn = !!(on && state.compareVersion);
    var toggle = document.getElementById("compare-toggle");
    var select = document.getElementById("compare-version");
    if (toggle) {
      toggle.checked = state.compareOn;
      toggle.setAttribute("aria-checked", state.compareOn ? "true" : "false");
    }
    if (select && state.compareVersion) select.value = state.compareVersion;
    syncCompareAvailability();
    renderAll();
  }

  function mergeFetched(extra) {
    if (!extra) return;
    var incoming = extra.versions || extra.compare || [];
    if (!Array.isArray(incoming) || !incoming.length) return;
    data.compare = data.compare || [];
    var have = {};
    data.compare.forEach(function (v) { have[v.id] = true; });
    incoming.forEach(function (v) {
      if (!v || !v.id || v.id === data.version || have[v.id]) return;
      if (v.platforms && v.platforms.length) {
        data.compare.push(v);
        have[v.id] = true;
      }
    });
  }

  function fillSelect() {
    var select = document.getElementById("compare-version");
    if (!select) return;
    var options = availableCompare();
    var current = state.compareVersion;
    select.innerHTML = "";
    if (!options.length) {
      var opt = document.createElement("option");
      opt.textContent = "No other versions";
      opt.value = "";
      select.appendChild(opt);
      syncCompareAvailability();
      return;
    }
    options.forEach(function (v) {
      var opt = document.createElement("option");
      opt.value = v.id;
      opt.textContent = v.id;
      select.appendChild(opt);
    });
    if (!current || !options.some(function (v) { return v.id === current; })) {
      current = options[0].id;
    }
    select.value = current;
    state.compareVersion = current;
    syncCompareAvailability();
  }

  function bindControls() {
    var item = document.getElementById("scale-item");
    var section = document.getElementById("scale-section");
    var tabs = [item, section].filter(Boolean);
    function onTab(ev) {
      ev.preventDefault();
      setScale(ev.currentTarget.id === "scale-section" ? "section" : "item");
    }
    tabs.forEach(function (tab) {
      tab.addEventListener("click", onTab);
      tab.addEventListener("keydown", function (ev) {
        if (ev.key !== "ArrowRight" && ev.key !== "ArrowLeft") return;
        ev.preventDefault();
        var next = ev.key === "ArrowRight" ? (tab === item ? section : item) : (tab === section ? item : section);
        if (next) {
          next.focus();
          setScale(next.id === "scale-section" ? "section" : "item");
        }
      });
    });

    var toggle = document.getElementById("compare-toggle");
    var select = document.getElementById("compare-version");
    fillSelect();
    syncCompareAvailability();
    function guardMuted(ev) {
      if (!isMuted(ev.currentTarget)) return false;
      ev.preventDefault();
      ev.stopPropagation();
      showCompareStatus();
      return true;
    }
    if (toggle) {
      toggle.addEventListener("click", guardMuted);
      toggle.addEventListener("keydown", function (ev) {
        if (ev.key === " " || ev.key === "Enter") guardMuted(ev);
      });
      toggle.addEventListener("change", function (ev) {
        if (isMuted(toggle)) {
          ev.preventDefault();
          toggle.checked = false;
          toggle.setAttribute("aria-checked", "false");
          return;
        }
        setCompare(toggle.checked, select ? select.value : null);
      });
    }
    if (select) {
      select.addEventListener("mousedown", guardMuted);
      select.addEventListener("keydown", function (ev) {
        if (isMuted(select) && ev.key !== "Tab") {
          ev.preventDefault();
          showCompareStatus();
        }
      });
      select.addEventListener("change", function () {
        if (isMuted(select)) return;
        setCompare(state.compareOn || (toggle && toggle.checked), select.value);
      });
    }
    setScale("item");
  }

  bindControls();

  if (data.dataHref) {
    fetch(data.dataHref, { credentials: "same-origin" })
      .then(function (res) { return res.ok ? res.json() : null; })
      .then(function (extra) {
        mergeFetched(extra);
        fillSelect();
        syncCompareAvailability();
        renderAll();
      })
      .catch(function () { /* file:// or offline: embedded data is enough */ });
  }
})();

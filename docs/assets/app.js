// rite docs: search, theme, menu, copy buttons, "on this page". No libraries.
(function () {
  "use strict";
  var root = window.RITE_ROOT || "";
  var $ = function (s) { return document.querySelector(s); };

  // theme: system -> light -> dark
  var themeBtn = $("#theme-btn");
  function showTheme() {
    if (themeBtn) themeBtn.querySelector("span").textContent = document.documentElement.dataset.theme || "system";
  }
  if (themeBtn) themeBtn.addEventListener("click", function () {
    var order = ["", "light", "dark"], cur = document.documentElement.dataset.theme || "";
    var next = order[(order.indexOf(cur) + 1) % order.length];
    if (next) document.documentElement.dataset.theme = next; else delete document.documentElement.dataset.theme;
    try { if (next) localStorage.setItem("rite-theme", next); else localStorage.removeItem("rite-theme"); } catch (e) {}
    showTheme();
  });
  showTheme();

  // phone menu
  var side = $("#side"), scrim = $("#scrim"), menuBtn = $("#menu-btn");
  function menu(open) {
    side.classList.toggle("open", open);
    scrim.hidden = !open;
    menuBtn.setAttribute("aria-expanded", open ? "true" : "false");
  }
  if (menuBtn) menuBtn.addEventListener("click", function () { menu(!side.classList.contains("open")); });
  if (scrim) scrim.addEventListener("click", function () { menu(false); });

  // copy buttons
  document.querySelectorAll(".copy").forEach(function (b) {
    b.addEventListener("click", function () {
      var code = b.closest(".ex").querySelector(".code").innerText;
      var done = function (text) { b.textContent = text; setTimeout(function () { b.textContent = "Copy"; }, 1400); };
      // file:// pages may refuse the clipboard API: fall back to the old way
      var fallback = function () {
        var t = document.createElement("textarea");
        t.value = code; t.style.position = "fixed"; t.style.opacity = "0";
        document.body.appendChild(t); t.select();
        var copied = false;
        try { copied = document.execCommand("copy"); } catch (e) {}
        t.remove();
        done(copied ? "Copied" : "Press Ctrl+C");
        if (!copied) { var r = document.createRange(); r.selectNodeContents(b.closest(".ex").querySelector(".code")); var sel = getSelection(); sel.removeAllRanges(); sel.addRange(r); }
      };
      if (navigator.clipboard && window.isSecureContext) navigator.clipboard.writeText(code).then(function () { done("Copied"); }, fallback);
      else fallback();
    });
  });

  // "on this page": mark the section being read
  var tocLinks = document.querySelectorAll(".toc a");
  if (tocLinks.length && "IntersectionObserver" in window) {
    var byId = {};
    tocLinks.forEach(function (a) { byId[a.getAttribute("href").slice(1)] = a; });
    var obs = new IntersectionObserver(function (entries) {
      entries.forEach(function (en) {
        if (!en.isIntersecting) return;
        tocLinks.forEach(function (a) { a.classList.remove("on"); });
        var a = byId[en.target.id]; if (a) a.classList.add("on");
      });
    }, { rootMargin: "0px 0px -70% 0px" });
    document.querySelectorAll(".doc h2[id], .doc h3[id]").forEach(function (h) { obs.observe(h); });
  }

  // search
  var box = $("#search"), input = $("#search-input"), list = $("#search-results");
  var index = window.RITE_INDEX || [], sel = 0, shown = [];
  function esc(s) { return s.replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }
  function score(e, terms) {
    var t = e.t.toLowerCase(), s = e.s.toLowerCase(), x = e.x.toLowerCase(), total = 0;
    for (var i = 0; i < terms.length; i++) {
      var q = terms[i], p = 0;
      if (t === q) p = 100; else if (t.indexOf(q) === 0) p = 60; else if (t.indexOf(" " + q) >= 0) p = 45; else if (t.indexOf(q) >= 0) p = 35;
      else if (s.indexOf(q) >= 0) p = 10; else if (x.indexOf(q) >= 0) p = 6;
      if (!p) return 0;
      total += p;
    }
    return total + (e.u.indexOf("#") < 0 ? 3 : 0);
  }
  function render() {
    var terms = input.value.toLowerCase().split(/\s+/).filter(Boolean);
    if (!terms.length) { list.innerHTML = ""; shown = []; return; }
    shown = index.map(function (e) { return { e: e, s: score(e, terms) }; })
      .filter(function (r) { return r.s > 0; }).sort(function (a, b) { return b.s - a.s; }).slice(0, 30);
    sel = 0;
    if (!shown.length) { list.innerHTML = '<li class="none">Nothing found. Try an error code like E142, or a word like "loop".</li>'; return; }
    list.innerHTML = shown.map(function (r, i) {
      return '<li role="option" aria-selected="' + (i === sel) + '"><a href="' + root + r.e.u + '">' + esc(r.e.t) +
        '<span class="rs">' + esc(r.e.s) + "</span>" + (r.e.x ? '<span class="rx">' + esc(r.e.x) + "</span>" : "") + "</a></li>";
    }).join("");
  }
  function move(d) {
    if (!shown.length) return;
    var items = list.children;
    items[sel].setAttribute("aria-selected", "false");
    sel = (sel + d + shown.length) % shown.length;
    items[sel].setAttribute("aria-selected", "true");
    items[sel].scrollIntoView({ block: "nearest" });
  }
  function open() { menu(false); box.hidden = false; input.focus(); input.select(); render(); }
  function close() { box.hidden = true; }
  document.querySelectorAll("[data-search]").forEach(function (b) { b.addEventListener("click", open); });
  input.addEventListener("input", render);
  input.addEventListener("keydown", function (ev) {
    if (ev.key === "ArrowDown") { ev.preventDefault(); move(1); }
    else if (ev.key === "ArrowUp") { ev.preventDefault(); move(-1); }
    else if (ev.key === "Enter" && shown.length) { location.href = root + shown[sel].e.u; close(); }
  });
  box.addEventListener("click", function (ev) { if (ev.target === box) close(); });
  document.addEventListener("keydown", function (ev) {
    var typing = /INPUT|TEXTAREA/.test(document.activeElement.tagName);
    if (ev.key === "Escape") { if (!box.hidden) close(); else menu(false); }
    else if ((ev.key === "/" && !typing) || (ev.key === "k" && (ev.ctrlKey || ev.metaKey))) { ev.preventDefault(); open(); }
  });
})();

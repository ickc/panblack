// para.site's `para` theme: the colour mode, copy buttons on code, the
// folds (menus, the contents), and the sidebar and the bar's menus that a
// directory fills, fetched. Loaded in the head, so the mode and the
// sidebar's remembered state are set before the page is drawn; the rest
// waits for the document.
(function () {
  "use strict";
  var root = document.documentElement;
  var KEY = "para-mode";
  try {
    var saved = localStorage.getItem(KEY);
    if (saved === "light" || saved === "dark") root.dataset.theme = saved;
  } catch (e) {}

  // the sidebar, opened by the reader, is open on the next page of the
  // visit: opened as soon as it is parsed (or, if the parser gave no
  // moment between, when the document is), its link hidden until its list
  // is in place (para.css); without storage it starts closed
  var SIDE = "para-side";
  var sideOpen = false;
  try { sideOpen = sessionStorage.getItem(SIDE) === "open"; } catch (e) {}
  if (sideOpen && window.MutationObserver) {
    root.dataset.side = "open";
    var openSide = function (last) {
      var d = document.querySelector("details.side");
      if (d) d.open = true;
      if (d || last) watch.disconnect();
    };
    var watch = new MutationObserver(function () { openSide(false); });
    watch.observe(root, { childList: true, subtree: true });
    document.addEventListener("DOMContentLoaded", function () { openSide(true); });
  }

  function dark() {
    if (root.dataset.theme) return root.dataset.theme === "dark";
    return matchMedia("(prefers-color-scheme: dark)").matches;
  }

  document.addEventListener("DOMContentLoaded", function () {
    // the mode's toggle: the other mode, remembered
    var toggle = document.querySelector("button.mode");
    if (toggle) {
      var show = function () { toggle.setAttribute("aria-pressed", String(dark())); };
      toggle.hidden = false;
      show();
      toggle.addEventListener("click", function () {
        root.dataset.theme = dark() ? "light" : "dark";
        try { localStorage.setItem(KEY, root.dataset.theme); } catch (e) {}
        show();
      });
      matchMedia("(prefers-color-scheme: dark)").addEventListener("change", show);
    }

    // a copy button on each code block
    document.querySelectorAll("pre > code").forEach(function (code) {
      var pre = code.parentNode;
      var box = document.createElement("div");
      box.className = "code";
      pre.replaceWith(box);
      box.append(pre);
      var button = document.createElement("button");
      button.type = "button";
      button.className = "copy";
      button.textContent = "Copy";
      button.addEventListener("click", function () {
        navigator.clipboard.writeText(code.innerText).then(function () {
          button.textContent = "Copied";
          setTimeout(function () { button.textContent = "Copy"; }, 1500);
        });
      });
      box.append(button);
    });

    // a block that scrolls sideways can be focused, to scroll it by keys
    // (before the tabsets hide their panels)
    document.querySelectorAll("pre, table").forEach(function (e) {
      if (e.scrollWidth > e.clientWidth) e.tabIndex = 0;
    });

    // a tabset: its headings (the first's level) become tabs, each over
    // what follows it, chosen by click or arrow keys
    document.querySelectorAll(".panel-tabset").forEach(function (set, n) {
      var heads = Array.prototype.filter.call(set.children, function (e) { return /^H[1-6]$/.test(e.tagName); });
      heads = heads.filter(function (h) { return h.tagName === heads[0].tagName; });
      if (!heads.length) return;
      var list = document.createElement("div");
      list.setAttribute("role", "tablist");
      var tabs = heads.map(function (h, i) {
        var tab = document.createElement("button"), panel = document.createElement("div");
        tab.type = "button";
        tab.id = "tab-" + n + "-" + i;
        tab.setAttribute("role", "tab");
        tab.textContent = h.textContent;
        panel.id = h.id || tab.id + "-panel";
        panel.setAttribute("role", "tabpanel");
        panel.setAttribute("aria-labelledby", tab.id);
        panel.tabIndex = 0;
        tab.setAttribute("aria-controls", panel.id);
        while (h.nextSibling && h.nextSibling.tagName !== h.tagName) panel.append(h.nextSibling);
        h.replaceWith(panel);
        list.append(tab);
        return tab;
      });
      set.prepend(list);
      var select = function (i) {
        tabs.forEach(function (t, j) {
          t.setAttribute("aria-selected", String(i === j));
          t.tabIndex = i === j ? 0 : -1;
          document.getElementById(t.getAttribute("aria-controls")).hidden = i !== j;
        });
      };
      list.addEventListener("click", function (e) { if (tabs.indexOf(e.target) >= 0) select(tabs.indexOf(e.target)); });
      list.addEventListener("keydown", function (e) {
        var i = tabs.indexOf(document.activeElement), k = tabs.length;
        var to = { ArrowRight: i + 1, ArrowLeft: i - 1 + k, Home: 0, End: k - 1 }[e.key];
        if (to === undefined) return;
        e.preventDefault();
        select(to % k);
        tabs[to % k].focus();
      });
      select(0);
    });

    // on a narrow screen the contents start folded (the sidebar always
    // does)
    if (!matchMedia("(min-width: 64rem)").matches) {
      document.querySelectorAll("details.toc").forEach(function (d) { d.open = false; });
    }

    // the sidebar, and a menu of the bar that a directory fills: a file
    // of its own, the same for every page showing it, fetched now and its
    // list put in place of the fold's link (the fold's last element: the
    // file's first of its kind, its `nav` for the sidebar, its list for a
    // menu); its links made from here, this page's marked current.
    // Without script, or if the fetch fails (a page opened from a file),
    // the link to it stays.
    var bare = function (u) { return u.split(/[?#]/)[0].replace(/\/index\.html$/, "/").replace(/\.html$/, ""); };
    var here = bare(location.href);
    var shown = function () { delete root.dataset.side; };
    document.querySelectorAll("details[data-src]").forEach(function (fold) {
      var src = new URL(fold.dataset.src, location.href);
      var old = fold.lastElementChild;
      if (!window.fetch || !old) return shown();
      fetch(src).then(function (r) {
        if (!r.ok) throw new Error(r.status);
        return r.text();
      }).then(function (text) {
        var list = new DOMParser().parseFromString(text, "text/html").querySelector("main " + old.localName);
        if (!list) return;
        list.querySelectorAll("a[href]").forEach(function (a) {
          var url = new URL(a.getAttribute("href"), src);
          a.href = url.href;
          if (!url.hash && bare(url.href) === here) a.setAttribute("aria-current", "page");
        });
        // the reader on its link keeps the focus, on its page's entry
        var focused = old.contains(document.activeElement);
        var fresh = document.importNode(list, true);
        old.replaceWith(fresh);
        // its maths (a title holding `\(…\)`), by the page's MathJax if any
        var mj = window.MathJax;
        if (mj && mj.startup && mj.startup.promise) {
          mj.startup.promise.then(function () { return mj.typesetPromise([fold]); }).catch(function () {});
        }
        if (focused) {
          var to = fresh.querySelector("[aria-current]") || fresh.querySelector("a");
          if (to) to.focus();
        }
      }).catch(function () {}).then(function () { if (fold.classList.contains("side")) shown(); });
    });

    // the sidebar's state, remembered for the visit
    var side = document.querySelector("details.side");
    if (side) {
      side.addEventListener("toggle", function () {
        try { sessionStorage.setItem(SIDE, side.open ? "open" : "closed"); } catch (e) {}
      });
    }

    // a menu of the bar (and one in it) closes on a click elsewhere and
    // on Escape
    var menus = function () { return document.querySelectorAll(".bar details"); };
    document.addEventListener("click", function (e) {
      menus().forEach(function (d) { if (!d.contains(e.target)) d.open = false; });
    });
    document.addEventListener("keydown", function (e) {
      if (e.key !== "Escape") return;
      var open = Array.prototype.filter.call(menus(), function (d) { return d.open; });
      open.forEach(function (d) { d.open = false; });
      if (open.length) open[0].querySelector("summary").focus();
    });
  });
})();

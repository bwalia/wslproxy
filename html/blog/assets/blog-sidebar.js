/* Blog sidebar behaviour (Blog Sidebar Standard v1). Progressive enhancement:
 * every link already works without JS (ids and links are written at build time).
 *  - archive year expand/collapse (button[aria-expanded][aria-controls])
 *  - "this week / this month" refreshed for today's date from data-weeks / data-months
 *  - TOC smooth scroll (respects prefers-reduced-motion) + URL hash via replaceState
 *  - active TOC section tracking with IntersectionObserver (aria-current="true")
 */
(function () {
  "use strict";

  document.querySelectorAll(".sb-toggle[aria-controls]").forEach(function (btn) {
    btn.addEventListener("click", function () {
      var target = document.getElementById(btn.getAttribute("aria-controls"));
      if (!target) return;
      var open = btn.getAttribute("aria-expanded") === "true";
      btn.setAttribute("aria-expanded", String(!open));
      target.hidden = open;
    });
  });

  // ---- this week / this month (static build may be older than today)
  var MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
  function pad(n) {
    return (n < 10 ? "0" : "") + n;
  }
  function iso(d) {
    return d.getUTCFullYear() + "-" + pad(d.getUTCMonth() + 1) + "-" + pad(d.getUTCDate());
  }
  document.querySelectorAll(".sb-archive[data-weeks]").forEach(function (box) {
    var weeks, months;
    try {
      weeks = JSON.parse(box.getAttribute("data-weeks"));
      months = JSON.parse(box.getAttribute("data-months"));
    } catch (e) {
      return;
    }
    var base = box.getAttribute("data-archive-base") || "";
    var suffix = box.getAttribute("data-index-suffix") || "";
    var now = new Date();
    var day = (now.getUTCDay() + 6) % 7;
    var monday = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() - day));
    var wk = iso(monday);
    var ym = now.getUTCFullYear() + "-" + pad(now.getUTCMonth() + 1);
    var wkLabel = "Week of " + monday.getUTCDate() + " " + MONTHS[monday.getUTCMonth()].slice(0, 3) + " " + monday.getUTCFullYear();
    var moLabel = MONTHS[now.getUTCMonth()] + " " + now.getUTCFullYear();
    swap(box.querySelector(".sb-this-week"), wkLabel, weeks[wk] || 0, base + "week/" + wk + "/" + suffix);
    swap(box.querySelector(".sb-this-month"), moLabel, months[ym] || 0, base + ym.replace("-", "/") + "/" + suffix);
  });
  function swap(el, label, count, url) {
    if (!el) return;
    var node = document.createElement(count > 0 ? "a" : "span");
    node.className = el.className;
    if (count > 0) node.href = url;
    var l = document.createElement("span");
    l.className = "sb-label";
    l.textContent = label;
    var c = document.createElement("span");
    c.className = "sb-count";
    c.textContent = String(count);
    c.setAttribute("aria-label", count + (count === 1 ? " post" : " posts"));
    node.appendChild(l);
    node.appendChild(c);
    el.parentNode.replaceChild(node, el);
  }

  // ---- table of contents
  var links = Array.prototype.slice.call(document.querySelectorAll('.toc-nav a[href^="#"]'));
  if (!links.length) return;

  var reduce = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var headings = [];
  var seen = {};
  links.forEach(function (a) {
    var id = decodeURIComponent(a.getAttribute("href").slice(1));
    var el = document.getElementById(id);
    if (el && !seen[id]) {
      seen[id] = true;
      headings.push(el);
    }
    a.addEventListener("click", function (e) {
      if (!el) return;
      e.preventDefault();
      el.scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "start" });
      if (history.replaceState) history.replaceState(null, "", "#" + id);
      setActive(id);
    });
  });

  function setActive(id) {
    links.forEach(function (a) {
      if (a.getAttribute("href") === "#" + id) a.setAttribute("aria-current", "true");
      else a.removeAttribute("aria-current");
    });
  }

  if (!("IntersectionObserver" in window) || !headings.length) return;
  var visible = {};
  var io = new IntersectionObserver(
    function (entries) {
      entries.forEach(function (en) {
        visible[en.target.id] = en.isIntersecting;
      });
      // First heading in document order inside the reading band wins;
      // otherwise keep the last heading scrolled past.
      for (var i = 0; i < headings.length; i++) {
        if (visible[headings[i].id]) return setActive(headings[i].id);
      }
      var current = null;
      for (var j = 0; j < headings.length; j++) {
        if (headings[j].getBoundingClientRect().top < 120) current = headings[j].id;
      }
      if (current) setActive(current);
    },
    { rootMargin: "-80px 0px -60% 0px", threshold: 0 }
  );
  headings.forEach(function (h) {
    io.observe(h);
  });
})();

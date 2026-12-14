(function () {
  var root = document.documentElement;
  var reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var os = root.getAttribute("data-os") || "other";
  function $(s, el) { return (el || document).querySelector(s); }
  function $$(s, el) { return Array.prototype.slice.call((el || document).querySelectorAll(s)); }
  function clamp(v, a, b) { return v < a ? a : v > b ? b : v; }

  var tabs = $$("[data-os-tab]");
  function selectTab(name, focus) {
    tabs.forEach(function (t) {
      var on = t.getAttribute("data-os-tab") === name;
      t.setAttribute("aria-selected", on ? "true" : "false");
      t.tabIndex = on ? 0 : -1;
      if (on && focus) t.focus();
    });
    $$("[data-os-panel]").forEach(function (p) { p.hidden = p.getAttribute("data-os-panel") !== name; });
  }
  tabs.forEach(function (t, i) {
    t.addEventListener("click", function () {
      var name = t.getAttribute("data-os-tab");
      if (document.startViewTransition && !reduce) document.startViewTransition(function () { selectTab(name); });
      else selectTab(name);
    });
    t.addEventListener("keydown", function (e) {
      var dir = e.key === "ArrowRight" ? 1 : e.key === "ArrowLeft" ? -1 : 0;
      if (!dir) return;
      e.preventDefault();
      selectTab(tabs[(i + dir + tabs.length) % tabs.length].getAttribute("data-os-tab"), true);
    });
  });
  if (os === "windows" || os === "linux") selectTab(os);

  document.addEventListener("click", function (e) {
    var b = e.target.closest("[data-copy]");
    if (!b) return;
    var text = b.getAttribute("data-copy");
    var done = function () {
      b.classList.add("is-copied");
      var label = $("span", b);
      var old = label && label.textContent;
      if (label) label.textContent = "Copied";
      setTimeout(function () { b.classList.remove("is-copied"); if (label) label.textContent = old; }, 1600);
    };
    if (navigator.clipboard) navigator.clipboard.writeText(text).then(done, done); else done();
  });
  var clock = $("[data-clock]");
  function tickClock() {
    var n = new Date();
    clock.textContent = n.toLocaleDateString("en-US", { weekday: "short" }) + " " + n.toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit" });
  }
  tickClock();
  setInterval(tickClock, 20000);

  var frame = $("[data-desk-frame]"), desk = $("[data-desk]");
  var scale = 1;
  function fit() { scale = frame.clientWidth / 1200; desk.style.setProperty("--k", scale); }
  fit();
  if ("ResizeObserver" in window) new ResizeObserver(fit).observe(frame); else window.addEventListener("resize", fit);

  var appNames = { app: "PullYard", github: "Safari", terminal: "Terminal", pizza: "Safari", downloads: "Finder", notes: "TextEdit" };
  var wins = {};
  $$("[data-win]").forEach(function (w) { wins[w.getAttribute("data-win")] = w; });
  var mbApp = $("[data-mb-app]");

  function front(w) {
    $$(".win.is-front").forEach(function (o) { o.classList.remove("is-front"); });
    w.classList.add("is-front");
    mbApp.textContent = appNames[w.getAttribute("data-win")] || "Finder";
  }
  function frontmost() {
    var open = $$(".win.is-open:not(.is-closing)");
    if (open.length) front(open[open.length - 1]); else mbApp.textContent = "Finder";
  }
  function dockFor(name) { return $('.dk[data-open="' + name + '"]'); }

  function openWin(name, from) {
    var w = wins[name];
    if (!w) return;
    var dk = dockFor(name);
    if (dk) {
      dk.classList.remove("is-bounce");
      void dk.offsetWidth;
      if (!w.classList.contains("is-open")) dk.classList.add("is-bounce");
      dk.classList.add("is-running");
    }
    if (w.classList.contains("is-open") && !w.classList.contains("is-closing")) { front(w); return; }
    var src = from || dk;
    if (src) {
      var dr = desk.getBoundingClientRect(), sr = src.getBoundingClientRect();
      var x = (sr.left + sr.width / 2 - dr.left) / scale - parseFloat(w.style.getPropertyValue("--x"));
      var y = (sr.top + sr.height / 2 - dr.top) / scale - parseFloat(w.style.getPropertyValue("--y"));
      w.style.setProperty("--ox", x + "px");
      w.style.setProperty("--oy", y + "px");
    }
    clearTimeout(w._ct);
    w.classList.remove("is-closing", "is-minimising");
    w.classList.add("is-open");
    desk.appendChild(w);
    desk.appendChild($(".dock", desk));
    front(w);
    if (!reduce) {
      w.classList.add("is-opening");
      w.addEventListener("animationend", function h() { w.classList.remove("is-opening"); w.removeEventListener("animationend", h); });
    }
    if (name === "terminal") runTerminal();
  }
  function closeWin(w, keepRunning) {
    var name = w.getAttribute("data-win");
    var finish = function () {
      w.classList.remove("is-open", "is-closing", "is-front");
      frontmost();
    };
    if (!keepRunning) { var dk = dockFor(name); if (dk && name !== "app") dk.classList.remove("is-running"); }
    if (reduce) return finish();
    if (keepRunning) {
      var dk2 = dockFor(name);
      if (dk2) {
        var dr = desk.getBoundingClientRect(), sr = dk2.getBoundingClientRect();
        w.style.setProperty("--ox", ((sr.left + sr.width / 2 - dr.left) / scale - parseFloat(w.style.getPropertyValue("--x"))) + "px");
        w.style.setProperty("--oy", ((sr.top + sr.height / 2 - dr.top) / scale - parseFloat(w.style.getPropertyValue("--y"))) + "px");
      }
    }
    w.classList.add(keepRunning ? "is-minimising" : "is-closing");
    w._ct = setTimeout(function () { w.classList.remove("is-minimising"); finish(); }, keepRunning ? 340 : 180);
  }

  desk.addEventListener("click", function (e) {
    var opener = e.target.closest("[data-open]");
    if (opener) { openWin(opener.getAttribute("data-open"), opener); return; }
    var w = e.target.closest(".win");
    if (!w) return;
    if (e.target.closest("[data-close]")) { closeWin(w, false); return; }
    if (e.target.closest("[data-min]")) { closeWin(w, true); return; }
  });
  desk.addEventListener("pointerdown", function (e) {
    var w = e.target.closest(".win");
    if (w && !w.classList.contains("is-front")) front(w);
    var bar = e.target.closest("[data-drag]");
    if (!bar || e.target.closest("button")) return;
    e.preventDefault();
    var sx = e.clientX, sy = e.clientY;
    var ox = parseFloat(w.style.getPropertyValue("--x")), oy = parseFloat(w.style.getPropertyValue("--y"));
    var ww = parseFloat(w.style.getPropertyValue("--w"));
    bar.setPointerCapture(e.pointerId);
    function move(ev) {
      var nx = clamp(ox + (ev.clientX - sx) / scale, 80 - ww, 1120);
      var ny = clamp(oy + (ev.clientY - sy) / scale, 26, 680);
      w.style.setProperty("--x", nx + "px");
      w.style.setProperty("--y", ny + "px");
    }
    function up() { bar.removeEventListener("pointermove", move); bar.removeEventListener("pointerup", up); bar.removeEventListener("pointercancel", up); }
    bar.addEventListener("pointermove", move);
    bar.addEventListener("pointerup", up);
    bar.addEventListener("pointercancel", up);
  });

  var termRan = false;
  function runTerminal() {
    if (termRan) return;
    termRan = true;
    var el = $("[data-type]"), text = el.getAttribute("data-type"), i = 0;
    var outs = $$("[data-term-out] p");
    function out(k) {
      if (k >= outs.length) return;
      outs[k].classList.add("is-in");
      setTimeout(function () { out(k + 1); }, k === 0 ? 700 : 380);
    }
    if (reduce) { el.textContent = text; el.classList.add("is-done"); outs.forEach(function (p) { p.classList.add("is-in"); }); return; }
    (function type() {
      el.textContent = text.slice(0, ++i);
      if (i < text.length) setTimeout(type, 28 + Math.random() * 40);
      else setTimeout(function () { el.classList.add("is-done"); out(0); }, 350);
    })();
  }

  var STATUS = {
    requested: { row: ["a-eye", "Review", "sky"], bar: ["a-dot", "Review requested", " · you're a reviewer", "sky"] },
    changes: { row: ["a-dot", "Changes", "amber"], bar: ["a-dot", "Changes requested", " · 1 unresolved thread", "amber"] },
    fixing: { row: ["a-agent", "Fixing", "coral"], bar: ["a-agent", "Agent is fixing", " · on fix/search-debounce", "coral"] },
    ready: { row: ["a-ok", "Passing", "green"], bar: ["a-ok", "Ready to merge", " · approved · checks passed · no conflicts", "green"] },
    running: { row: ["a-dot", "Running", "amber"], bar: ["a-dot", "Checks running", " · 4 of 6 done", "amber"] },
    merged: { row: ["a-ok", "Merged", "violet"], bar: ["a-ok", "Merged", " · into main", "violet"] },
    open: { row: ["a-ok", "Open", "green"], bar: ["a-dot", "Opened from GitHub", " · read-only in this demo", "sky"] },
    closed: { row: ["a-x", "Closed", "red"], bar: ["a-x", "Closed", " · not merged", "red"] },
    draft: { row: ["a-dot", "Draft", "grey"], bar: ["a-dot", "Draft", " · not ready for review", "grey"] }
  };
  function miniDiff(file, add, del, lines) {
    return '<div class="diff-file"><span>' + file + '</span><em><i class="a">+' + add + '</i><i class="d">−' + del + "</i></em></div>" + lines.map(function (l) {
      return '<div class="dl' + (l[0] ? " " + l[0] : "") + '"><i>' + l[1] + "</i><i>" + l[2] + "</i><code>" + l[3] + "</code></div>";
    }).join("");
  }
  var prs = [
    { title: "Debounce search queries", num: 482, repo: "harbor-api", author: "maya", av: "av1", base: "main", head: "fix/search-debounce", add: 4, del: 1, when: "2 hr ago", labels: ["performance", "frontend"], status: "changes", comments: 4, commits: 3, checks: 6, files: 1, demo: true },
    { title: "Pin file headers in long diffs", num: 479, repo: "pullyard", author: "lee", av: "av3", base: "main", head: "diff/pinned-headers", add: 38, del: 6, when: "5 hr ago", labels: ["diff"], status: "ready", comments: 2, commits: 5, checks: 6, files: 3,
      diffHTML: miniDiff("Sources/PullYard/Diff/DiffView.swift", 38, 6, [["hunk", "", "", "@@ -120,6 +120,14 @@ struct DiffView: View {"], ["", 120, 120, "    LazyVStack(pinnedViews: [.sectionHeaders]) {"], ["del", 121, "", "      ForEach(files) { FileRows($0) }"], ["add", "", 121, "      ForEach(files) { file in"], ["add", "", 122, "        Section(header: FileHeader(file)) {"], ["add", "", 123, "          FileRows(file)"], ["add", "", 124, "        }"], ["add", "", 125, "      }"], ["", 122, 126, "    }"]]) },
    { title: "Retry failed page loads", num: 476, repo: "web-console", author: "sam", av: "av4", base: "main", head: "fix/retry-pages", add: 21, del: 3, when: "1 day ago", labels: ["bug"], status: "running", comments: 1, commits: 2, checks: 6, files: 2,
      diffHTML: miniDiff("src/lib/pages.ts", 21, 3, [["hunk", "", "", "@@ -40,7 +40,12 @@ export async function loadPage(id) {"], ["", 40, 40, "  const res = await fetch(url(id))"], ["del", 41, "", "  if (!res.ok) throw new PageError(res.status)"], ["add", "", 41, "  if (!res.ok && attempt < 3) {"], ["add", "", 42, "    await sleep(backoff(attempt))"], ["add", "", 43, "    return loadPage(id, attempt + 1)"], ["add", "", 44, "  }"], ["", 42, 45, "  return res.json()"]]) }
  ];
  var fixBtn = $("[data-fix]"), mergeBtn = $("[data-merge]"), agent = $("[data-agent]"), log = $("[data-agent-log]");
  var listEl = $("[data-list]");
  var state = { pr: 0, fixed: false, merged: false, running: false };

  function rowHTML(p) {
    var s = STATUS[p.status].row;
    return '<span class="pr-ic ' + (p.status === "merged" ? "violet" : p.status === "closed" ? "red" : p.status === "draft" ? "grey" : "green") + '"><svg><use href="#a-pr"/></svg></span>' +
      '<span class="pr-body"><span class="pr-t"><b>' + esc(p.title) + "</b><time>" + esc(p.when) + "</time></span>" +
      '<span class="pr-s"><em>#' + p.num + "</em>" + esc(p.author) + (p.labels && p.labels[0] ? '<span class="tag">' + esc(p.labels[0]) + "</span>" : "") +
      '<span class="pst ' + s[2] + '"><svg><use href="#' + s[0] + '"/></svg>' + s[1] + '</span><span class="cm"><svg><use href="#a-comment"/></svg>' + p.comments + "</span></span></span>";
  }
  function addPR(p, top) {
    var i = prs.indexOf(p);
    if (i < 0) { prs.push(p); i = prs.length - 1; }
    var row = document.createElement("button");
    row.type = "button";
    row.className = "pr";
    row.setAttribute("data-pr", i);
    row.innerHTML = rowHTML(p);
    if (top) { row.classList.add("is-new"); listEl.insertBefore(row, listEl.firstChild); } else listEl.appendChild(row);
    return row;
  }
  function refreshRow(i) {
    var row = $('[data-pr="' + i + '"]', listEl);
    if (row) row.innerHTML = rowHTML(prs[i]);
  }
  function setStatus(i, s) { prs[i].status = s; refreshRow(i); if (state.pr === i) renderPR(); }

  function renderPR() {
    var p = prs[state.pr];
    $("[data-pr-title]").textContent = p.title;
    $("[data-pr-num]").textContent = "#" + p.num;
    $("[data-app-title]").textContent = (p.owner ? p.owner + "/" : "") + p.repo + " #" + p.num;
    $("[data-app-branch]").textContent = p.base + " ← " + p.head;
    $("[data-pr-author]").textContent = p.author;
    $("[data-pr-av]").className = "av av-sm " + (p.av || "av2");
    $("[data-pr-base]").textContent = p.base;
    $("[data-pr-head]").textContent = p.head;
    $("[data-pr-add]").textContent = "+" + p.add;
    $("[data-pr-del]").textContent = "−" + p.del;
    $("[data-pr-when]").textContent = p.when;
    $("[data-pr-labels]").innerHTML = (p.labels || []).map(function (l) { return '<span class="lbl">' + esc(l) + "</span>"; }).join("") + '<span class="rv">Reviewers: <i class="av av-xs av2"></i></span>';
    var st = $("[data-pr-state]");
    var kind = p.status === "merged" ? "merged" : p.status === "closed" ? "closed" : p.status === "draft" ? "draft" : "open";
    st.className = "state st-" + kind;
    st.lastChild.textContent = kind === "open" ? "Open" : kind[0].toUpperCase() + kind.slice(1);
    var b = STATUS[p.status].bar;
    var ready = $("[data-ready]");
    ready.className = "ready rd-" + b[3];
    $("[data-ready-ic]").innerHTML = '<svg><use href="#' + b[0] + '"/></svg>';
    $("[data-ready-title]").textContent = b[1];
    $("[data-ready-sub]").textContent = p.status === "fixing" ? " · on " + p.head : b[2];
    fixBtn.hidden = !(p.demo && p.status === "changes");
    mergeBtn.hidden = p.status !== "ready";
    mergeBtn.disabled = false;
    var diffEl = $("[data-diff]"), alt = $("[data-diff-alt]");
    diffEl.hidden = !!p.diffHTML;
    alt.hidden = !p.diffHTML;
    if (p.diffHTML) alt.innerHTML = p.diffHTML;
    $("[data-tab-conv]").textContent = p.comments;
    $("[data-tab-commits]").textContent = p.commits;
    $("[data-tab-checks]").textContent = p.checks;
    $("[data-tab-files]").textContent = p.files;
    agent.classList.toggle("is-on", !!p.demo && state.running);
  }
  function selectPR(b) {
    $$("[data-pr]", listEl).forEach(function (o) { o.classList.toggle("is-on", o === b); });
    state.pr = +b.getAttribute("data-pr");
    renderPR();
  }
  listEl.addEventListener("click", function (e) {
    var b = e.target.closest("[data-pr]");
    if (b) selectPR(b);
  });
  prs.slice().forEach(function (p) { addPR(p, false); });
  $('[data-pr="0"]', listEl).classList.add("is-on");

  var agentSteps = [
    ['<span class="chip"><svg><use href="#a-search"/></svg>Read 1 file, searched 1 pattern</span>', 900],
    ["The handler fires on every keystroke. I'll cancel the previous request when the query changes.", 1100],
    ['<span class="edit">Edited src/search/useSearch.ts <i class="a">+2</i></span>', 1000],
    ['<span class="chip"><svg><use href="#a-agent"/></svg>npm test search · 14 passed</span>', 1000],
    ['<span class="edit">Pushed to fix/search-debounce · re-requested review from dana</span>', 700]
  ];
  var secsTimer = 0;
  fixBtn.addEventListener("click", function () {
    var p = prs[0];
    if (state.running || state.fixed || state.pr !== 0) return;
    state.running = true;
    log.innerHTML = "";
    $("[data-agent-dot]").classList.add("is-live");
    var wk0 = $("[data-ag-working]");
    wk0.hidden = false;
    wk0.classList.remove("is-done");
    wk0.innerHTML = '<svg><use href="#a-agent"/></svg>Working… <i data-ag-secs>0s</i>';
    var t0 = Date.now(), secs = $("[data-ag-secs]");
    secs.textContent = "0s";
    clearInterval(secsTimer);
    secsTimer = setInterval(function () { secs.textContent = Math.round((Date.now() - t0) / 1000) + "s"; }, 500);
    setStatus(0, "fixing");
    var k = 0;
    (function next() {
      if (k === 3) $$("[data-fixline]").forEach(function (l) { l.classList.add("is-in"); });
      if (k === 5) $("[data-thread]").classList.add("is-resolved");
      if (k >= agentSteps.length) {
        state.running = false;
        state.fixed = true;
        clearInterval(secsTimer);
        var wk = $("[data-ag-working]");
        wk.classList.add("is-done");
        wk.innerHTML = '<svg><use href="#a-ok"/></svg>Done in ' + Math.max(1, Math.round((Date.now() - t0) / 1000)) + "s";
        $("[data-agent-dot]").classList.remove("is-live");
        setTimeout(function () { agent.classList.remove("is-on"); }, 1600);
        p.add = 6; p.commits = 4;
        setStatus(0, "ready");
        return;
      }
      var li = document.createElement("li");
      li.innerHTML = agentSteps[k][0];
      log.appendChild(li);
      setTimeout(next, reduce ? 150 : agentSteps[k++][1]);
    })();
  });
  mergeBtn.addEventListener("click", function () {
    var i = state.pr, p = prs[i];
    if (p.status !== "ready" || mergeBtn.classList.contains("is-busy")) return;
    mergeBtn.classList.add("is-busy");
    mergeBtn.textContent = "Merging…";
    setTimeout(function () {
      mergeBtn.classList.remove("is-busy");
      mergeBtn.textContent = "Merge…";
      if (i === 0) state.merged = true;
      setStatus(i, "merged");
      bumpCount(-1);
      popBadges();
    }, reduce ? 0 : 650);
  });
  function popBadges() {
    $$(".mb-badge i, .dk-tray .mb-badge i").forEach(function (b) { b.classList.remove("is-pop"); void b.offsetWidth; b.classList.add("is-pop"); });
  }
  renderPR();


  var nums = $$("[data-count-to]");
  try {
    var rc = sessionStorage.getItem("py-releases");
    var setRel = function (n) { var el = $("[data-releases]"); if (el && n) el.setAttribute("data-count-to", n); };
    if (rc) setRel(+rc);
    else fetch("https://api.github.com/repos/pullyard/pullyard/releases?per_page=100").then(function (r) { return r.ok ? r.json() : null; }).then(function (list) {
      if (list && list.length) { sessionStorage.setItem("py-releases", list.length); setRel(list.length); }
    }).catch(function () {});
  } catch (e) {}
  if ("IntersectionObserver" in window && !reduce) {
    nums.forEach(function (n) { n.textContent = "0"; });
    var nio = new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        if (!e.isIntersecting) return;
        nio.unobserve(e.target);
        var el = e.target, to = +el.getAttribute("data-count-to"), t0 = performance.now();
        (function step(now) {
          var k = Math.min(1, (now - t0) / 1400);
          el.textContent = Math.round(to * (1 - Math.pow(1 - k, 3)));
          if (k < 1) requestAnimationFrame(step);
        })(t0);
      });
    }, { threshold: 0.6 });
    nums.forEach(function (n) { nio.observe(n); });
  }

  var cursor = $("[data-cursor]"), toast = $("[data-toast]");
  var autoplay = { stopped: false, started: false, timers: [] };
  function later(fn, ms) { autoplay.timers.push(setTimeout(function () { if (!autoplay.stopped) fn(); }, ms)); }
  function stopAuto() {
    if (autoplay.stopped) return;
    autoplay.stopped = true;
    autoplay.timers.forEach(clearTimeout);
    cursor.classList.remove("is-on");
  }
  function moveCursor(el, done) {
    var dr = desk.getBoundingClientRect(), r = el.getBoundingClientRect();
    var x = (r.left + r.width * 0.55 - dr.left) / scale, y = (r.top + r.height * 0.6 - dr.top) / scale;
    cursor.style.setProperty("--cx", x + "px");
    cursor.style.setProperty("--cy", y + "px");
    later(function () {
      cursor.classList.add("is-click");
      later(function () { cursor.classList.remove("is-click"); if (done) done(); }, 160);
    }, 950);
  }
  function runAuto() {
    if (autoplay.started || autoplay.stopped || reduce) return;
    autoplay.started = true;
    autoplay.t0 = Date.now();
    later(function () { toast.classList.add("is-on"); }, 600);
    later(function () {
      cursor.style.setProperty("--cx", "760px");
      cursor.style.setProperty("--cy", "520px");
      cursor.classList.add("is-on");
    }, 1800);
    later(function () { moveCursor(fixBtn, function () { toast.classList.remove("is-on"); fixBtn.click(); }); }, 2300);
    later(function () { moveCursor(mergeBtn, function () { mergeBtn.click(); }); }, 8600);
    later(function () { moveCursor($('.dk[data-open="pizza"]'), function () { cursor.classList.remove("is-on"); }); }, 10400);
  }
  desk.addEventListener("pointerdown", function (e) { if (e.isTrusted) stopAuto(); }, true);
  desk.addEventListener("keydown", stopAuto, true);
  if ("IntersectionObserver" in window) {
    var aio = new IntersectionObserver(function (es) { es.forEach(function (e) { if (e.isIntersecting && e.intersectionRatio > 0.5) { later(runAuto, 1200); aio.disconnect(); } }); }, { threshold: [0, 0.5, 0.8] });
    aio.observe(frame);
  }

  function esc(s) { return String(s).replace(/[&<>"]/g, function (c) { return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]; }); }
  function ago(d) {
    var days = Math.round((Date.now() - new Date(d).getTime()) / 864e5);
    return days <= 0 ? "today" : days === 1 ? "yesterday" : days + " days ago";
  }

  var mbCount = $("[data-mb-count]"), tbCount = $("[data-tb-count]"), sideCount = $("[data-count-review]");
  if ("MutationObserver" in window) new MutationObserver(function () { tbCount.textContent = mbCount.textContent; }).observe(mbCount, { childList: true, characterData: true, subtree: true });
  function bumpCount(d) {
    var n = Math.max(0, +sideCount.textContent + d);
    sideCount.textContent = n; mbCount.textContent = n;
    var td = $("[data-today]");
    if (td) td.textContent = n + (n === 1 ? " review waits" : " reviews wait") + " for you";
  }
  var clock2 = $("[data-clock2]");
  function tick2() { clock2.textContent = new Date().toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit" }); }
  tick2(); setInterval(tick2, 20000);

  var termSets = {
    mac: { title: "Terminal — zsh", sign: "~ %", cmd: "brew install --cask pullyard/tap/pullyard", out: ["==> Downloading PullYard.dmg", "==> Installing Cask <b>pullyard</b>", "==> Moving App 'PullYard.app' to '/Applications/PullYard.app'", "pullyard was successfully installed!"] },
    windows: { title: "Windows PowerShell", sign: "PS C:\\Users\\you>", cmd: "Expand-Archive .\\PullYard-windows-x64-portable.zip .\\PullYard", out: ["Expanding PullYard-windows-x64-portable.zip", "Extracted 214 files to C:\\Users\\you\\PullYard", "PS> .\\PullYard\\PullYard.exe", "PullYard started"] },
    linux: { title: "Terminal — bash", sign: "$", cmd: "flatpak install --user PullYard-linux-x86_64.flatpak", out: ["Required runtime: org.gnome.Platform/x86_64/50", "Installing app.pullyard.PullYard", "Installing 1/1… ████████████████ 100%", "Installation complete."] }
  };
  var dmgNames = { mac: "PullYard.dmg", windows: "PullYard-setup.exe", linux: "PullYard.flatpak" };
  var osButtons = $$("[data-desk-os]");
  function setDeskOS(o, animate) {
    if (!termSets[o]) o = "mac";
    desk.setAttribute("data-os", o);
    osButtons.forEach(function (b) { b.setAttribute("aria-pressed", b.getAttribute("data-desk-os") === o ? "true" : "false"); });
    var ts = termSets[o], tw = wins.terminal;
    $(".win-title", tw).textContent = ts.title;
    $(".pr-sign", tw).textContent = ts.sign;
    var typer = $("[data-type]", tw);
    typer.setAttribute("data-type", ts.cmd);
    typer.textContent = ""; typer.classList.remove("is-done");
    $("[data-term-out]", tw).innerHTML = ts.out.map(function (l, i) { return "<p" + (i === ts.out.length - 1 ? ' class="ok"' : "") + ">" + l + "</p>"; }).join("");
    $(".term-copy", tw).setAttribute("data-copy", ts.cmd);
    termRan = false;
    if (tw.classList.contains("is-open")) runTerminal();
    $('.dicon[data-open="downloads"] span:last-child').textContent = dmgNames[o];
    appNames.github = appNames.pizza = o === "mac" ? "Safari" : o === "windows" ? "Edge" : "Firefox";
    frontmost();
    if (animate && !reduce) { desk.classList.remove("is-morph"); void desk.offsetWidth; desk.classList.add("is-morph"); }
  }
  osButtons.forEach(function (b) {
    b.addEventListener("click", function () {
      stopAuto();
      var o = b.getAttribute("data-desk-os");
      if (document.startViewTransition && !reduce) { desk.style.viewTransitionName = "desk"; document.startViewTransition(function () { setDeskOS(o, false); }).finished.then(function () { desk.style.viewTransitionName = ""; }); }
      else setDeskOS(o, true);
    });
  });
  setDeskOS(os === "windows" || os === "linux" ? os : "mac", false);

  var tryForm = $("[data-try]"), tryInput = $("[data-try-input]"), tryMsg = $("[data-try-msg]");
  var tryMsgDefault = tryMsg.innerHTML;
  function setMsg(html, cls) {
    tryMsg.innerHTML = html;
    tryMsg.classList.toggle("is-error", cls === "err");
    tryMsg.classList.toggle("is-ok", cls === "ok");
  }
  function parsePR(v) {
    v = v.trim();
    var m = v.match(/github\.com\/([\w.-]+)\/([\w.-]+)\/pull\/(\d+)/i) || v.match(/^([\w.-]+)\/([\w.-]+)#(\d+)$/);
    return m ? { owner: m[1], repo: m[2].replace(/\.git$/, ""), num: m[3] } : null;
  }
  function gh(path) {
    return fetch("https://api.github.com" + path, { headers: { Accept: "application/vnd.github+json" } }).then(function (r) {
      if (!r.ok) { var e = new Error(r.status); e.status = r.status; e.limit = r.headers.get("x-ratelimit-remaining") === "0"; throw e; }
      return r.json();
    });
  }
  function patchHTML(file) {
    var out = ['<div class="diff-file"><span>' + esc(file.filename) + '</span><em><i class="a">+' + file.additions + '</i><i class="d">−' + file.deletions + "</i></em></div>"];
    if (!file.patch) { out.push('<p class="diff-more">Binary or very large file. Open it in PullYard to see the change.</p>'); return out.join(""); }
    var lines = file.patch.split("\n").slice(0, 15), o = 0, n = 0;
    lines.forEach(function (l) {
      var cls = "", a = "", b = "";
      if (l.indexOf("@@") === 0) {
        var m = l.match(/-(\d+)(?:,\d+)? \+(\d+)/);
        if (m) { o = +m[1]; n = +m[2]; }
        cls = " hunk";
      } else if (l[0] === "+") { cls = " add"; b = n++; }
      else if (l[0] === "-") { cls = " del"; a = o++; }
      else { a = o++; b = n++; }
      out.push('<div class="dl' + cls + '"><i>' + a + "</i><i>" + b + "</i><code>" + esc(l.length > 90 ? l.slice(0, 90) + "…" : l) + "</code></div>");
    });
    return out.join("");
  }
  tryForm.addEventListener("submit", function (e) {
    e.preventDefault();
    var ref = parsePR(tryInput.value);
    if (!ref) { setMsg("That doesn't look like a pull request link. Try <b>https://github.com/owner/repo/pull/123</b>.", "err"); tryInput.focus(); return; }
    stopAuto();
    tryForm.classList.add("is-loading");
    setMsg("Loading " + esc(ref.owner + "/" + ref.repo) + " #" + ref.num + "…");
    var base = "/repos/" + ref.owner + "/" + ref.repo;
    gh(base + "/pulls/" + ref.num).then(function (pr) {
      return Promise.all([
        gh(base + "/pulls/" + ref.num + "/files?per_page=30").catch(function () { return []; }),
        gh(base + "/commits/" + pr.head.sha + "/check-runs?per_page=1").catch(function () { return { total_count: 0 }; })
      ]).then(function (res) { return { pr: pr, files: res[0], checks: res[1] }; });
    }).then(function (d) {
      var pr = d.pr, files = d.files || [];
      var first = files.filter(function (f) { return f.patch; })[0] || files[0];
      var html = first ? patchHTML(first) : '<p class="diff-more">No changed files.</p>';
      if (files.length > 1) html += '<p class="diff-more">and ' + (pr.changed_files - 1) + " more " + (pr.changed_files - 1 === 1 ? "file" : "files") + '. <a class="pr-ext" href="' + esc(pr.html_url) + '/files" target="_blank" rel="noopener">See all on GitHub</a></p>';
      var status = pr.merged_at ? ["Merged", "st-merged"] : pr.state === "closed" ? ["Closed", "st-closed"] : pr.draft ? ["Draft", "st-draft"] : ["Open", "st-open"];
      var np = {
        title: pr.title, num: pr.number, repo: ref.repo, owner: ref.owner, author: (pr.user && pr.user.login) || "author", av: "av2",
        base: pr.base.ref, head: pr.head.ref, add: pr.additions || 0, del: pr.deletions || 0, when: ago(pr.updated_at),
        labels: (pr.labels || []).slice(0, 3).map(function (l) { return l.name; }),
        status: pr.merged_at ? "merged" : pr.state === "closed" ? "closed" : pr.draft ? "draft" : "open",
        comments: (pr.comments || 0) + (pr.review_comments || 0), commits: pr.commits, checks: d.checks.total_count || 0, files: pr.changed_files, diffHTML: html
      };
      window.__userPR = { num: pr.number, repo: ref.repo };
      var ub = document.querySelector("[data-fbox-user]");
      if (ub) { ub.querySelector("b").textContent = "#" + pr.number; ub.querySelector("em").textContent = "yours"; ub.title = ref.owner + "/" + ref.repo; }
      var row = addPR(np, true);
      openWin("app");
      selectPR(row);
      setMsg("Opened <b>" + esc(ref.owner + "/" + ref.repo) + " #" + pr.number + "</b> in the demo. In the app you can comment, approve, merge and send it to the agent.", "ok");
      frame.scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "center" });
    }).catch(function (err) {
      setMsg(err.limit || err.status === 403 ? "GitHub's hourly limit for anonymous requests is used up. Try again in a while." : err.status === 404 ? "Couldn't find that pull request. Is the repository public?" : "Couldn't reach GitHub. Check the link and try again.", "err");
    }).then(function () { tryForm.classList.remove("is-loading"); });
  });
  tryInput.addEventListener("input", function () { if (tryMsg.classList.contains("is-error")) setMsg(tryMsgDefault); });

  var incoming = [
    { who: "sam", title: "Add retry to webhook sender", repo: "harbor-api", num: 488, av: "av4", head: "fix/webhook-retry", add: 54, del: 7, label: "backend" },
    { who: "lee", title: "Group agent sessions by branch", repo: "pullyard", num: 491, av: "av3", head: "agents/group-by-branch", add: 112, del: 18, label: "agents" }
  ];
  var deskVisible = false;
  if ("IntersectionObserver" in window) new IntersectionObserver(function (es) { deskVisible = es[0].isIntersecting; }, { threshold: 0.4 }).observe(frame);
  setInterval(function () {
    if (!incoming.length || !deskVisible || document.hidden || !autoplay.started && !autoplay.stopped) return;
    if (autoplay.started && !autoplay.stopped && Date.now() - (autoplay.t0 || 0) < 12000) return;
    var it = incoming.shift();
    addPR({ title: it.title, num: it.num, repo: it.repo, author: it.who, av: it.av, base: "main", head: it.head, add: it.add, del: it.del, when: "just now", labels: [it.label], status: "requested", comments: 0, commits: 2, checks: 6, files: 2,
      diffHTML: '<p class="diff-more">' + esc(it.who) + ' asked for your review a moment ago. Open the diff in PullYard to start.</p>' }, true);
    bumpCount(1);
    $("em", toast).textContent = it.who + " requested your review on #" + it.num;
    toast.classList.add("is-on");
    popBadges();
    var pyDock = $('.dk[data-open="app"]');
    if (pyDock && !reduce) { pyDock.classList.remove("is-bounce"); void pyDock.offsetWidth; pyDock.classList.add("is-bounce"); }
    setTimeout(function () { toast.classList.remove("is-on"); }, 4200);
  }, 21000);
  var tc = $("[data-tour-canvas]");
  var dockEl = $(".dock", desk);
  if (dockEl && window.matchMedia("(hover:hover)").matches && !reduce) {
    var dks = $$(".dk", dockEl);
    dockEl.addEventListener("pointermove", function (e) {
      if (desk.getAttribute("data-os") === "windows") return;
      dks.forEach(function (d) {
        var r = d.getBoundingClientRect(), dx = Math.abs(e.clientX - (r.left + r.width / 2)) / scale;
        d.style.setProperty("--s", (1 + 0.42 * Math.max(0, 1 - dx / 110)).toFixed(3));
      });
    });
    dockEl.addEventListener("pointerleave", function () { dks.forEach(function (d) { d.style.setProperty("--s", 1); }); });
  }

})();

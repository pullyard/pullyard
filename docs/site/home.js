(function () {
  var root = document.documentElement;
  var reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var os = root.getAttribute("data-os") || "other";
  function $(s, el) { return (el || document).querySelector(s); }
  function $$(s, el) { return Array.prototype.slice.call((el || document).querySelectorAll(s)); }
  function clamp(v, a, b) { return v < a ? a : v > b ? b : v; }

  var nav = $("[data-nav]");
  function onNav() { nav.classList.toggle("is-solid", window.scrollY > 24); }
  onNav();
  window.addEventListener("scroll", onNav, { passive: true });

  var split = $("[data-split]");
  if (split && root.classList.contains("motion")) {
    var lines = split.innerHTML.split(/<br\s*\/?>/i), wi = 0;
    split.innerHTML = lines.map(function (line) {
      return '<span class="ln">' + line.trim().split(/\s+/).map(function (w) {
        return '<span class="w" style="--wi:' + (wi++) + '">' + w + "</span>";
      }).join(" ") + "</span>";
    }).join("");
    split.setAttribute("aria-label", lines.join(" ").replace(/<[^>]+>/g, ""));
  }

  var downloads = {
    mac: { href: "https://github.com/pullyard/pullyard/releases/latest/download/PullYard.dmg", label: "Download for macOS", icon: "#i-apple", note: "macOS 14.5+, Apple Silicon and Intel." },
    windows: { href: "https://github.com/pullyard/pullyard/releases/latest/download/PullYard-windows-x64-setup.exe", label: "Download for Windows", icon: "#i-windows", note: "Windows 10 and 11, x64. ARM64 and portable builds too." },
    linux: { href: "https://github.com/pullyard/pullyard/releases/latest/download/PullYard-linux-x86_64.flatpak", label: "Download for Linux", icon: "#i-linux", note: "Flatpak for any distribution, plus .deb and tarball." }
  };
  var d = downloads[os];
  if (d) {
    var btn = $("[data-download]");
    btn.href = d.href;
    $("[data-download-label]", btn).textContent = d.label;
    $("[data-download-icon] use", btn).setAttribute("href", d.icon);
    $("[data-os-note]").textContent = d.note;
    var other = $(".hero-note a");
    if (os === "windows") other.textContent = "macOS and Linux";
    if (os === "linux") other.textContent = "macOS and Windows";
  }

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

  try {
    var cached = sessionStorage.getItem("py-stars");
    var showStars = function (n) {
      var el = $("[data-stars]");
      if (!el || !n) return;
      el.textContent = n >= 1000 ? (n / 1000).toFixed(1).replace(/\.0$/, "") + "k" : String(n);
      el.hidden = false;
    };
    if (cached) showStars(+cached);
    else fetch("https://api.github.com/repos/pullyard/pullyard").then(function (r) { return r.ok ? r.json() : null; }).then(function (j) {
      if (j && j.stargazers_count) { sessionStorage.setItem("py-stars", j.stargazers_count); showStars(j.stargazers_count); }
    }).catch(function () {});
  } catch (e) {}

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

  var deskWrap = $("[data-desk-wrap]");
  var tour = $("[data-tour]");
  var chapters = $$("article[data-ch]"), idx = $$(".tour-index li");
  var bgs = [], bar = $("[data-tour-bar]");
  var tourState = { p: 0, f: 0, c: 0, u: 0, arrived: 0, tasks: 0, ck: [0, 0, 0, 0], count: 0 };
  var stage = $("[data-stage]"), rig = $("[data-rig]");
  var L = {};
  $$("[data-ly]", rig).forEach(function (el) { L[el.getAttribute("data-ly")] = el; });
  var rows = $$("[data-row]", rig), tasks = $$("[data-task]", rig), cks = $$("[data-ck]", rig), fxs = $$("[data-fx]", rig);
  var pill = $("[data-pill]"), cap = $("[data-cap]"), hl = $("[data-hl]");
  var sCount = $("[data-s-count]"), sBadge = $("[data-s-badge]");
  var finalSec = $(".final");
  var current = -1, lastPill = "", lastCap = "", lastCount = -1;
  var vh = window.innerHeight;
  window.addEventListener("resize", function () { vh = window.innerHeight; });

  var rigKeys = [[5, -5, 1.04], [4, 4, 1.08], [3, -5, 1.07], [5, 4, 1.07], [2, 0, 1.1]];
  var layerKeys = {
    list: [[0, 0, 90, 1], [0, 0, 24, 1], [0, 0, 10, 0.55], [0, 0, 10, 0.55], [0, 0, -40, 0.1]],
    graph: [[0, 20, 0, 0], [0, 20, 0, 0], [0, 20, 0, 0], [0, 20, 0, 0], [0, 0, 70, 1]],
    pr: [[0, 0, 30, 0.35], [0, 0, 60, 1], [0, 0, 60, 1], [0, 0, 80, 1], [0, 0, 120, 1]],
    peek: [[0, 0, 40, 1], [0, 20, 0, 0], [0, 20, 0, 0], [0, 20, 0, 0], [0, 20, 0, 0]],
    diff: [[0, 30, 0, 0], [0, 0, 70, 1], [0, 0, 50, 1], [0, 20, 0, 0], [0, 20, 0, 0]],
    comment: [[0, 0, 0, 0], [0, 0, 170, 1], [-10, -6, 130, 1], [0, 0, 0, 0], [0, 0, 0, 0]],
    agent: [[140, 0, 0, 0], [140, 0, 0, 0], [0, 0, 200, 1], [140, 0, 60, 0], [140, 0, 0, 0]],
    checks: [[0, 30, 0, 0], [0, 30, 0, 0], [0, 30, 0, 0], [0, 0, 100, 1], [0, 0, -40, 0]],
    merge: [[0, 30, 0, 0], [0, 30, 0, 0], [0, 30, 0, 0], [0, 30, 0, 0], [0, 30, 0, 0]],
    badge: [[0, 0, 170, 1], [0, 0, 70, 0.75], [0, 0, 70, 0.75], [0, 0, 70, 0.75], [0, 0, 170, 1]]
  };
  var pills = {
    requested: ["Review requested", "#5bb8ec"], changes: ["Changes requested", "#e8b44c"], fixing: ["Agent fixing", "#ee6f5f"],
    pushed: ["Re-review requested", "#5bb8ec"], running: ["Checks running", "#e8b44c"], ready: ["Ready to merge", "#5dbe8a"], merged: ["Merged", "#9c8fe0"]
  };
  function sm(t) { t = clamp(t, 0, 1); return t * t * (3 - 2 * t); }
  function seg(t, a, b) { return clamp((t - a) / (b - a), 0, 1); }
  function blend(keys, f) {
    var i = Math.min(keys.length - 1, Math.floor(f)), frac = f - i;
    var k = i < keys.length - 1 ? sm((frac - 0.72) / 0.28) : 0;
    var a = keys[i], b = keys[Math.min(keys.length - 1, i + 1)];
    return a.map(function (v, n) { return v + (b[n] - v) * k; });
  }

  var CHW = [0.65, 0.75, 1, 0.9, 1], CHT = CHW.reduce(function (s, x) { return s + x; }, 0);
  function fOfP(p) {
    var acc = 0;
    for (var i = 0; i < 5; i++) { var w = CHW[i] / CHT; if (p <= acc + w || i === 4) return i + clamp((p - acc) / w, 0, 1); acc += w; }
    return 5;
  }
  function pOfF(f) {
    var i = Math.min(4, Math.floor(f)), acc = 0;
    for (var k = 0; k < i; k++) acc += CHW[k] / CHT;
    return acc + (f - i) * CHW[i] / CHT;
  }
  function tourUpdate(p) {
    var f = fOfP(p);
    var c = Math.min(4, Math.floor(f));
    var u = clamp((f - c) / 0.72, 0, 1);
    tourState.p = p; tourState.f = f; tourState.c = c; tourState.u = u;
    var cc = Math.min(4, Math.floor(f + 0.14));
    if (cc !== current) {
      chapters.forEach(function (ch, i) { ch.classList.toggle("is-on", i === cc); ch.classList.toggle("is-past", i < cc); });
      bgs.forEach(function (b) { b.classList.toggle("is-on", +b.getAttribute("data-bg") === (c >= 3 ? 1 : 0)); });
      tour.setAttribute("data-acc", cc);
      current = cc;
    }
    idx.forEach(function (li, i) { li.style.setProperty("--f", i < c ? 1 : i === c ? (f - c).toFixed(3) : 0); });
    var tn = $("[data-tour-n]");
    if (tn) { var nn = "0" + (Math.min(4, Math.floor(f + 0.14)) + 1); if (tn.textContent !== nn) { tn.textContent = nn; tn.classList.remove("is-pop"); void tn.offsetWidth; tn.classList.add("is-pop"); } }
    bar.style.setProperty("--tp", p.toFixed(4));
    bgs.forEach(function (b) { b.style.setProperty("--py", p.toFixed(4)); b.style.setProperty("--pz", (c >= 3 ? (p - 0.6) / 0.4 : p / 0.6).toFixed(4)); });

    var fit = Math.min(1, (stage.clientWidth - 24) / 560);
    var rk = blend(rigKeys, f);
    if (reduce) { rk[0] = 0; rk[1] = 0; }
    rig.style.transform = "scale(" + (rk[2] * fit).toFixed(4) + ") rotateX(" + rk[0].toFixed(2) + "deg) rotateY(" + rk[1].toFixed(2) + "deg)";
    Object.keys(layerKeys).forEach(function (name) {
      var v = blend(layerKeys[name], f), el = L[name];
      var extra = "";
      if ((name === "comment" && c === 0) || (name === "agent" && c === 1) || (name === "merge" && c === 3)) v[3] = 0;
      if (reduce) v[2] = 0;
      if (name === "comment" && c === 2) { var back = sm(seg(u, 0.86, 1)); v[2] -= 90 * back; extra = " scale(" + (1 - 0.1 * back).toFixed(3) + ")"; }
      if (name === "comment" && c > 2) v[3] = 0;
      if (name === "comment" && c === 1) { var pop = sm(seg(u, 0.3, 0.5)); v[3] *= pop; extra = " scale(" + (0.6 + 0.4 * pop).toFixed(3) + ")"; }
      if (name === "agent" && c === 2) { var ent = sm(seg(u, 0, 0.18)); v[0] = 140 * (1 - ent); v[3] *= ent; }
      if (name === "peek" && c === 0) { var pin = sm(seg(u, 0.55, 0.85)); v[3] *= pin; v[1] = 16 * (1 - pin); }
      if (name === "merge" && c === 4) { var mi = sm(seg(u, 0, 0.25)); v[3] *= mi; v[1] = 30 * (1 - mi); }
      var focus = { list: [1, .45, .4, .4, .1], pr: [.6, 1, 1, 1, .25], badge: [1, .55, .55, .55, 1], diff: [1, 1, 1, 1, 0], comment: [1, 1, 1, 1, 0] }[name];
      if (focus) { var fk = blend(focus.map(function (x) { return [x]; }), f)[0]; v[3] *= fk; }
      el.style.transform = "translate3d(" + v[0].toFixed(1) + "px," + v[1].toFixed(1) + "px," + v[2].toFixed(1) + "px)" + extra;
      el.style.opacity = v[3].toFixed(3);
    });

    var arrived = 0;
    rows.forEach(function (row, i) {
      var k = c === 0 ? sm(seg(u, 0.08 + i * 0.2, 0.36 + i * 0.2)) : 1;
      var out = 0;
      var gone = i === 0 ? out : 0;
      var shift = 0;
      if (k > 0.5) arrived++;
      row.style.transform = "translate3d(" + (-60 * gone).toFixed(1) + "px," + (-26 * (1 - k) + shift).toFixed(1) + "px," + (140 * (1 - k)).toFixed(1) + "px)";
      row.style.opacity = (k * (1 - gone)).toFixed(3);
      row.classList.toggle("is-active", i === 0 && c >= 1 && c < 4);
    });
    tourState.arrived = arrived;
    var count = c === 0 ? arrived : 3;
    tourState.count = count;
    if (count !== lastCount) {
      sCount.textContent = count; sBadge.textContent = count;
      if (lastCount !== -1) { sBadge.classList.remove("is-pop"); void sBadge.offsetWidth; sBadge.classList.add("is-pop"); }
      lastCount = count;
    }

    var hy = 34 + 21 * (c === 1 ? Math.min(3, Math.floor(seg(u, 0, 0.3) * 4)) : 1);
    hl.style.setProperty("--hy", hy + "px");
    hl.style.setProperty("--ho", c === 1 ? 1 : 0);

    var tasksDone = 0;
    tasks.forEach(function (t, i) {
      var a = 0.18 + i * 0.17;
      var st = c > 2 ? 2 : c < 2 ? 0 : u > a + 0.15 ? 2 : u > a ? 1 : 0;
      t.classList.toggle("is-run", st === 1);
      t.classList.toggle("is-done", st === 2);
      if (st === 2) tasksDone++;
    });
    tourState.tasks = tasksDone;
    fxs.forEach(function (x, i) { x.classList.toggle("is-in", c > 2 || (c === 2 && u > 0.5 + i * 0.08)); });
    L.comment.classList.toggle("is-resolved", c > 2 || (c === 2 && u > 0.86));

    var cm = $("[data-ly-commit]"), dn = $("[data-ly-dana]");
    var ct = clamp((f - 2.62) / 0.5, 0, 1);
    var cp = sm(ct);
    var cx0 = 330, cy0 = 300, cz0 = 200, cx1 = 230, cy1 = 120, cz1 = 110;
    cm.style.transform = "translate3d(" + (cx0 + (cx1 - cx0) * cp).toFixed(1) + "px," + (cy0 + (cy1 - cy0) * cp - Math.sin(Math.PI * cp) * 70).toFixed(1) + "px," + (cz0 + (cz1 - cz0) * cp).toFixed(1) + "px)";
    cm.style.opacity = (ct > 0 && ct < 1 ? Math.min(1, Math.sin(Math.PI * ct) * 2.2) : 0).toFixed(3);
    var dt2 = c === 2 ? clamp((u - 0.8) / 0.18, 0, 1) : 0;
    var dp2 = sm(dt2);
    dn.style.transform = "translate3d(" + (345 + (470 - 345) * dp2).toFixed(1) + "px," + (134 + (58 - 134) * dp2 - Math.sin(Math.PI * dp2) * 40).toFixed(1) + "px," + (140 - 70 * dp2).toFixed(1) + "px)";
    dn.style.opacity = (dt2 > 0 && dt2 < 1 ? 1 : 0);
    $("[data-rvw]").classList.toggle("is-on", (c === 2 && u > 0.97) || c > 2);
    var gl = L.graph;
    if (gl) {
      var g4 = c === 4 ? u : (c > 4 ? 1 : 0);
      $$("[data-lane]", gl).forEach(function (lane, i) {
        var y = +lane.getAttribute("data-y");
        $$(".ck", lane).forEach(function (dot, k) { dot.classList.toggle("on", g4 > 0.12 + i * 0.05 + k * 0.025); });
        var m = sm(seg(g4, 0.52 + i * 0.1, 0.64 + i * 0.1));
        lane.style.transform = "scaleY(" + (1 - m).toFixed(4) + ")";
        lane.style.opacity = (1 - 0.6 * m).toFixed(3);
        var chipEl = $('[data-lchip="' + i + '"]', gl);
        chipEl.style.transform = "translateY(" + ((250 - y) * m).toFixed(1) + "px)";
        chipEl.style.opacity = (1 - m).toFixed(3);
        $("em", chipEl).textContent = m > 0.9 ? "merged" : g4 > 0.12 + i * 0.05 + 0.08 ? "green" : "open";
        chipEl.classList.toggle("ok", g4 > 0.12 + i * 0.05 + 0.08);
        var mc = $('[data-mc="' + i + '"]', gl);
        mc.style.transform = "scale(" + (m > 0.92 ? 1 : 0) + ")";
      });
      $("[data-gm-glow]", gl).style.strokeDashoffset = (1 - sm(seg(g4, 0.52, 0.86))).toFixed(3);
      var gb = $("[data-gbtn]", gl);
      gb.classList.toggle("in", g4 > 0.26);
      gb.classList.toggle("press", g4 > 0.44 && g4 < 0.52);
      gb.classList.toggle("done", g4 >= 0.52);
      var bx = $("[data-box482]", gl), fly = sm(seg(g4, 0.86, 1));
      bx.style.opacity = g4 > 0.84 ? (1 - Math.max(0, fly - 0.85) / 0.15).toFixed(3) : 0;
      bx.style.transform = "translate(" + (fly * 150).toFixed(1) + "px," + (fly * 190 - Math.sin(Math.PI * fly) * 60).toFixed(1) + "px) scale(" + (1 - fly * 0.35).toFixed(3) + ")";
    }
    var ship = $("[data-tour-ship]");
    var sk = c === 4 ? clamp((u - 0.5) / 0.5, 0, 1) + clamp((f - 4.72) / 0.28, 0, 1) * 0.0 : 0;
    ship.style.setProperty("--sx", (sk * 100).toFixed(2));
    ship.style.opacity = c === 4 && u > 0.48 ? 1 : 0;
    var allDone = true;
    cks.forEach(function (ck, i) {
      var k = c > 3 ? 1 : c < 3 ? 0 : seg(u, 0.1 + i * 0.14, 0.42 + i * 0.14);
      ck.querySelector("i").style.setProperty("--k", k.toFixed(3));
      ck.classList.toggle("is-done", k >= 1);
      tourState.ck[i] = k;
      if (k < 1) allDone = false;
    });
    L.merge.classList.remove("is-press", "is-merged");
    L.merge.classList.toggle("is-hover", c === 4 && u > 0.45);

    var state, caption;
    if (c === 0) { state = "requested"; caption = arrived ? arrived + (arrived === 1 ? " review request" : " review requests") + " arrived in your inbox" : "Your inbox, across every account and host"; }
    else if (c === 1) { state = u > 0.55 ? "changes" : "requested"; caption = u > 0.55 ? "dana requested changes on #482" : "You open #482 and read the diff"; }
    else if (c === 2) { state = u > 0.84 ? "pushed" : "fixing"; caption = u > 0.84 ? "The fix is pushed and dana is asked to look again" : "Claude Code works through the comment on the PR branch"; }
    else if (c === 3) { state = allDone ? "ready" : "running"; caption = allDone ? "All checks passed. #482 is ready to merge" : "CI runs on the new commit"; }
    else {
      state = u >= 0.56 ? "merged" : "ready";
      caption = u < 0.26 ? "Every check is green" : u < 0.5 ? "One click merges the whole stack" : u < 0.86 ? "They land in order: #480, #481, #482" : "Merged. #482 is on its way to the end of the page";
    }
    tourState.state = state;
    if (state !== lastPill) {
      pill.textContent = pills[state][0];
      pill.style.setProperty("--pc", pills[state][1]);
      if (lastPill) { pill.classList.remove("is-pop"); void pill.offsetWidth; pill.classList.add("is-pop"); }
      lastPill = state;
    }
    if (caption !== lastCap) {
      cap.textContent = caption;
      cap.classList.remove("is-swap"); void cap.offsetWidth; cap.classList.add("is-swap");
      lastCap = caption;
    }
  }

  function frameUpdate() {
    if (root.classList.contains("motion")) {
      var fr = deskWrap.getBoundingClientRect();
      var dp = clamp((vh * 0.95 - fr.top) / (vh * 0.6), 0, 1);
      frame.style.setProperty("--p", (1 - Math.pow(1 - dp, 3)).toFixed(4));
    }
    var r = tour.getBoundingClientRect();
    if (r.bottom > -vh && r.top < vh * 2) tourUpdate(clamp(-r.top / (tour.offsetHeight - vh), 0, 1));
    if (finalSec) {
      var fr2 = finalSec.getBoundingClientRect();
      finalSec.style.setProperty("--fp", clamp((vh - fr2.top) / (vh + fr2.height), 0, 1).toFixed(4));
    }
  }
  idx.forEach(function (li, i) {
    li.addEventListener("click", function () {
      var range = tour.offsetHeight - vh;
      window.scrollTo({ top: tour.offsetTop + range * pOfF(i + 0.55), behavior: reduce ? "auto" : "smooth" });
    });
  });
  var queued = false;
  function request() { if (!queued) { queued = true; requestAnimationFrame(function () { queued = false; frameUpdate(); }); } }
  window.addEventListener("scroll", request, { passive: true });
  window.addEventListener("resize", request);
  frameUpdate();

  var reveals = $$("[data-reveal]");
  if (!("IntersectionObserver" in window) || reduce) reveals.forEach(function (e) { e.classList.add("in"); });
  else {
    var io = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); } });
    }, { rootMargin: "0px 0px -10% 0px" });
    reveals.forEach(function (e) { io.observe(e); });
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

  var releaseLine = $("[data-release-line]");
  try {
    var relCache = sessionStorage.getItem("py-latest");
    var showRel = function (r) {
      if (!r || !r.tag) return;
      var tag = r.tag.replace(/^v/, "");
      releaseLine.textContent = tag === "2.15.0" ? "Latest: 2.15 · drafts survive a restart" : "Latest: PullYard " + tag;
    };
    if (relCache) showRel(JSON.parse(relCache));
    else fetch("https://api.github.com/repos/pullyard/pullyard/releases/latest").then(function (r) { return r.ok ? r.json() : null; }).then(function (r) {
      if (!r) return;
      var v = { tag: r.tag_name, date: r.published_at };
      sessionStorage.setItem("py-latest", JSON.stringify(v));
      showRel(v);
    }).catch(function () {});
  } catch (e) {}

  var isMacUA = /mac|iphone|ipad/i.test(navigator.platform || navigator.userAgent);
  $$("[data-mod]").forEach(function (k) { k.textContent = isMacUA ? "⌘" : "Ctrl"; });
  var pal = $("[data-pal]"), palInput = $("[data-pal-input]"), palList = $("[data-pal-list]");
  var palReturn = null, palSel = 0, palItems = [];
  function icon(id) { return '<span class="pi"><svg><use href="' + id + '"/></svg></span>'; }
  function goTo(sel) { var el = $(sel); if (el) el.scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "start" }); }
  function goChapter(i) {
    var range = tour.offsetHeight - vh;
    window.scrollTo({ top: tour.offsetTop + range * pOfF(i + 0.55), behavior: reduce ? "auto" : "smooth" });
  }
  function copyText(t) { if (navigator.clipboard) navigator.clipboard.writeText(t); }
  var cmds = [
    { g: "Download", t: "Download for macOS", i: "#i-apple", k: "mac dmg apple install", run: function () { location.href = "https://github.com/pullyard/pullyard/releases/latest/download/PullYard.dmg"; } },
    { g: "Download", t: "Download for Windows", i: "#i-windows", k: "windows exe setup install", run: function () { location.href = "https://github.com/pullyard/pullyard/releases/latest/download/PullYard-windows-x64-setup.exe"; } },
    { g: "Download", t: "Download for Linux", i: "#i-linux", k: "linux flatpak install", run: function () { location.href = "https://github.com/pullyard/pullyard/releases/latest/download/PullYard-linux-x86_64.flatpak"; } },
    { g: "Download", t: "Copy Homebrew command", i: "#i-copy", k: "brew cask terminal", h: "brew install --cask", run: function () { copyText("brew install --cask pullyard/tap/pullyard"); } },
    { g: "Try", t: "Open my pull request in the demo", i: "#i-github", k: "pr link try own paste", run: function () { goTo(".desk-ctl"); setTimeout(function () { tryInput.focus(); }, 500); } },
    { g: "Try", t: "Fix with agent in the demo", i: "#i-arrow", k: "agent claude run fix", run: function () { goTo(".desk-wrap"); setTimeout(function () { openWin("app"); fixBtn.click(); }, 600); } },
    { g: "Try", t: "Show the desktop as Windows", i: "#i-windows", k: "skin os theme", run: function () { goTo(".desk-wrap"); setDeskOS("windows", true); } },
    { g: "Try", t: "Show the desktop as Linux", i: "#i-linux", k: "gnome skin os theme", run: function () { goTo(".desk-wrap"); setDeskOS("linux", true); } },
    { g: "Try", t: "Show the desktop as macOS", i: "#i-apple", k: "mac skin os theme", run: function () { goTo(".desk-wrap"); setDeskOS("mac", true); } },
    { g: "Go to", t: "Inbox", h: "Tour 1", i: "#i-arrow", k: "tour chapter", run: function () { goChapter(0); } },
    { g: "Go to", t: "Review", h: "Tour 2", i: "#i-arrow", k: "tour chapter diff", run: function () { goChapter(1); } },
    { g: "Go to", t: "Fix with agent", h: "Tour 3", i: "#i-arrow", k: "tour chapter claude", run: function () { goChapter(2); } },
    { g: "Go to", t: "Checks", h: "Tour 4", i: "#i-arrow", k: "tour chapter ci", run: function () { goChapter(3); } },
    { g: "Go to", t: "Merge", h: "Tour 5", i: "#i-arrow", k: "tour chapter ship", run: function () { goChapter(4); } },
    { g: "Go to", t: "Features", i: "#i-arrow", k: "inside", run: function () { goTo("#inside"); } },
    { g: "Go to", t: "Install", i: "#i-arrow", k: "setup", run: function () { goTo("#install"); } },
    { g: "Go to", t: "Questions", i: "#i-arrow", k: "faq", run: function () { goTo("#faq"); } },
    { g: "Links", t: "Changelog", i: "#i-out", k: "release notes whats new", run: function () { location.href = "changelog.html"; } },
    { g: "Links", t: "Source on GitHub", i: "#i-github", k: "repo code star", run: function () { location.href = "https://github.com/pullyard/pullyard"; } },
    { g: "Links", t: "Report an issue", i: "#i-github", k: "bug", run: function () { location.href = "https://github.com/pullyard/pullyard/issues"; } },
    { g: "Links", t: "Buy me a pizza", i: "#i-pizza", k: "support donate", run: function () { location.href = "https://checkout.dodopayments.com/buy/pdt_0NpmyolvMAwxrA4eQBgpO?quantity=1"; } }
  ];
  function score(c, q) {
    if (!q) return 1;
    var hay = (c.t + " " + c.k + " " + c.g).toLowerCase(), i = 0, s = 0, last = -1;
    if (c.t.toLowerCase().indexOf(q) === 0) return 100;
    if (hay.indexOf(q) >= 0) return 50;
    if (q.length > 3) return 0;
    for (var n = 0; n < q.length; n++) {
      i = hay.indexOf(q[n], last + 1);
      if (i < 0) return 0;
      s += i === last + 1 ? 3 : 1;
      last = i;
    }
    return s;
  }
  function renderPal() {
    var q = palInput.value.trim().toLowerCase();
    palItems = cmds.map(function (c) { return { c: c, s: score(c, q) }; }).filter(function (x) { return x.s > 0; });
    if (q) palItems.sort(function (a, b) { return b.s - a.s; });
    palSel = Math.min(palSel, Math.max(0, palItems.length - 1));
    if (!palItems.length) { palList.innerHTML = '<li class="pal-empty" role="presentation">No commands match “' + esc(q) + "”</li>"; return; }
    var html = "", group = "";
    palItems.forEach(function (x, i) {
      if (!q && x.c.g !== group) { group = x.c.g; html += '<li class="pal-group" role="presentation">' + group + "</li>"; }
      html += '<li role="option" id="pal-o' + i + '" data-i="' + i + '" aria-selected="' + (i === palSel) + '">' + icon(x.c.i) + "<span>" + esc(x.c.t) + "</span>" + (x.c.h ? "<small>" + esc(x.c.h) + "</small>" : "") + "</li>";
    });
    palList.innerHTML = html;
    palInput.setAttribute("aria-activedescendant", "pal-o" + palSel);
    var cur = $("#pal-o" + palSel);
    if (cur) cur.scrollIntoView({ block: "nearest" });
  }
  function openPal() {
    if (!pal.hidden) return;
    palReturn = document.activeElement;
    pal.hidden = false;
    palInput.value = ""; palSel = 0;
    renderPal();
    palInput.focus();
  }
  function closePal() {
    if (pal.hidden || pal.classList.contains("is-closing")) return;
    if (palReturn && palReturn.focus) palReturn.focus();
    if (reduce) { pal.hidden = true; return; }
    pal.classList.add("is-closing");
    setTimeout(function () { pal.hidden = true; pal.classList.remove("is-closing"); }, 130);
  }
  function moveSel(d) {
    if (!palItems.length) return;
    palSel = (palSel + d + palItems.length) % palItems.length;
    $$("[data-i]", palList).forEach(function (o) { o.setAttribute("aria-selected", +o.getAttribute("data-i") === palSel ? "true" : "false"); });
    palInput.setAttribute("aria-activedescendant", "pal-o" + palSel);
    var cur = $("#pal-o" + palSel);
    if (cur) cur.scrollIntoView({ block: "nearest" });
  }
  function runSel(i) {
    var x = palItems[i];
    if (!x) return;
    closePal();
    x.c.run();
  }
  palInput.addEventListener("input", function () { palSel = 0; renderPal(); });
  palInput.addEventListener("keydown", function (e) {
    if (e.key === "ArrowDown") { e.preventDefault(); moveSel(1); }
    else if (e.key === "ArrowUp") { e.preventDefault(); moveSel(-1); }
    else if (e.key === "Enter") { e.preventDefault(); runSel(palSel); }
    else if (e.key === "Tab") { e.preventDefault(); }
  });
  palList.addEventListener("click", function (e) { var li = e.target.closest("[data-i]"); if (li) runSel(+li.getAttribute("data-i")); });
  palList.addEventListener("mousemove", function (e) {
    var li = e.target.closest("[data-i]");
    if (li && +li.getAttribute("data-i") !== palSel) { palSel = +li.getAttribute("data-i"); $$("[data-i]", palList).forEach(function (o) { o.setAttribute("aria-selected", +o.getAttribute("data-i") === palSel); }); }
  });
  $$("[data-pal-close]").forEach(function (el) { el.addEventListener("click", closePal); });
  $$("[data-pal-open]").forEach(function (el) { el.addEventListener("click", openPal); });

  document.addEventListener("keydown", function (e) {
    if ((e.metaKey || e.ctrlKey) && (e.key === "k" || e.key === "K")) { e.preventDefault(); if (pal.hidden) openPal(); else closePal(); return; }
    if (e.key === "Escape" && !pal.hidden) { e.preventDefault(); closePal(); return; }
    if (!pal.hidden || e.metaKey || e.ctrlKey || e.altKey) return;
    var t = e.target;
    if (t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName))) return;
    if (e.key !== "j" && e.key !== "k") return;
    var r = tour.getBoundingClientRect();
    if (r.top > vh * 0.3 || r.bottom < vh * 0.7) return;
    e.preventDefault();
    goChapter(clamp(current + (e.key === "j" ? 1 : -1), 0, 4));
  });

  var voyage = $(".voyage");
  if (voyage && "IntersectionObserver" in window && !reduce) new IntersectionObserver(function (es) { voyage.classList.toggle("is-on", es[0].isIntersecting); }).observe(voyage);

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

  if (tc && tc.getContext) (function () {
    var ctx = tc.getContext("2d");
    var W = 0, H = 0, dpr = 1;
    var LANES = 26, SP = 0.55, ZN = 0.55, ZF = 42, SEG = 24;
    var accents = [[91, 184, 236], [232, 180, 76], [238, 111, 95], [93, 190, 138], [93, 190, 138]];
    var agentLanes = { 10: 1, 12: 1, 15: 1, 17: 1 };
    var HERO = 16;
    var dots = [];
    var rnd = function (a, b) { return a + Math.random() * (b - a); };
    for (var i = 0; i < 220; i++) dots.push({ lane: Math.floor(Math.random() * LANES), z: rnd(ZN, ZF), s: rnd(0.6, 1.4), px: null, py: null });
    var stars = [];
    for (var i2 = 0; i2 < 110; i2++) stars.push({ x: Math.random(), y: Math.pow(Math.random(), 1.6), r: rnd(0.4, 1.3), ph: rnd(0, 6.28), sp: rnd(0.6, 2) });
    var boxColors = [[91, 184, 236], [93, 190, 138], [156, 143, 224], [232, 180, 76], [160, 166, 178]];
    var boxes = [];
    for (var i3 = 0; i3 < 16; i3++) boxes.push({ lane: 2 + Math.floor(Math.random() * (LANES - 4)), z: rnd(2, ZF), s: rnd(0.5, 1), c: boxColors[i3 % boxColors.length], n: 470 + Math.floor(Math.random() * 60) });
    var ripples = [], sparks = [], streaks = [], rippleT = 0, streakT = 2, sparkAcc = 0;
    var flights = [], rings = [], prevArrived = 0, prevCount = -1, vScroll = 0, lastSY = window.scrollY, camH = 0.17, camX = 0, camF = 1;
    var waves = [], lastChap = -1, packets = [], packetAcc = 0;
    var fgBoxes = [
      { x: -0.75, z: 1.12, n: 479, c: [91, 184, 236], av: [125, 211, 252], ph: 0.4, s: 1 },
      { x: 0.35, z: 1.08, n: 476, c: [232, 180, 76], av: [208, 139, 198], ph: 1.9, s: 0.8 },
      { x: 1.05, z: 1.15, n: 488, c: [160, 166, 178], av: [93, 190, 138], ph: 3.1, s: 1.2 },
      { x: -1.45, z: 1.1, n: 491, c: [93, 190, 138], av: [200, 176, 138], ph: 4.4, s: 0.9 }
    ];
    var stageRect = null;
    var capRect = null;
    function measureStage() { var s = $("[data-stage]"); if (s) { var r = s.getBoundingClientRect(); stageRect = { l: r.left, t: r.top, w: r.width, h: r.height }; } var cp = $("[data-cap]"); if (cp) { var q = cp.getBoundingClientRect(); capRect = { l: q.left + q.width / 2 - 260, r: q.left + q.width / 2 + 260, t: q.top, b: q.bottom }; } }
    window.addEventListener("resize", measureStage);
    var mx = 0, my = 0, smx = 0, smy = 0, last = performance.now(), visible = false, flow = 0;
    function resize() {
      dpr = Math.min(window.devicePixelRatio || 1, 1.5);
      W = tc.clientWidth; H = tc.clientHeight;
      tc.width = Math.round(W * dpr); tc.height = Math.round(H * dpr);
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    }
    resize();
    window.addEventListener("resize", resize);
    window.addEventListener("pointermove", function (e) { mx = e.clientX / innerWidth - 0.5; my = e.clientY / innerHeight - 0.5; }, { passive: true });
    if ("IntersectionObserver" in window) new IntersectionObserver(function (es) {
      var was = visible;
      visible = es[0].isIntersecting;
      if (visible && !was) { last = performance.now(); measureStage(); requestAnimationFrame(draw); }
    }).observe(tc);
    function mix(a, b, t) { return [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t]; }
    function rgba(c, a) { return "rgba(" + (c[0] | 0) + "," + (c[1] | 0) + "," + (c[2] | 0) + "," + a.toFixed(3) + ")"; }
    function sm(t) { t = clamp(t, 0, 1); return t * t * (3 - 2 * t); }
    function draw(now) {
      if (!visible) return;
      var dt = Math.min(0.05, (now - last) / 1000); last = now;
      var t = now / 1000;
      var st = tourState, f = st.f, c = st.c, u = st.u;
      var frac = f - c, nx = sm((frac - 0.72) / 0.28);
      var w = [0, 0, 0, 0, 0];
      w[c] = 1 - nx; if (c < 4) w[c + 1] += nx;
      var acc = [0, 0, 0];
      for (var k = 0; k < 5; k++) { acc[0] += accents[k][0] * w[k]; acc[1] += accents[k][1] * w[k]; acc[2] += accents[k][2] * w[k]; }
      var merge = c === 4 ? sm(u * 1.15) : c === 3 ? nx * 0.15 : 0;
      var toward = w[0];
      var speed = 1.6 + w[2] * 2.2 + w[4] * 3.2;
      var still = reduce ? 0 : 1;
      var dirK = 1 - 1.8 * sm((toward - 0.2) / 0.6);
      var sy = window.scrollY;
      var v = Math.abs(sy - lastSY) / Math.max(dt, 0.001); lastSY = sy;
      vScroll += (Math.min(v, 4000) - vScroll) * (1 - Math.exp(-dt / 0.25));
      var boost = reduce ? 0 : Math.min(2.5, vScroll * 0.0025);
      speed += boost;
      flow += dt * speed * still * dirK;
      smx += (mx - smx) * 0.05; smy += (my - smy) * 0.05;
      var tH = 0.15 + w[1] * 0.02 + w[2] * 0.035 + w[3] * 0.03 + w[4] * 0.01;
      var tX = w[1] * 30 + w[2] * 50 - w[3] * 25;
      var tF = 1 + st.p * 0.12;
      var kc = reduce ? 1 : 1 - Math.exp(-dt * 4);
      camH += (tH - camH) * kc; camX += (tX - camX) * kc; camF += (tF - camF) * kc;
      var sway = reduce ? 0 : Math.sin(t * 0.7) * 0.006;
      var cx = W * (W > 900 ? 0.64 : 0.5) + smx * 40 + camX, hy = H * (camH + sway + smy * 0.03), F = H * 1.25 * camF;
      if (!stageRect) measureStage();
      ctx.clearRect(0, 0, W, H);
      var g = ctx.createRadialGradient(cx, hy, 0, cx, hy, Math.max(W, H) * 0.55);
      g.addColorStop(0, rgba(acc, 0.075)); g.addColorStop(0.4, rgba(acc, 0.018)); g.addColorStop(1, "rgba(0,0,0,0)");
      ctx.fillStyle = g; ctx.fillRect(0, 0, W, H);
      if (stageRect) {
        var scx = stageRect.l + stageRect.w / 2, scy = stageRect.t + stageRect.h * 0.46 + 215;
        var sg2 = ctx.createRadialGradient(scx, scy, 0, scx, scy, 330);
        sg2.addColorStop(0, "rgba(0,0,0,.45)"); sg2.addColorStop(1, "rgba(0,0,0,0)");
        ctx.save(); ctx.translate(scx, scy); ctx.scale(1, 0.16); ctx.translate(-scx, -scy);
        ctx.fillStyle = sg2; ctx.beginPath(); ctx.arc(scx, scy, 330, 0, 6.283); ctx.fill();
        var bl = ctx.createRadialGradient(scx, scy, 0, scx, scy, 420);
        bl.addColorStop(0, rgba(acc, 0.07)); bl.addColorStop(1, "rgba(0,0,0,0)");
        ctx.fillStyle = bl; ctx.beginPath(); ctx.arc(scx, scy, 420, 0, 6.283); ctx.fill();
        ctx.restore();
      }
      if (!reduce && my * H + H / 2 > H * 0.3) {
        var px0 = (mx + 0.5) * W, py0 = (my + 0.5) * H;
        var pg = ctx.createRadialGradient(px0, py0, 0, px0, py0, 180);
        pg.addColorStop(0, rgba(acc, 0.05)); pg.addColorStop(1, "rgba(0,0,0,0)");
        ctx.fillStyle = pg; ctx.fillRect(px0 - 180, py0 - 180, 360, 360);
      }
      for (var si = 0; si < stars.length; si++) {
        var sr = stars[si];
        var sxp = sr.x * W + smx * -18 * (1 - sr.y), syp = sr.y * hy * 0.96 + smy * -8;
        var tw = 0.35 + 0.65 * (0.5 + 0.5 * Math.sin(t * sr.sp + sr.ph)) * still + (1 - still) * 0.5;
        ctx.fillStyle = rgba(si % 9 === 0 ? acc : [226, 232, 244], tw * 0.55 * (0.4 + 0.6 * (1 - sr.y)));
        ctx.fillRect(sxp, syp, sr.r, sr.r);
      }
      streakT = 99;
      if (streakT <= 0) { streakT = rnd(2.5, 6); streaks.push({ x: rnd(0.1, 0.9) * W, y: rnd(0.05, 0.7) * hy, a: 0, life: 0 }); }
      for (var sk = streaks.length - 1; sk >= 0; sk--) {
        var st2 = streaks[sk];
        st2.life += dt;
        var k2 = st2.life / 0.9;
        if (k2 >= 1) { streaks.splice(sk, 1); continue; }
        var len = 90 * Math.sin(Math.PI * k2), hx = st2.x - k2 * 220, hy2 = st2.y + k2 * 70;
        var sg = ctx.createLinearGradient(hx, hy2, hx + len, hy2 - len * 0.32);
        sg.addColorStop(0, rgba([235, 240, 250], 0.7 * Math.sin(Math.PI * k2))); sg.addColorStop(1, "rgba(235,240,250,0)");
        ctx.strokeStyle = sg; ctx.lineWidth = 1.2;
        ctx.beginPath(); ctx.moveTo(hx, hy2); ctx.lineTo(hx + len, hy2 - len * 0.32); ctx.stroke();
      }
      function laneX(i, z) {
        var x0 = (i - (LANES - 1) / 2) * SP;
        var wave = Math.sin(z * 0.22 + t * 0.35 * still + i * 1.7) * 0.06 * (1 - merge);
        var conv = merge * sm((z - 1.5) / 9);
        return (x0 + wave) * (1 - conv);
      }
      function proj(x, z) { return [cx + (x / z) * F, hy + (1 / z) * F * 0.62]; }
      function fade(z) { return clamp((z - ZN) / 1.2, 0, 1) * clamp(1 - (z - 6) / (ZF - 6), 0, 1); }
      var tieStep = 1.6;
      var dir = 1;
      for (var tz = ZN + (((-flow * dir) % tieStep) + tieStep) % tieStep; tz < ZF; tz += tieStep) {
        var a = fade(tz) * 0.08 * (1 - merge * 0.6);
        if (a < 0.004) continue;
        var l = proj(laneX(0, tz) - 0.3, tz), r = proj(laneX(LANES - 1, tz) + 0.3, tz);
        var pz = 3 + ((t * 9) % 40);
        var pulse = reduce ? 0 : Math.exp(-Math.pow(tz - pz, 2) / 3) * fade(tz);
        ctx.strokeStyle = pulse > 0.02 ? rgba(mix([232, 234, 240], acc, Math.min(1, pulse * 1.5)), a + pulse * 0.22) : "rgba(232,234,240," + a.toFixed(3) + ")";
        ctx.lineWidth = 1;
        ctx.beginPath(); ctx.moveTo(l[0], l[1]); ctx.lineTo(r[0], r[1]); ctx.stroke();
      }
      if (c !== lastChap) { if (lastChap >= 0 && !reduce) waves.push({ t: 0, col: accents[c] }); lastChap = c; }
      for (var wv = waves.length - 1; wv >= 0; wv--) {
        var WV = waves[wv];
        WV.t += dt / 1.5;
        if (WV.t >= 1) { waves.splice(wv, 1); continue; }
        var wr = 0.5 + WV.t * 26, wz0 = 3.2, wx0 = laneX(HERO, wz0);
        ctx.strokeStyle = rgba(WV.col, (1 - WV.t) * 0.55);
        ctx.lineWidth = 1.6;
        ctx.beginPath();
        var started = false;
        for (var wa = 0; wa <= 64; wa++) {
          var ang = wa / 64 * 6.2832, wz = wz0 + Math.sin(ang) * wr, wx = wx0 + Math.cos(ang) * wr;
          if (wz < ZN + 0.05 || wz > ZF) { started = false; continue; }
          var wp = proj(wx, wz);
          if (!started) { ctx.moveTo(wp[0], wp[1]); started = true; } else ctx.lineTo(wp[0], wp[1]);
        }
        ctx.stroke();
      }
      packetAcc += dt * (5 + w[2] * 14 + boost * 6) * still;
      while (packetAcc >= 1) { packetAcc -= 1; packets.push({ lane: Math.floor(Math.random() * LANES), z: rnd(ZN + 0.4, 3), v: rnd(9, 16) }); }
      for (var pk = packets.length - 1; pk >= 0; pk--) {
        var PK = packets[pk];
        PK.z += PK.v * dt * (1 + boost * 0.5);
        if (PK.z > ZF - 4) { packets.splice(pk, 1); continue; }
        var pa = proj(laneX(PK.lane, PK.z), PK.z), pb = proj(laneX(PK.lane, PK.z + 1.4), PK.z + 1.4);
        var pcol = agentLanes[PK.lane] && w[2] > 0.3 ? accents[2] : acc;
        var pg2 = ctx.createLinearGradient(pa[0], pa[1], pb[0], pb[1]);
        pg2.addColorStop(0, rgba(pcol, 0)); pg2.addColorStop(1, rgba(pcol, 0.75 * fade(PK.z)));
        ctx.strokeStyle = pg2; ctx.lineWidth = Math.max(1, 2.2 / PK.z * 1.6);
        ctx.beginPath(); ctx.moveTo(pa[0], pa[1]); ctx.lineTo(pb[0], pb[1]); ctx.stroke();
      }
      var scanZ = ZF - ((t * 7) % (ZF - ZN));
      var checkZ = 7;
      var mainLane = Math.floor(LANES / 2);
      for (var i = 0; i < LANES; i++) {
        var agentLane = agentLanes[i] ? w[2] : 0;
        var isMain = i === mainLane;
        var prev = null;
        for (var s = 0; s <= SEG; s++) {
          var z = ZN + Math.pow(s / SEG, 1.6) * (ZF - ZN);
          var p = proj(laneX(i, z), z);
          if (prev) {
            var nearK = clamp(1 - (z - 4) / 8, 0, 1);
            var a2 = fade(z) * (0.15 + agentLane * 0.5 + (isMain ? merge * 0.6 * nearK : 0)) * (isMain ? 1 : 1 - merge * 0.5 * (1 - nearK));
            var col = [200, 205, 215];
            if (agentLane > 0) col = mix(col, accents[2], agentLane);
            if (w[1] > 0) { var band = Math.max(0, 1 - Math.abs(z - scanZ) / 1.6) * w[1]; if (band > 0) { col = mix(col, accents[1], band); a2 += band * 0.55; } }
            if (w[3] > 0 && z > checkZ) col = mix(col, accents[3], w[3] * 0.8);
            if (merge > 0 && isMain) col = mix(col, accents[4], merge);
            ctx.strokeStyle = rgba(col, Math.min(0.9, a2));
            ctx.lineWidth = Math.max(0.6, Math.min(2.4, 2.4 / z)) * (isMain ? 1 + merge * 1.2 * nearK : 1);
            ctx.beginPath(); ctx.moveTo(prev[0], prev[1]); ctx.lineTo(p[0], p[1]); ctx.stroke();
          }
          prev = p;
        }
      }
      if (w[3] > 0.02) {
        var cl = proj(laneX(0, checkZ) - 0.4, checkZ), cr = proj(laneX(LANES - 1, checkZ) + 0.4, checkZ);
        ctx.strokeStyle = rgba(accents[3], 0.55 * w[3]); ctx.lineWidth = 2;
        
        ctx.beginPath(); ctx.moveTo(cl[0], cl[1]); ctx.lineTo(cr[0], cr[1]); ctx.stroke();
        ctx.strokeStyle = rgba(accents[3], 0.15 * w[3]); ctx.lineWidth = 6;
        ctx.beginPath(); ctx.moveTo(cl[0], cl[1]); ctx.lineTo(cr[0], cr[1]); ctx.stroke();
      }
      var heroCol = mix(mix(accents[0], accents[1], w[1]), accents[2], w[2]);
      heroCol = mix(heroCol, accents[3], w[3] + w[4]);
      var hPrev = null;
      for (var hs = 0; hs <= 30; hs++) {
        var hz = 0.8 + Math.pow(hs / 30, 1.5) * 34;
        var hp = proj(laneX(HERO, hz), hz);
        if (hPrev) {
          ctx.strokeStyle = rgba(heroCol, fade(hz) * 0.55 * (1 - merge * 0.85 * clamp((hz - 5) / 6, 0, 1)));
          ctx.lineWidth = Math.max(1, Math.min(3.2, 3.6 / hz));
          ctx.beginPath(); ctx.moveTo(hPrev[0], hPrev[1]); ctx.lineTo(hp[0], hp[1]); ctx.stroke();
        }
        hPrev = hp;
      }
      function laneBox(z, col, label, alpha, lift) {
        var p = proj(laneX(HERO, z), z);
        var bw = 0.42 * F / z, bh = bw * 0.42;
        p[1] -= (lift || 0);
        ctx.fillStyle = rgba(col, 0.22 * alpha); ctx.strokeStyle = rgba(col, 0.9 * alpha); ctx.lineWidth = 1.2;
        ctx.beginPath();
        if (ctx.roundRect) ctx.roundRect(p[0] - bw / 2, p[1] - bh, bw, bh, Math.min(5, bw * 0.08)); else ctx.rect(p[0] - bw / 2, p[1] - bh, bw, bh);
        ctx.fill(); ctx.stroke();
        if (label && bw > 30) {
          ctx.fillStyle = rgba(col, alpha); ctx.font = "700 " + Math.min(14, bw * 0.2).toFixed(1) + "px ui-monospace,SFMono-Regular,Menlo,monospace";
          ctx.textAlign = "center"; ctx.textBaseline = "middle"; ctx.fillText(label, p[0], p[1] - bh / 2);
        }
        return p;
      }
      if (w[0] > 0.02) laneBox(30 - sm(u) * 24, accents[0], "#482", w[0]);
      if (w[1] > 0.02) {
        laneBox(6, accents[1], "#482", w[1]);
        for (var pin = 0; pin < 3; pin++) {
          var pk = c === 1 ? sm(seg(u, 0.2 + pin * 0.12, 0.35 + pin * 0.12)) : (c > 1 ? 1 : 0);
          if (pk <= 0) continue;
          var pz = 3.2 + pin * 1.6, pp2 = proj(laneX(HERO, pz), pz), ps = 7 / pz;
          ctx.fillStyle = rgba(accents[1], 0.85 * pk * w[1]);
          ctx.beginPath(); ctx.moveTo(pp2[0], pp2[1] - ps * 2.6 - (1 - pk) * 20); ctx.lineTo(pp2[0] + ps, pp2[1] - ps * 1.6 - (1 - pk) * 20); ctx.lineTo(pp2[0], pp2[1] - ps * 0.6 - (1 - pk) * 20); ctx.lineTo(pp2[0] - ps, pp2[1] - ps * 1.6 - (1 - pk) * 20); ctx.closePath(); ctx.fill();
        }
        if (c === 1 && u > 0.55) {
          var rk2 = ((t * 0.6) % 1), rz = 5, rp2 = proj(laneX(HERO, rz), rz), rr2 = (0.2 + rk2 * 1.6) * F / rz;
          ctx.strokeStyle = rgba(accents[1], (1 - rk2) * 0.5 * w[1]); ctx.lineWidth = 1.2;
          ctx.beginPath(); ctx.ellipse(rp2[0], rp2[1], rr2, rr2 * 0.22, 0, 0, 6.283); ctx.stroke();
        }
      }
      if (w[2] > 0.02) {
        laneBox(6, accents[2], "#482", w[2]);
        var head = (t * 0.35) % 1, hz2 = 6 - head * 4.5;
        var hpA = proj(laneX(HERO, hz2 + 1.2), hz2 + 1.2), hpB = proj(laneX(HERO, hz2), hz2);
        var lg = ctx.createLinearGradient(hpA[0], hpA[1], hpB[0], hpB[1]);
        lg.addColorStop(0, rgba(accents[2], 0)); lg.addColorStop(1, rgba(accents[2], 0.9 * w[2]));
        ctx.strokeStyle = lg; ctx.lineWidth = 3;
        ctx.beginPath(); ctx.moveTo(hpA[0], hpA[1]); ctx.lineTo(hpB[0], hpB[1]); ctx.stroke();
        for (var bd = 0; bd < st.tasks; bd++) {
          var bz = 4.6 - bd * 0.8, bp = proj(laneX(HERO, bz), bz), br = Math.min(9, 9 / bz);
          ctx.fillStyle = rgba(accents[2], 0.95 * w[2]);
          ctx.beginPath(); ctx.arc(bp[0], bp[1] - br, br, 0, 6.283); ctx.fill();
          ctx.strokeStyle = "rgba(11,12,15,.9)"; ctx.lineWidth = 1.5; ctx.stroke();
        }
      }
      if (w[3] > 0.02) {
        laneBox(checkZ + 3, accents[3], "#482", w[3]);
        for (var ci = 0; ci < 4; ci++) {
          var ckk = st.ck[ci] || 0;
          var cz = 1.6 + ckk * (checkZ + 1.4), cpp = proj(laneX(HERO, cz), cz), cr2 = Math.min(6, 6 / cz) + 1;
          var pass = cz > checkZ;
          ctx.fillStyle = rgba(pass ? accents[3] : accents[1], 0.95 * w[3]);
          ctx.beginPath(); ctx.arc(cpp[0], cpp[1] - cr2, cr2, 0, 6.283); ctx.fill();
        }
      }
      rippleT -= dt * still * (1 + w[0] * 2.5);
      if (rippleT <= 0) { rippleT = rnd(0.25, 0.7); ripples.push({ lane: Math.floor(Math.random() * LANES), z: rnd(1.4, 9), life: 0 }); }
      for (var rp = ripples.length - 1; rp >= 0; rp--) {
        var R = ripples[rp];
        R.life += dt;
        var rk = R.life / 1.6;
        if (rk >= 1) { ripples.splice(rp, 1); continue; }
        var rc = proj(laneX(R.lane, R.z), R.z);
        var rad = (0.08 + rk * 0.5) * F / R.z;
        ctx.strokeStyle = rgba(acc, (1 - rk) * 0.5 * fade(R.z));
        ctx.lineWidth = 1;
        ctx.beginPath(); ctx.ellipse(rc[0], rc[1], rad, rad * 0.28, 0, 0, 6.283); ctx.stroke();
      }
      boxes.sort(function (a, b) { return b.z - a.z; });
      for (var bi = 0; bi < boxes.length; bi++) {
        var bx = boxes[bi];
        bx.z += bx.s * speed * 0.55 * still * dirK * dt;
        if (bx.z > ZF) bx.z = ZN + rnd(0.2, 2.5);
        if (bx.z < ZN + 0.3) bx.z = ZF - rnd(0, 6);
        var bf = fade(bx.z) * (1 - merge * 0.9);
        if (bf < 0.02) continue;
        var bc = proj(laneX(bx.lane, bx.z), bx.z);
        var bw = 0.34 * F / bx.z, bh = bw * 0.42;
        bc[1] -= still * (1 + Math.sin(t * 1.6 + bx.n) ) * Math.min(2, bw * 0.03);
        if (bw < 3) continue;
        if (W > 900 && bc[0] < W * 0.44 && bc[1] > hy + 30) continue;
        var bcol = bx.c;
        if (w[3] > 0) bcol = mix(bcol, bx.z > checkZ ? accents[3] : accents[1], w[3] * 0.7);
        if (w[4] > 0) bcol = mix(bcol, accents[4], w[4] * 0.6);
        ctx.fillStyle = rgba(bcol, 0.16 * bf);
        ctx.strokeStyle = rgba(bcol, 0.75 * bf);
        ctx.lineWidth = 1;
        ctx.beginPath();
        if (ctx.roundRect) ctx.roundRect(bc[0] - bw / 2, bc[1] - bh, bw, bh, Math.min(4, bw * 0.08)); else ctx.rect(bc[0] - bw / 2, bc[1] - bh, bw, bh);
        ctx.fill(); ctx.stroke();
        if (w[3] > 0.2 && bx.z > checkZ && bw > 14) {
          var tx = bc[0] + bw / 2 - bh * 0.45, ty = bc[1] - bh * 0.5, ts = bh * 0.22;
          ctx.strokeStyle = rgba(accents[3], bf * w[3]); ctx.lineWidth = 1.4;
          ctx.beginPath(); ctx.moveTo(tx - ts, ty); ctx.lineTo(tx - ts * 0.3, ty + ts * 0.7); ctx.lineTo(tx + ts, ty - ts * 0.7); ctx.stroke();
        }
        if (bw > 46) {
          ctx.fillStyle = rgba(bcol, 0.9 * bf);
          ctx.font = "600 " + Math.min(13, bw * 0.17).toFixed(1) + "px ui-monospace,SFMono-Regular,Menlo,monospace";
          ctx.textAlign = "center"; ctx.textBaseline = "middle";
          ctx.fillText("#" + bx.n, bc[0], bc[1] - bh / 2);
        }
      }
      sparkAcc += dt * 140 * w[2] * still;
      if (sparkAcc >= 1) {
        for (var sp2 = 0; sp2 < Math.floor(sparkAcc); sp2++) {
          var lanes2 = [13, 15, 18, 21], ln = lanes2[Math.floor(Math.random() * 4)], zz = rnd(1.2, 8);
          var p0 = proj(laneX(ln, zz), zz);
          sparks.push({ x: p0[0], y: p0[1], vx: rnd(-30, 30), vy: rnd(-90, -30), life: 0, max: rnd(0.4, 0.9) });
        }
        sparkAcc -= Math.floor(sparkAcc);
      }
      for (var sp3 = sparks.length - 1; sp3 >= 0; sp3--) {
        var S = sparks[sp3];
        S.life += dt;
        if (S.life > S.max) { sparks.splice(sp3, 1); continue; }
        S.x += S.vx * dt; S.y += S.vy * dt; S.vy += 120 * dt;
        ctx.fillStyle = rgba(accents[2], (1 - S.life / S.max) * 0.85 * w[2]);
        ctx.fillRect(S.x, S.y, 1.6, 1.6);
      }
      for (var fb = 0; fb < fgBoxes.length; fb++) {
        var B2 = fgBoxes[fb];
        var fz = B2.z + Math.sin(t * 0.12 * B2.s + B2.ph) * 0.03 * still;
        var fx = B2.x * (1 - merge * 0.3) + Math.sin(t * 0.09 + B2.ph) * 0.05 * still;
        var fp = proj(fx, fz);
        if (fp[1] < H * 0.74 || fp[1] > H * 0.97 || (fp[0] < W * 0.46 && W > 900)) continue;
        if (capRect && fp[0] + 140 > capRect.l && fp[0] - 140 < capRect.r && fp[1] > capRect.t - 60 && fp[1] - 70 < capRect.b + 40) continue;
        var fw = 0.14 * F / fz, fh = fw * 0.42;
        fp[1] -= still * (1.5 + Math.sin(t * 1.3 + B2.ph) * 1.5);
        var fcol = mix(B2.c, accents[3], w[3] * 0.6 + w[4] * 0.8);
        var fa2 = 0.28 * (1 - merge * 0.5);
        ctx.fillStyle = rgba(fcol, 0.07 * fa2 / 0.28); ctx.strokeStyle = rgba(fcol, fa2); ctx.lineWidth = 1.2;
        ctx.beginPath();
        if (ctx.roundRect) ctx.roundRect(fp[0] - fw / 2, fp[1] - fh, fw, fh, 8); else ctx.rect(fp[0] - fw / 2, fp[1] - fh, fw, fh);
        ctx.fill(); ctx.stroke();
        ctx.fillStyle = rgba(B2.av, fa2 * 1.6);
        ctx.beginPath(); ctx.arc(fp[0] - fw / 2 + fh * 0.32, fp[1] - fh / 2, fh * 0.16, 0, 6.283); ctx.fill();
        ctx.fillStyle = rgba(fcol, fa2 * 2.4);
        ctx.font = "700 " + Math.min(18, fh * 0.26).toFixed(1) + "px ui-monospace,SFMono-Regular,Menlo,monospace";
        ctx.textAlign = "left"; ctx.textBaseline = "middle";
        ctx.fillText("#" + B2.n, fp[0] - fw / 2 + fh * 0.6, fp[1] - fh / 2);
        ctx.strokeStyle = rgba(fcol, fa2 * 0.8);
        ctx.beginPath(); ctx.moveTo(fp[0] - fw / 2 + fh * 0.12, fp[1] + 3); ctx.lineTo(fp[0] + fw / 2 - fh * 0.12, fp[1] + 3); ctx.stroke();
      }
      if (st.arrived > prevArrived && c === 0 && stageRect && !reduce) {
        for (var na = prevArrived; na < st.arrived; na++) {
          var fromZ = 14, from = proj(laneX(HERO, fromZ), fromZ);
          var fit = Math.min(1, (stageRect.w - 24) / 560);
          var rx = stageRect.l + stageRect.w / 2 - 270 * fit + 95 * fit, ry = stageRect.t + stageRect.h * 0.46 - 190 * fit + (95 + na * 58) * fit;
          flights.push({ x0: from[0], y0: from[1], x1: rx, y1: ry, t: 0, n: [482, 479, 476][na] || 482, c: [accents[0], [125, 211, 252], [208, 139, 198]][na] || accents[0] });
        }
      }
      prevArrived = st.arrived;
      for (var fl = flights.length - 1; fl >= 0; fl--) {
        var FL = flights[fl];
        FL.t += dt / 0.7;
        if (FL.t >= 1) { rings.push({ x: FL.x1, y: FL.y1 + 18, t: 0, c: FL.c }); flights.splice(fl, 1); continue; }
        var e2 = 1 - Math.pow(1 - FL.t, 3);
        var qx = FL.x0 + (FL.x1 - FL.x0) * e2, qy = FL.y0 + (FL.y1 - FL.y0) * e2 - Math.sin(Math.PI * e2) * 90;
        var qs = 0.3 + 0.7 * e2, qw = 120 * qs, qh = 42 * qs;
        ctx.fillStyle = rgba(FL.c, 0.18); ctx.strokeStyle = rgba(FL.c, 0.9 * (1 - FL.t * 0.6)); ctx.lineWidth = 1.4;
        ctx.beginPath();
        if (ctx.roundRect) ctx.roundRect(qx - qw / 2, qy - qh / 2, qw, qh, 7); else ctx.rect(qx - qw / 2, qy - qh / 2, qw, qh);
        ctx.fill(); ctx.stroke();
        ctx.fillStyle = rgba(FL.c, 1 - FL.t * 0.5); ctx.font = "700 " + (13 * qs).toFixed(1) + "px ui-monospace,Menlo,monospace";
        ctx.textAlign = "center"; ctx.textBaseline = "middle"; ctx.fillText("#" + FL.n, qx, qy);
      }
      if (st.count !== prevCount) {
        if (prevCount >= 0 && stageRect && !reduce) rings.push({ x: stageRect.l + stageRect.w / 2 + 270 * Math.min(1, (stageRect.w - 24) / 560), y: stageRect.t + stageRect.h * 0.46 - 150, t: 0, c: accents[2] });
        prevCount = st.count;
      }
      for (var rg = rings.length - 1; rg >= 0; rg--) {
        var RG = rings[rg];
        RG.t += dt / 0.9;
        if (RG.t >= 1) { rings.splice(rg, 1); continue; }
        var rrad = 10 + RG.t * 70;
        ctx.strokeStyle = rgba(RG.c, (1 - RG.t) * 0.6); ctx.lineWidth = 1.5;
        ctx.beginPath(); ctx.ellipse(RG.x, RG.y, rrad, rrad * 0.3, 0, 0, 6.283); ctx.stroke();
      }
      for (var d = 0; d < dots.length; d++) {
        var o = dots[d];
        var ag = agentLanes[o.lane] ? w[2] : 0;
        var vz = o.s * speed * (1 + ag * 1.5) * still * dirK;
        o.z += vz * dt;
        if (o.z > ZF) { o.z = ZN + rnd(0, 2); o.px = null; }
        if (o.z < ZN) { o.z = ZF - rnd(0, 4); o.px = null; }
        var pp = proj(laneX(o.lane, o.z), o.z);
        var fa = fade(o.z);
        if (fa <= 0.01) { o.px = null; continue; }
        var dc = [225, 230, 238];
        if (w[0] > 0) dc = mix(dc, accents[0], w[0] * 0.7);
        if (w[1] > 0) dc = mix(dc, accents[1], w[1] * Math.max(0, 1 - Math.abs(o.z - scanZ) / 2));
        if (ag > 0) dc = mix(dc, accents[2], ag);
        if (w[3] > 0) dc = mix(dc, o.z > checkZ ? accents[3] : accents[1], w[3] * 0.85);
        if (w[4] > 0) dc = mix(dc, accents[4], w[4] * 0.75);
        var rr = Math.max(0.9, Math.min(5, 7 / o.z));
        if (o.px !== null && (ag > 0.1 || w[4] > 0.1 || boost > 0.4)) {
          ctx.strokeStyle = rgba(dc, fa * 0.45); ctx.lineWidth = rr * 0.9;
          ctx.beginPath(); ctx.moveTo(o.px, o.py); ctx.lineTo(pp[0], pp[1]); ctx.stroke();
        }
        ctx.fillStyle = rgba(dc, fa * 0.95);
        ctx.beginPath(); ctx.arc(pp[0], pp[1], rr, 0, 6.283); ctx.fill();
        o.px = pp[0]; o.py = pp[1];
      }
      if (stageRect) {
        var fit2 = Math.min(1, (stageRect.w - 24) / 560);
        var rx0 = stageRect.l + stageRect.w / 2 - 285 * fit2, rw = 570 * fit2, ry0 = stageRect.t + stageRect.h * 0.46 + 200 * fit2;
        var rg2 = ctx.createLinearGradient(0, ry0, 0, ry0 + 150);
        rg2.addColorStop(0, rgba(acc, 0.07)); rg2.addColorStop(1, rgba(acc, 0));
        ctx.fillStyle = rg2; ctx.fillRect(rx0, ry0, rw, 150);
        ctx.strokeStyle = rgba([232, 234, 240], 0.05); ctx.lineWidth = 1;
        ctx.beginPath(); ctx.moveTo(rx0 + 8, ry0 + 4); ctx.lineTo(rx0 + rw - 8, ry0 + 4); ctx.stroke();
        for (var rl = 1; rl < 5; rl++) { ctx.strokeStyle = rgba([232, 234, 240], 0.03 / rl); ctx.beginPath(); ctx.moveTo(rx0 + 20 + rl * 6, ry0 + 4 + rl * 14); ctx.lineTo(rx0 + rw * 0.33, ry0 + 4 + rl * 14); ctx.stroke(); }
      }
      var fog = ctx.createLinearGradient(0, hy - 50, 0, hy + 70);
      fog.addColorStop(0, "rgba(11,12,15,0)"); fog.addColorStop(0.5, rgba(mix([30, 34, 42], acc, 0.25), 0.35)); fog.addColorStop(1, "rgba(11,12,15,0)");
      ctx.fillStyle = fog; ctx.fillRect(0, hy - 50, W, 120);
      var vg = ctx.createRadialGradient(W * 0.6, H * 0.5, Math.min(W, H) * 0.5, W * 0.6, H * 0.5, Math.max(W, H) * 0.9);
      vg.addColorStop(0, "rgba(11,12,15,0)"); vg.addColorStop(1, "rgba(11,12,15,.38)");
      ctx.fillStyle = vg; ctx.fillRect(0, 0, W, H);
      if (!reduce) requestAnimationFrame(draw);
    }
    if (reduce) window.addEventListener("scroll", function () { if (visible) requestAnimationFrame(draw); }, { passive: true });
  })();

  function logoSVG(k) {
    return '<svg class="lgd" viewBox="100 100 824 824" aria-hidden="true"><defs>' +
      '<linearGradient id="lg-bg' + k + '" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#26324A"/><stop offset="1" stop-color="#030712"/></linearGradient>' +
      '<linearGradient id="lg-h' + k + '" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#FB7185"/><stop offset="1" stop-color="#D61F4E"/></linearGradient>' +
      '<linearGradient id="lg-b1' + k + '" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#A78BFA"/><stop offset="1" stop-color="#C4B5FD"/></linearGradient>' +
      '<linearGradient id="lg-b2' + k + '" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#38BDF8"/><stop offset="1" stop-color="#7DD3FC"/></linearGradient>' +
      '<clipPath id="lg-sq' + k + '"><rect x="100" y="100" width="824" height="824" rx="185"/></clipPath></defs>' +
      '<rect class="lg-bg" x="100" y="100" width="824" height="824" rx="185" fill="url(#lg-bg' + k + ')"/>' +
      '<g clip-path="url(#lg-sq' + k + ')">' +
      '<path class="lg-c" pathLength="1" d="M206 500 C392 500 420 636 520 636" stroke="url(#lg-b1' + k + ')"/>' +
      '<path class="lg-c lg-c2" pathLength="1" d="M206 772 C392 772 420 636 520 636" stroke="url(#lg-b2' + k + ')"/>' +
      '<circle class="lg-n" cx="206" cy="500" r="34" fill="#0B1222" stroke="#A78BFA" stroke-width="18"/>' +
      '<circle class="lg-n lg-n2" cx="206" cy="772" r="34" fill="#0B1222" stroke="#38BDF8" stroke-width="18"/>' +
      '<g class="lg-ship"><g class="lg-bob">' +
      '<rect x="702" y="392" width="40" height="86" rx="8" fill="#E2E8F0"/><rect x="702" y="392" width="40" height="20" rx="6" fill="#FB7185"/>' +
      '<rect x="584" y="462" width="176" height="104" rx="16" fill="#F8FAFC"/><rect x="584" y="540" width="176" height="26" fill="#E2E8F0"/>' +
      '<rect x="610" y="488" width="38" height="34" rx="8" fill="#1E293B"/><rect x="664" y="488" width="38" height="34" rx="8" fill="#1E293B"/>' +
      '<path d="M470 566 L866 566 L800 728 L540 728 Z" fill="url(#lg-h' + k + ')"/><path d="M470 566 L866 566 L857 590 L480 590 Z" fill="#FECDD3"/>' +
      '<circle cx="770" cy="642" r="15" fill="#FFE4E6" opacity=".9"/></g></g>' +
      '<path class="lg-w" pathLength="1" d="M560 786 C620 770 660 802 720 786 S820 770 870 786" stroke="#7DD3FC" stroke-opacity=".45" stroke-width="12"/>' +
      '<path class="lg-w lg-w2" pathLength="1" d="M600 836 C650 822 690 848 740 836 S820 822 850 836" stroke="#7DD3FC" stroke-opacity=".25" stroke-width="10"/>' +
      '</g><rect x="101.5" y="101.5" width="821" height="821" rx="184" fill="none" stroke="#FFFFFF" stroke-opacity=".10" stroke-width="3"/></svg>';
  }
  $$("[data-logo]").forEach(function (host, i) {
    host.innerHTML = logoSVG(i);
    if (reduce || !("IntersectionObserver" in window)) { host.classList.add("is-drawn"); return; }
    var lio = new IntersectionObserver(function (es) {
      if (es[0].isIntersecting) { setTimeout(function () { host.classList.add("is-drawn"); }, 150); lio.disconnect(); }
    }, { threshold: 0.6 });
    lio.observe(host);
  });

  var aw = $("[data-aw]");
  if (aw) (function () {
    var steps = $$("[data-step]", aw), stream = $("[data-aw-stream]", aw);
    var state = $("[data-aw-state]", aw), live = $("[data-aw-live]", aw);
    var working = $("[data-aw-working]", aw), wtext = $("[data-aw-wtext]", aw), secs = $("[data-aw-secs]", aw);
    var input = $("[data-aw-input]", aw), ask = $("[data-aw-ask]", aw), allow = $("[data-aw-allow]", aw);
    var timers = [], secT = 0, t0 = 0, running = false;
    var Q = "Also log every retry attempt";
    function at(ms, fn) { timers.push(setTimeout(fn, reduce ? 0 : ms)); }
    function show(i) { steps[i].classList.add("is-in"); }
    function setWorking(on, label) {
      working.classList.toggle("is-done", !on);
      wtext.textContent = label;
      state.classList.toggle("is-done", !on);
      state.lastChild.textContent = on ? "Working" : "Done";
      live.classList.toggle("off", !on);
      clearInterval(secT);
      if (on) { t0 = Date.now(); secs.textContent = "0s"; secT = setInterval(function () { secs.textContent = Math.round((Date.now() - t0) / 1000) + "s"; }, 500); }
    }
    function reset() {
      timers.forEach(clearTimeout); timers = []; clearInterval(secT);
      steps.forEach(function (s) { s.classList.remove("is-in"); });
      ask.classList.remove("is-ok"); allow.classList.remove("is-press");
      input.textContent = "Message will be queued…"; input.classList.remove("is-typed", "is-queued");
    }
    function play() {
      reset();
      setWorking(true, "Working…");
      at(200, function () { show(0); });
      at(1000, function () { show(1); });
      at(1900, function () { show(2); });
      at(2900, function () { show(3); });
      at(3900, function () { show(4); });
      at(4300, function () {
        var k = 0;
        input.classList.add("is-typed");
        (function type() { input.textContent = Q.slice(0, ++k); if (k < Q.length) at(32, type); else at(250, function () { input.classList.add("is-queued"); }); })();
      });
      at(5300, function () { allow.classList.add("is-press"); });
      at(5550, function () { ask.classList.add("is-ok"); });
      at(6100, function () { show(5); });
      at(6900, function () { show(6); });
      at(7500, function () { setWorking(false, "Done in " + Math.max(1, Math.round((Date.now() - t0) / 1000)) + "s"); });
      at(8300, function () { input.textContent = "Message will be queued…"; input.classList.remove("is-typed", "is-queued"); show(7); setWorking(true, "Working…"); });
      at(13500, play);
    }
    if ("IntersectionObserver" in window) new IntersectionObserver(function (es) {
      var on = es[0].isIntersecting;
      if (on && !running) { running = true; play(); }
      if (!on && running) { running = false; reset(); }
    }, { threshold: 0.35 }).observe(aw);
    else { steps.forEach(function (s) { s.classList.add("is-in"); }); }
  })();

  var relBars = $("[data-rel-bars]");
  if (relBars) (function () {
    function draw(list) {
      var start = new Date("2026-10-13").getTime(), end = Math.max(Date.now() - 864e5 * 0, new Date(list[list.length - 1].d).getTime());
      relBars.innerHTML = list.map(function (r, i) {
        var x = (new Date(r.d).getTime() - start) / (end - start) * 100;
        var major = /\.0$/.test(r.t);
        return '<i class="' + (major ? "mj" : "") + '" style="left:' + clamp(x, 0, 100).toFixed(2) + '%;--i:' + i + '" title="' + esc(r.t) + '"></i>';
      }).join("");
      var lastEl = $("[data-rel-last]");
      if (lastEl) lastEl.textContent = new Date(list[list.length - 1].d).toLocaleDateString("en-US", { month: "short", day: "numeric" });
    }
    var synth = [];
    for (var i = 0; i < 36; i++) synth.push({ d: new Date(new Date("2026-10-13").getTime() + i * (38 / 35) * 864e5).toISOString(), t: i % 6 === 0 ? "2." + (i / 6 + 9) + ".0" : "x" });
    var cached = null;
    try { cached = JSON.parse(sessionStorage.getItem("py-rel-dates") || "null"); } catch (e) {}
    draw(cached || synth);
    if (!cached && window.fetch) fetch("https://api.github.com/repos/pullyard/pullyard/releases?per_page=100").then(function (r) { return r.ok ? r.json() : null; }).then(function (rs) {
      if (!rs || !rs.length) return;
      var list = rs.map(function (r) { return { d: r.published_at, t: (r.tag_name || "").replace(/^v/, "") }; }).filter(function (r) { return r.d; }).reverse();
      try { sessionStorage.setItem("py-rel-dates", JSON.stringify(list)); } catch (e) {}
      draw(list);
    }).catch(function () {});
  })();

  var installSec = $("#install");
  if (installSec && "IntersectionObserver" in window && !reduce) {
    var iio = new IntersectionObserver(function (es) {
      if (!es[0].isIntersecting) return;
      iio.disconnect();
      var panel = $$("[data-os-panel]").filter(function (p) { return !p.hidden; })[0];
      var code = panel && $(".cmd code", panel);
      if (!code) return;
      var full = code.textContent, k = 0;
      code.textContent = "";
      code.classList.add("is-typing");
      (function type() {
        code.textContent = full.slice(0, ++k);
        if (k < full.length) setTimeout(type, 22 + Math.random() * 30); else code.classList.remove("is-typing");
      })();
    }, { threshold: 0.5 });
    iio.observe(installSec);
  }

  var tl = $("[data-tl]");
  if (tl) {
    if (reduce || !("IntersectionObserver" in window)) tl.classList.add("in");
    else { var tio = new IntersectionObserver(function (es) { if (es[0].isIntersecting) { tl.classList.add("in"); tio.disconnect(); } }, { threshold: 0.3 }); tio.observe(tl); }
  }

  var heads = $$(".sec-head h2, .maker h2, .faq h2, .compare h3, .final h2");
  heads.forEach(function (el) {
    if (el.querySelector(".hw")) return;
    var parts = el.innerHTML.split(/(<br\s*\/?>)/i);
    var wi = 0;
    el.innerHTML = parts.map(function (p) {
      if (/^<br/i.test(p)) return p;
      return p.split(/(\s+)/).map(function (w) {
        if (!w.trim()) return w;
        return '<span class="hw"><span style="--wi:' + (wi++) + '">' + w + "</span></span>";
      }).join("");
    }).join("");
    el.classList.add("hsplit");
  });
  if (reduce || !("IntersectionObserver" in window)) heads.forEach(function (el) { el.classList.add("h-in"); });
  else {
    var hio = new IntersectionObserver(function (es) {
      es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("h-in"); hio.unobserve(e.target); } });
    }, { rootMargin: "0px 0px -12% 0px" });
    heads.forEach(function (el) { hio.observe(el); });
  }

  var awSec = $(".aws");
  if (awSec && "IntersectionObserver" in window) {
    new IntersectionObserver(function (es) { root.classList.toggle("mood-agent", es[0].isIntersecting); }, { rootMargin: "-35% 0px -35% 0px" }).observe(awSec);
  }

  var masks = $$(".viz, [data-aw], .maker-by");
  masks.forEach(function (m) { m.classList.add("mask-rv"); });
  if (reduce || !("IntersectionObserver" in window)) masks.forEach(function (m) { m.classList.add("mask-in"); });
  else {
    var mio = new IntersectionObserver(function (es) {
      es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("mask-in"); mio.unobserve(e.target); } });
    }, { rootMargin: "0px 0px -10% 0px" });
    masks.forEach(function (m) { mio.observe(m); });
  }

  var heroSec = $(".hero"), hostsSec = $(".hosts");
  var sheetOn = !reduce && window.matchMedia("(min-width: 1001px)").matches;
  if (sheetOn && heroSec && hostsSec) {
    root.classList.add("sheet-on");
    var placeDesk = function () {
      var wh = deskWrap.offsetHeight;
      deskWrap.style.setProperty("--stick", Math.min(24, window.innerHeight - wh - 8) + "px");
    };
    placeDesk();
    window.addEventListener("resize", placeDesk);
    var sheetTick = function () {
      var r = hostsSec.getBoundingClientRect();
      var k = clamp((window.innerHeight - r.top) / (window.innerHeight * 0.75), 0, 1);
      deskWrap.style.setProperty("--cover", k.toFixed(4));
    };
    window.addEventListener("scroll", function () { requestAnimationFrame(sheetTick); }, { passive: true });
    sheetTick();
  }

  var finalSec2 = $("[data-final]");
  if (finalSec2) (function () {
    var boxes = $$("[data-fbox]", finalSec2), cable = $("[data-fcable]", finalSec2), cta = $(".fcta", finalSec2);
    var dl = downloads[os];
    if (dl) { cta.href = dl.href; $("[data-final-label]", cta).textContent = dl.label; $("use", cta).setAttribute("href", dl.icon); }
    var n = boxes.length;
    function upd() {
      var r = finalSec2.getBoundingClientRect(), range = finalSec2.offsetHeight - window.innerHeight;
      var p = reduce ? 1 : clamp(-r.top / Math.max(1, range), 0, 1);
      var active = -1, activeK = 0;
      boxes.forEach(function (b, i) {
        var a = 0.05 + i * 0.15, k = clamp((p - a) / 0.15, 0, 1);
        var e = k < 1 ? 1 - Math.pow(1 - k, 3) : 1;
        b.style.setProperty("--drop", (1 - e).toFixed(4));
        b.style.opacity = k > 0 ? 1 : 0;
        b.classList.toggle("is-set", k >= 1);
        if (k > 0 && k < 1) { active = i; activeK = e; }
      });
      var loaded = p > 0.05 + (n - 1) * 0.15 + 0.15;
      finalSec2.classList.toggle("is-loaded", loaded);
      var b482 = $("[data-fbox-482]", finalSec2);
      window.__482merged = !!(b482 && b482.classList.contains("is-set"));
      if (loaded && !finalSec2.__seen) { finalSec2.__seen = true; if (window.pyTrack) window.pyTrack("finale-seen", {}); }
      if (active >= 0) {
        var b = boxes[active];
        cable.style.left = (b.offsetLeft + b.offsetWidth / 2) + "px";
        cable.style.height = Math.max(0, b.offsetTop - (1 - activeK) * 160 + 2) + "px";
        cable.style.opacity = 1;
      } else cable.style.opacity = 0;
    }
    window.addEventListener("scroll", function () { requestAnimationFrame(upd); }, { passive: true });
    window.addEventListener("resize", upd);
    upd();
  })();

  if ("IntersectionObserver" in window) {
    var vio = new IntersectionObserver(function (es) { es.forEach(function (e) { e.target.classList.toggle("off", !e.isIntersecting); }); });
    $$(".feat").forEach(function (el) { vio.observe(el); });
  }

  var chip = $("[data-pr-chip]"), chipState = $("[data-chip-state]");
  var chipColors = { requested: "#5bb8ec", changes: "#e8b44c", fixing: "#ee6f5f", pushed: "#5bb8ec", running: "#e8b44c", ready: "#5dbe8a", merged: "#9c8fe0", shipping: "#9c8fe0", shipped: "#5dbe8a" };
  var chipNames = { requested: "Review requested", changes: "Changes requested", fixing: "Agent fixing", pushed: "Re-review requested", running: "Checks running", ready: "Ready to merge", merged: "Merged", shipping: "Merged · on the boat", shipped: "Landed" };
  var lastChip = "";
  function chipTick() {
    if (!chip) return;
    var vh2 = window.innerHeight;
    var hostsR = hostsSec ? hostsSec.getBoundingClientRect() : { top: 0 };
    var tourR = tour.getBoundingClientRect();
    var footR = $(".foot").getBoundingClientRect();
    var show = hostsR.top < vh2 * 0.5 && footR.top > vh2 * 0.9;
    var inTour = tourR.top < vh2 * 0.4 && tourR.bottom > vh2 * 0.6;
    var st = window.__482merged ? "shipped" : tourR.top > vh2 * 0.4 ? "requested" : tourR.bottom > vh2 * 0.6 ? (tourState.state || "requested") : "shipping";
    chip.classList.toggle("is-on", show && !inTour);
    if (st !== lastChip) {
      lastChip = st;
      chipState.textContent = chipNames[st];
      chip.style.setProperty("--pc", chipColors[st]);
      chip.classList.remove("is-bump"); void chip.offsetWidth; chip.classList.add("is-bump");
    }
  }
  window.addEventListener("scroll", function () { requestAnimationFrame(chipTick); }, { passive: true });
  chipTick();

  if ("IntersectionObserver" in window) {
    var reached = {};
    var rio = new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        if (!e.isIntersecting) return;
        var name = e.target.id || e.target.classList[0] || "section";
        if (reached[name]) return;
        reached[name] = 1;
        if (window.pyTrack) window.pyTrack("reach", { section: name });
      });
    }, { threshold: 0.25 });
    $$("main > section, footer").forEach(function (s) { rio.observe(s); });
  }
  var chapReached = -1;
  window.addEventListener("scroll", function () {
    if (current > chapReached) { chapReached = current; if (window.pyTrack) window.pyTrack("tour-chapter", { n: current + 1 }); }
  }, { passive: true });

  var fgrid = $(".feat-grid");
  if (fgrid && window.matchMedia("(hover:hover)").matches && !reduce) {
    var gq = false, gx = 0, gy = 0;
    fgrid.addEventListener("pointermove", function (e) {
      var r = fgrid.getBoundingClientRect(); gx = e.clientX - r.left; gy = e.clientY - r.top;
      if (!gq) { gq = true; requestAnimationFrame(function () { gq = false; fgrid.style.setProperty("--mx", gx + "px"); fgrid.style.setProperty("--my", gy + "px"); fgrid.classList.add("is-lit"); }); }
    });
    fgrid.addEventListener("pointerleave", function () { fgrid.classList.remove("is-lit"); });
  }

  var navLinks = $$(".nav-links a[href^='#']");
  var navMap = {};
  navLinks.forEach(function (a) { navMap[a.getAttribute("href").slice(1)] = a; });
  if ("IntersectionObserver" in window) {
    var nio = new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        var a = navMap[e.target.id];
        if (!a) return;
        if (e.isIntersecting) { navLinks.forEach(function (x) { x.removeAttribute("aria-current"); }); a.setAttribute("aria-current", "true"); }
      });
    }, { rootMargin: "-45% 0px -50% 0px" });
    Object.keys(navMap).forEach(function (id) { var s = document.getElementById(id); if (s) nio.observe(s); });
  }
  function navProgress() {
    var max = document.documentElement.scrollHeight - window.innerHeight;
    nav.style.setProperty("--np", Math.max(0.06, clamp(window.scrollY / Math.max(1, max), 0, 1)).toFixed(4));
  }
  window.addEventListener("scroll", function () { requestAnimationFrame(navProgress); }, { passive: true });
  navProgress();

  var seams = $$(".sec-head");
  if (reduce || !("IntersectionObserver" in window)) seams.forEach(function (s) { s.classList.add("seam-in"); });
  else {
    var sio2 = new IntersectionObserver(function (es) { es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("seam-in"); sio2.unobserve(e.target); } }); }, { rootMargin: "0px 0px -15% 0px" });
    seams.forEach(function (s) { sio2.observe(s); });
  }
})();

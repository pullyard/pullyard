(function () {
  var root = document.documentElement;
  var reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var fine = window.matchMedia("(hover:hover) and (pointer:fine)").matches;
  function $(s, el) { return (el || document).querySelector(s); }
  function $$(s, el) { return Array.prototype.slice.call((el || document).querySelectorAll(s)); }
  function clamp(v, a, b) { return v < a ? a : v > b ? b : v; }
  function eo(t) { return 1 - Math.pow(1 - t, 3); }
  function eio(t) { return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2; }
  var W = innerWidth, H = innerHeight;
  var os = root.getAttribute("data-os") || "other";
  var track = function (n, d) { if (window.pyTrack) window.pyTrack(n, d || {}); };

  function vcmp(a, b) {
    var x = String(a).replace(/^v/, "").split("."), y = String(b).replace(/^v/, "").split(".");
    for (var i = 0; i < 3; i++) { var d = (+x[i] || 0) - (+y[i] || 0); if (d) return d; }
    return 0;
  }
  function gateVersion(tag) {
    $$("[data-min-version]").forEach(function (el) { if (vcmp(tag, el.getAttribute("data-min-version")) >= 0) el.hidden = false; });
    if (!$("[data-min-version][hidden]")) $$("[data-num-alt]").forEach(function (n) { n.textContent = n.getAttribute("data-num-orig") || n.textContent; });
    else $$("[data-num-alt]").forEach(function (n) { n.textContent = n.getAttribute("data-num-alt"); });
    window.dispatchEvent(new Event("resize"));
  }
  if ($("[data-min-version]")) {
    $$("[data-num-alt]").forEach(function (n) { n.setAttribute("data-num-orig", n.textContent); n.textContent = n.getAttribute("data-num-alt"); });
    try {
      var lt = JSON.parse(sessionStorage.getItem("py-latest") || "null");
      if (lt && lt.tag) gateVersion(lt.tag);
      else fetch("https://api.github.com/repos/pullyard/pullyard/releases/latest").then(function (r) { return r.ok ? r.json() : null; }).then(function (r) {
        if (!r || !r.tag_name) return;
        sessionStorage.setItem("py-latest", JSON.stringify({ tag: r.tag_name, date: r.published_at }));
        gateVersion(r.tag_name);
      }).catch(function () {});
    } catch (e) {}
  }

  var downloads = {
    mac: { href: "https://github.com/pullyard/pullyard/releases/latest/download/PullYard.dmg", label: "Download for macOS", icon: "#i-apple", note: "macOS 14.5+, Apple Silicon and Intel." },
    windows: { href: "https://github.com/pullyard/pullyard/releases/latest/download/PullYard-windows-x64-setup.exe", label: "Download for Windows", icon: "#i-windows", note: "Windows 10 and 11, x64. ARM64 below." },
    linux: { href: "https://github.com/pullyard/pullyard/releases/latest/download/PullYard-linux-x86_64.flatpak", label: "Download for Linux", icon: "#i-linux", note: "Flatpak for any distribution. .deb and tarball below." }
  };
  var dl = downloads[os];
  if (dl) {
    $$("[data-download]").forEach(function (b) {
      b.href = dl.href;
      $$("[data-download-label],[data-download-label2]", b).forEach(function (s) { s.textContent = dl.label; });
      var u = $("[data-download-icon] use", b); if (u) u.setAttribute("href", dl.icon);
    });
    $$("[data-download-final]").forEach(function (b) { b.href = dl.href; });
    var note = $("[data-os-note]"); if (note) note.textContent = dl.note;
  } else {
    $$("[data-download],[data-download-final]").forEach(function (b) { b.href = "#install"; });
  }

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

  function splitLetters(el) {
    var text = el.textContent, i = 0;
    el.setAttribute("aria-label", text);
    el.innerHTML = text.split(" ").map(function (w) {
      return '<span style="display:inline-block;white-space:nowrap" aria-hidden="true">' + w.split("").map(function (ch) {
        return '<span class="lt" style="--i:' + (i++) + ';--rx:' + (Math.random() * 2 - 1).toFixed(2) + ';--ry:' + Math.random().toFixed(2) + ';--rr:' + (Math.random() * 2 - 1).toFixed(2) + '">' + ch + "</span>";
      }).join("") + "</span>";
    }).join(" ");
    return $$(".lt", el);
  }
  $$("[data-letters]").forEach(function (el) { el._lt = splitLetters(el); });
  var h1b = $(".h1-b");
  if (h1b) { var bi = 0; h1b.innerHTML = h1b.textContent.split(" ").map(function (w) { return '<span class="bw" style="--i:' + (bi++) + '">' + w + "</span>"; }).join(" "); }
  var fw = $("[data-foot-word]");
  if (fw) splitLetters(fw);

  var CH = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/<>+-#";
  function scramble(el, text, dur) {
    if (!el) return;
    if (reduce) { el.textContent = text; return; }
    var t0 = performance.now(), d = dur || 500;
    el._scr = t0;
    (function step(now) {
      if (el._scr !== t0) return;
      var p = clamp((now - t0) / d, 0, 1), out = "";
      for (var i = 0; i < text.length; i++) {
        var c = text[i];
        out += c === " " || 1.3 * p > i / text.length + 0.1 ? c : CH[(Math.random() * CH.length) | 0];
      }
      el.textContent = out;
      if (p < 1) requestAnimationFrame(step); else el.textContent = text;
    })(t0);
  }

  var ready = false;
  function goReady() {
    if (ready) return;
    ready = true;
    root.classList.remove("v2-loading");
    document.body.classList.add("is-ready");
    fieldStart();
  }
  var pre = $(".pre");
  if (pre && root.classList.contains("v2-loading")) {
    var num = $("[data-pre-num]"), pct = $("[data-pre-pct]"), logEl = $("[data-pre-log]");
    var LOG = [
      ["#476", "Pin file headers", "pullyard", "merged"], ["#479", "Changes since last review", "pullyard", "approved"], ["#481", "Queue agent messages", "pullyard", "approved"],
      ["#485", "Flatpak runtime bump", "pullyard-linux", "checks passed"], ["#488", "Add retry to webhook sender", "harbor-api", "ci failing"], ["#482", "Debounce search queries", "harbor-api", "review requested"]
    ];
    var t0 = performance.now(), D = 1700, shown = 0;
    (function tick(now) {
      var t = clamp((now - t0) / D, 0, 1), e = 1 - Math.pow(1 - t, 2.4), v = Math.round(482 * e);
      num.textContent = String(v).padStart(3, "0");
      pct.textContent = Math.round(t * 100) + "%";
      var want = Math.min(LOG.length, Math.floor(t * LOG.length + 0.4));
      while (shown < want) {
        var l = LOG[shown++], li = document.createElement("li");
        li.innerHTML = "<b>" + l[0] + "</b> " + l[1] + " · " + l[2] + " <i" + (l[3] === "ci failing" ? ' style="color:var(--red)"' : l[3] === "review requested" ? ' style="color:var(--sky)"' : "") + ">" + l[3] + "</i>";
        logEl.appendChild(li);
      }
      if (t < 1) return requestAnimationFrame(tick);
      num.textContent = "482";
      setTimeout(function () {
        pre.classList.add("out");
        setTimeout(function () { pre.classList.add("open"); goReady(); }, 300);
        setTimeout(function () { pre.classList.add("gone"); }, 1500);
      }, 380);
    })(t0);
  } else {
    if (pre) pre.classList.add("gone");
    root.classList.remove("v2-loading");
    setTimeout(goReady, 0);
  }

  var mx = W / 2, my = H / 2, mOn = false;
  var shocks = [];
  if (fine && !reduce) {
    root.classList.add("v2-cur");
    var frameEl = document.createElement("div"), pt = document.createElement("div"), xy = document.createElement("div"), cpill = document.createElement("div");
    frameEl.className = "cur-frame"; frameEl.innerHTML = '<i class="c1"></i><i class="c2"></i><i class="c3"></i><i class="c4"></i>';
    pt.className = "cur-pt"; xy.className = "cur-xy"; cpill.className = "cur-pill";
    [frameEl, pt, xy, cpill].forEach(function (n) { document.body.appendChild(n); });
    var LABELS = [
      ["[data-fix]", "Run agent", "coral"], ["[data-merge]", "Merge", "green"], ["[data-download],[data-download-final]", "Download", "sky"],
      ["[data-repo]", "Source", ""], [".try button", "Open PR", "sky"], [".dk", "Open", ""], [".dicon", "Open", ""], ["[data-desk-os]", "Switch", ""],
      [".os-tabs button", "Choose", ""], ["summary", "Read", ""], [".idx li", "View", ""], [".cmd button", "Copy", "green"]
    ];
    var COLS = { coral: "#ee6f5f", green: "#5dbe8a", sky: "#5bb8ec" };
    var labelFor = function (t) {
      for (var i = 0; i < LABELS.length; i++) if (t.closest(LABELS[i][0])) return LABELS[i];
      return null;
    };
    var hoverEl = null, lockEl = null, fx0 = mx - 11, fy0 = my - 11, fw0 = 22, fh0 = 22, ptx = mx, pty = my, down = false;
    document.addEventListener("pointermove", function (e) {
      mx = e.clientX; my = e.clientY; mOn = true;
      var t = e.target;
      if (t === hoverEl || !t.closest) return;
      hoverEl = t;
      var lab = labelFor(t);
      var inter = t.closest("a,button,summary,label,[role=tab],.idx li");
      var text = t.closest("input,textarea");
      lockEl = inter && !inter.closest("[data-desk]") ? inter : null;
      frameEl.classList.toggle("lock", !!lockEl);
      var col = lab && lab[2] ? COLS[lab[2]] : "";
      frameEl.style.setProperty("--fc", col || "#fff");
      frameEl.classList.toggle("tint", !!col);
      cpill.classList.toggle("on", !!lab);
      cpill.classList.remove("coral", "green", "sky");
      if (lab) { cpill.textContent = lab[1]; if (lab[2]) cpill.classList.add(lab[2]); }
      root.classList.toggle("cur-hidden", !!text);
    }, { passive: true });
    document.addEventListener("pointerdown", function () { down = true; frameEl.classList.add("down"); }, true);
    document.addEventListener("pointerup", function () { down = false; frameEl.classList.remove("down"); }, true);
    document.addEventListener("mouseleave", function () { mOn = false; root.classList.add("cur-out"); });
    document.addEventListener("mouseenter", function () { root.classList.remove("cur-out"); });
    var lastXY = "";
    var curLoop = function () {
      requestAnimationFrame(curLoop);
      var tx, ty, tw, th;
      if (lockEl && lockEl.isConnected) {
        var r = lockEl.getBoundingClientRect(), pad = 7;
        if (r.width > W * 0.7) { r = { left: mx - 60, top: r.top, width: 120, height: r.height }; }
        tx = r.left - pad; ty = r.top - pad; tw = r.width + pad * 2; th = r.height + pad * 2;
      } else { var sz = down ? 16 : 22; tx = mx - sz / 2; ty = my - sz / 2; tw = sz; th = sz; }
      var k = lockEl ? 0.24 : 0.32;
      fx0 += (tx - fx0) * k; fy0 += (ty - fy0) * k; fw0 += (tw - fw0) * k; fh0 += (th - fh0) * k;
      ptx += (mx - ptx) * 0.6; pty += (my - pty) * 0.6;
      frameEl.style.transform = "translate(" + fx0.toFixed(1) + "px," + fy0.toFixed(1) + "px)";
      frameEl.style.width = fw0.toFixed(1) + "px"; frameEl.style.height = fh0.toFixed(1) + "px";
      pt.style.transform = "translate(" + ptx.toFixed(1) + "px," + pty.toFixed(1) + "px)";
      xy.style.transform = "translate(" + (ptx + 18).toFixed(1) + "px," + (pty + 14).toFixed(1) + "px)";
      var s = "X " + String(Math.round(mx)).padStart(4, "0") + "  Y " + String(Math.round(my + scrollY)).padStart(5, "0");
      if (s !== lastXY) { lastXY = s; xy.textContent = s; }
      cpill.style.transform = "translate(" + fx0.toFixed(1) + "px," + (fy0 - 30).toFixed(1) + "px)";
      xy.classList.toggle("off", !!lockEl);
    };
    curLoop();
    $$("[data-magnet]").forEach(function (b) {
      b.addEventListener("pointermove", function (e) {
        var r = b.getBoundingClientRect();
        var ox = (e.clientX - (r.left + r.width / 2)) * 0.28, oy = (e.clientY - (r.top + r.height / 2)) * 0.4;
        b.style.transform = "translate(" + ox.toFixed(1) + "px," + oy.toFixed(1) + "px)";
      });
      b.addEventListener("pointerleave", function () { b.style.transform = ""; });
    });
  }
  document.addEventListener("click", function (e) {
    if (reduce) return;
    if (fine) {
      var s = document.createElement("i");
      s.className = "cur-shock";
      s.style.setProperty("--t", "translate(" + e.clientX + "px," + e.clientY + "px)");
      s.style.transform = "translate(" + e.clientX + "px," + e.clientY + "px)";
      document.body.appendChild(s);
      setTimeout(function () { s.remove(); }, 750);
    }
    shocks.push({ x: e.clientX, y: e.clientY, t: performance.now() });
  }, true);

  var smooth = { target: scrollY, cur: scrollY, ours: false, running: false, last: 0 };
  function maxY() { return document.documentElement.scrollHeight - innerHeight; }
  function smoothStep(now) {
    var dt = Math.min(0.05, (now - smooth.last) / 1000); smooth.last = now;
    smooth.cur += (smooth.target - smooth.cur) * (1 - Math.exp(-dt * (smooth.fast ? 5 : 8.5)));
    if (Math.abs(smooth.target - smooth.cur) < 0.4) smooth.cur = smooth.target;
    smooth.ours = true; scrollTo(0, smooth.cur);
    if (smooth.cur !== smooth.target) requestAnimationFrame(smoothStep); else { smooth.running = false; smooth.fast = false; }
  }
  function smoothTo(y, fast) {
    if (!smooth.running) { smooth.cur = scrollY; }
    smooth.target = clamp(y, 0, maxY());
    smooth.fast = !!fast;
    if (!smooth.running) { smooth.running = true; smooth.last = performance.now(); requestAnimationFrame(smoothStep); }
  }
  if (fine && !reduce) {
    root.style.scrollBehavior = "auto";
    addEventListener("wheel", function (e) {
      if (e.ctrlKey || e.defaultPrevented) return;
      var t = e.target;
      if (t.closest && t.closest(".cmd code, [data-no-smooth]")) return;
      for (var el = t; el && el !== document.body && el.nodeType === 1; el = el.parentElement) {
        if (el.scrollHeight > el.clientHeight + 2) {
          var ov = getComputedStyle(el).overflowY;
          if ((ov === "auto" || ov === "scroll") && (e.deltaY > 0 ? el.scrollTop + el.clientHeight < el.scrollHeight - 1 : el.scrollTop > 0)) return;
        }
      }
      e.preventDefault();
      if (root.classList.contains("v2-loading")) return;
      var d = e.deltaMode === 1 ? e.deltaY * 32 : e.deltaMode === 2 ? e.deltaY * innerHeight : e.deltaY;
      if (!smooth.running) smooth.target = scrollY;
      smoothTo(smooth.target + d);
    }, { passive: false });
    addEventListener("scroll", function () {
      if (smooth.ours) { smooth.ours = false; return; }
      if (!smooth.running) smooth.cur = smooth.target = scrollY;
    }, { passive: true });
  }
  document.addEventListener("click", function (e) {
    var a = e.target.closest && e.target.closest('a[href^="#"]');
    if (!a) return;
    var id = a.getAttribute("href").slice(1), el = id ? document.getElementById(id) : null;
    if (!el) return;
    e.preventDefault();
    var y = el.getBoundingClientRect().top + scrollY - (id === "main" ? 0 : 0);
    if (reduce) scrollTo(0, y); else smoothTo(y, true);
    history.replaceState(null, "", id === "main" ? location.pathname : "#" + id);
  });

  var field = $("[data-field]"), fx = field && field.getContext ? field.getContext("2d") : null;
  var N = W < 700 ? 1000 : 2200;
  var PX = new Float32Array(N), PY = new Float32Array(N), VX = new Float32Array(N), VY = new Float32Array(N);
  var TX = new Float32Array(N), TY = new Float32Array(N), NX = new Float32Array(N), NY = new Float32Array(N);
  var SEED = new Float32Array(N), GO = new Float64Array(N), BX = new Float32Array(N), BY = new Float32Array(N), DEP = new Float32Array(N);
  var COL = new Uint8Array(N), NCOL = new Uint8Array(N);
  var PAL = [[236, 238, 242], [91, 184, 236], [93, 190, 138], [232, 116, 106], [238, 111, 95], [232, 180, 76], [125, 131, 148]];
  var PALS = PAL.map(function (c) { return "rgb(" + c.join(",") + ")"; });
  var INK = 0, SKY = 1, GRN = 2, RED = 3, COR = 4, AMB = 5, DIM = 6;
  for (var i = 0; i < N; i++) {
    SEED[i] = Math.random(); BX[i] = Math.random(); BY[i] = Math.random(); DEP[i] = 0.3 + Math.random() * 0.7;
    PX[i] = W * 0.75 + (Math.random() - 0.5) * 30; PY[i] = H * 0.36 + (Math.random() - 0.5) * 30;
    TX[i] = PX[i]; TY[i] = PY[i]; COL[i] = Math.random() < 0.85 ? INK : SKY;
  }
  var dpr = 1, scene = "", sceneAmb = false, alpha = 0, alphaT = 0, fieldOn = false, shapeCache = {};

  function box(kind) {
    var m = W < 1000;
    if (kind === "pr") return m ? [W * 0.28, H * 0.23, W * 0.44, H * 0.2] : [W * 0.62, H * 0.11, W * 0.3, H * 0.31];
    if (kind === "ship") return m ? [W * 0.04, H * 0.7, W * 0.92, H * 0.2] : [W * 0.06, H * 0.66, W * 0.88, H * 0.26];
    return m ? [W * 0.08, H * 0.52, W * 0.84, H * 0.3] : [W * 0.52, H * 0.13, W * 0.42, H * 0.6];
  }
  function rr(c, x, y, w, h, r) { c.beginPath(); c.moveTo(x + r, y); c.arcTo(x + w, y, x + w, y + h, r); c.arcTo(x + w, y + h, x, y + h, r); c.arcTo(x, y + h, x, y, r); c.arcTo(x, y, x + w, y, r); c.closePath(); }
  var DRAW = {
    pr: function (c, w, h) {
      var s = Math.min(w, h), u = s / 24, ox = (w - s) / 2, oy = (h - s) / 2;
      c.translate(ox, oy); c.lineCap = "round"; c.lineWidth = 2.1 * u;
      c.strokeStyle = PALS[INK];
      c.beginPath(); c.arc(7 * u, 5 * u, 2.4 * u, 0, 7); c.stroke();
      c.beginPath(); c.arc(7 * u, 19 * u, 2.4 * u, 0, 7); c.stroke();
      c.beginPath(); c.moveTo(7 * u, 7.4 * u); c.lineTo(7 * u, 16.6 * u); c.stroke();
      c.strokeStyle = PALS[SKY];
      c.beginPath(); c.arc(17 * u, 19 * u, 2.4 * u, 0, 7); c.stroke();
      c.beginPath(); c.moveTo(17 * u, 16.6 * u); c.lineTo(17 * u, 10 * u); c.quadraticCurveTo(17 * u, 5 * u, 12 * u, 5 * u); c.stroke();
      c.beginPath(); c.moveTo(14.4 * u, 2.6 * u); c.lineTo(12 * u, 5 * u); c.lineTo(14.4 * u, 7.4 * u); c.stroke();
    },
    inbox: function (c, w, h) {
      var n = 5, rh = h / n;
      for (var k = 0; k < n; k++) {
        var y = k * rh + rh * 0.18, hh = rh * 0.64;
        c.fillStyle = k === 0 ? PALS[SKY] : PALS[INK];
        c.beginPath(); c.arc(hh * 0.5, y + hh * 0.5, hh * 0.34, 0, 7); c.fill();
        rr(c, hh * 1.15, y + hh * 0.12, w * (k === 0 ? 0.62 : 0.5 - k * 0.04), hh * 0.26, hh * 0.12); c.fill();
        c.fillStyle = PALS[DIM];
        rr(c, hh * 1.15, y + hh * 0.56, w * 0.3, hh * 0.16, hh * 0.08); c.fill();
        c.fillStyle = [PALS[SKY], PALS[AMB], PALS[GRN], PALS[DIM], PALS[GRN]][k];
        c.beginPath(); c.arc(w - hh * 0.4, y + hh * 0.5, hh * 0.16, 0, 7); c.fill();
      }
    },
    diff: function (c, w, h) {
      var n = 11, lh = h / n, lens = [0.62, 0.48, 0.7, 0.55, 0.6, 0.66, 0.42, 0.58, 0.5, 0.36, 0.52];
      for (var k = 0; k < n; k++) {
        var y = k * lh + lh * 0.3, t = k === 3 || k === 4 ? RED : k >= 5 && k <= 7 ? GRN : INK;
        c.fillStyle = PALS[DIM];
        c.fillRect(0, y, w * 0.05, lh * 0.34);
        if (t !== INK) {
          c.fillStyle = PALS[t];
          c.fillRect(w * 0.1, y + lh * 0.12, w * 0.04, lh * 0.1);
          if (t === GRN) c.fillRect(w * 0.115, y, w * 0.01, lh * 0.34);
          c.globalAlpha = 0.35; c.fillRect(w * 0.08, y - lh * 0.22, w * 0.92, lh * 0.78); c.globalAlpha = 1;
        }
        c.fillStyle = PALS[t === INK ? INK : t];
        rr(c, w * 0.18 + (k % 3 === 1 ? w * 0.06 : 0), y, w * lens[k], lh * 0.34, lh * 0.17); c.fill();
      }
    },
    agent: function (c, w, h) {
      c.lineWidth = Math.max(5, w * 0.018); c.strokeStyle = PALS[COR];
      rr(c, w * 0.03, h * 0.05, w * 0.94, h * 0.9, w * 0.05); c.stroke();
      c.fillStyle = PALS[COR];
      for (var k = 0; k < 3; k++) { c.beginPath(); c.arc(w * (0.1 + k * 0.05), h * 0.14, w * 0.014, 0, 7); c.fill(); }
      c.lineWidth = w * 0.035; c.lineCap = "round"; c.lineJoin = "round";
      c.beginPath(); c.moveTo(w * 0.14, h * 0.32); c.lineTo(w * 0.24, h * 0.42); c.lineTo(w * 0.14, h * 0.52); c.stroke();
      c.fillRect(w * 0.3, h * 0.47, w * 0.09, h * 0.06);
      c.fillStyle = PALS[INK];
      rr(c, w * 0.14, h * 0.64, w * 0.6, h * 0.05, h * 0.025); c.fill();
      rr(c, w * 0.14, h * 0.74, w * 0.44, h * 0.05, h * 0.025); c.fill();
      c.fillStyle = PALS[GRN];
      rr(c, w * 0.14, h * 0.84, w * 0.3, h * 0.04, h * 0.02); c.fill();
    },
    checks: function (c, w, h) {
      var s = Math.min(w, h * 1.1), cx = w / 2, cy = h * 0.42, r = s * 0.3;
      c.lineWidth = s * 0.05; c.strokeStyle = PALS[GRN]; c.lineCap = "round"; c.lineJoin = "round";
      c.beginPath(); c.arc(cx, cy, r, 0, 7); c.stroke();
      c.strokeStyle = PALS[INK]; c.lineWidth = s * 0.06;
      c.beginPath(); c.moveTo(cx - r * 0.45, cy + r * 0.02); c.lineTo(cx - r * 0.1, cy + r * 0.36); c.lineTo(cx + r * 0.5, cy - r * 0.32); c.stroke();
      for (var k = 0; k < 3; k++) {
        var y = h * 0.82 + k * h * 0.06 - h * 0.03, x0 = w * 0.22;
        c.fillStyle = PALS[GRN]; c.beginPath(); c.arc(x0, y, h * 0.016, 0, 7); c.fill();
        c.fillStyle = PALS[DIM]; rr(c, x0 + h * 0.04, y - h * 0.01, w * (0.5 - k * 0.08), h * 0.02, h * 0.01); c.fill();
      }
    },
    merge: function (c, w, h) {
      var y0 = h * 0.66, lw = Math.max(6, h * 0.035);
      c.lineCap = "round"; c.lineWidth = lw;
      c.strokeStyle = PALS[INK];
      c.beginPath(); c.moveTo(w * 0.02, y0); c.lineTo(w * 0.98, y0); c.stroke();
      c.strokeStyle = PALS[SKY];
      c.beginPath(); c.moveTo(w * 0.2, y0); c.bezierCurveTo(w * 0.28, h * 0.22, w * 0.4, h * 0.24, w * 0.5, h * 0.24); c.lineTo(w * 0.62, h * 0.24); c.bezierCurveTo(w * 0.72, h * 0.24, w * 0.74, y0, w * 0.8, y0); c.stroke();
      var nodes = [[0.2, y0, INK, 0.05], [0.42, h * 0.245, SKY, 0.04], [0.6, h * 0.24, SKY, 0.04], [0.45, y0, INK, 0.035], [0.8, y0, GRN, 0.085]];
      nodes.forEach(function (nd) {
        c.fillStyle = PALS[nd[2]];
        c.beginPath(); c.arc(w * nd[0], nd[1], h * nd[3], 0, 7); c.fill();
      });
    },
    ship: function (c, w, h) { return DRAW.merge(c, w, h); },
    shipOld: function (c, w, h) {
      var cols = 7, rows = 3, gw = w / cols, gh = h / (rows + 0.6), order = [SKY, INK, DIM, INK, SKY, DIM, INK, DIM, INK, SKY, DIM, INK, GRN, DIM, INK, SKY, DIM, INK, DIM, SKY, INK];
      for (var r = 0; r < rows; r++) for (var k = 0; k < cols - (r === 0 ? 3 : r === 1 ? 1 : 0); k++) {
        var x = k * gw + (r === 0 ? gw * 1.5 : r === 1 ? gw * 0.5 : 0);
        c.fillStyle = PALS[order[(r * cols + k) % order.length]];
        rr(c, x + gw * 0.05, r * gh + gh * 0.1, gw * 0.9, gh * 0.8, 4); c.fill();
      }
      c.fillStyle = PALS[DIM];
      c.fillRect(0, rows * gh + gh * 0.1, w, gh * 0.12);
    }
  };
  var SHOTS = [
    { c: [0, 0, 0.444, 0.72] }, { c: [0.449, 0.405, 0.551, 0.52] }, { c: [0.449, 0.2, 0.551, 0.72] },
    { c: [0.449, 0.095, 0.551, 0.52] }, { c: [0.19, 0.095, 0.81, 0.52] }
  ];
  var fsEls = $$("[data-shot]"), IW = 1800, IH = 1091, shotTimer = 0;
  function shotRect(i) {
    var m = W < 1000, bx = m ? [W * 0.05, H * 0.5, W * 0.9, H * 0.36] : [W * 0.5, H * 0.15, W * 0.45, H * 0.62];
    var cr = SHOTS[i].c, a = (cr[2] * IW) / (cr[3] * IH), w = Math.min(bx[2], bx[3] * a), h = w / a;
    return [bx[0] + (bx[2] - w) / 2, bx[1] + (bx[3] - h) / 2, w, h];
  }
  function layoutShots() {
    fsEls.forEach(function (el, i) {
      var r = shotRect(i), cr = SHOTS[i].c, img = el.firstElementChild, iw = r[2] / cr[2], ih = r[3] / cr[3];
      el.style.setProperty("--sh", r[3] + "px");
      el.style.left = r[0] + "px"; el.style.top = r[1] + "px"; el.style.width = r[2] + "px"; el.style.height = r[3] + "px";
      img.style.width = iw + "px"; img.style.height = ih + "px"; img.style.left = -cr[0] * iw + "px"; img.style.top = -cr[1] * ih + "px";
      var fc = el.querySelector(".fcus");
      if (fc) {
        var fx = parseFloat(fc.style.left) / 100, fy = parseFloat(fc.style.top) / 100, fw = parseFloat(fc.style.width) / 100, fh = parseFloat(fc.style.height) / 100;
        var lf = el._lift;
        if (!lf) {
          lf = el._lift = document.createElement("div");
          lf.className = "fs-lift " + (fc.classList.contains("coral") ? "coral" : fc.classList.contains("green") ? "green" : "");
          lf.innerHTML = "<b>" + fc.textContent + "</b>";
          lf.style.backgroundImage = "url(" + img.getAttribute("src") + ")";
          el.parentNode.appendChild(lf);
        }
        lf.style.left = (r[0] + fx * r[2]) + "px"; lf.style.top = (r[1] + fy * r[3]) + "px";
        lf.style.width = (fw * r[2]) + "px"; lf.style.height = (fh * r[3]) + "px";
        lf.style.backgroundSize = iw + "px " + ih + "px";
        lf.style.backgroundPosition = (-cr[0] * iw - fx * r[2]) + "px " + (-cr[1] * ih - fy * r[3]) + "px";
      }
    });
  }
  layoutShots();
  function sampleShot(i) {
    var el = fsEls[i], img = el && el.firstElementChild;
    if (!img || !img.complete || !img.naturalWidth) return null;
    var r = shotRect(i), w = Math.round(r[2]), h = Math.round(r[3]), key = "shot" + i + w + "x" + h;
    if (shapeCache[key]) return shapeCache[key];
    var cv = document.createElement("canvas"); cv.width = w; cv.height = h;
    var c = cv.getContext("2d"), cr = SHOTS[i].c, nw = img.naturalWidth, nh = img.naturalHeight;
    c.drawImage(img, cr[0] * nw, cr[1] * nh, cr[2] * nw, cr[3] * nh, 0, 0, w, h);
    var data = c.getImageData(0, 0, w, h).data, pts = [];
    for (var y = 0; y < h; y += 2) for (var x = 0; x < w; x += 2) {
      var o = (y * w + x) * 4, R = data[o], G = data[o + 1], B = data[o + 2];
      var L = 0.3 * R + 0.59 * G + 0.11 * B, sat = Math.max(R, G, B) - Math.min(R, G, B);
      if (L < 95 && sat < 55) continue;
      var best = 0, bd = 1e9;
      for (var k = 0; k < PAL.length; k++) { var dr = PAL[k][0] - R, dg = PAL[k][1] - G, db = PAL[k][2] - B, dd = dr * dr + dg * dg + db * db; if (dd < bd) { bd = dd; best = k; } }
      pts.push(r[0] + x, r[1] + y, best);
    }
    var per = 2 * (w + h), step = Math.max(3, per / 260);
    for (var e = 0; e < per; e += step) {
      var px2 = e < w ? e : e < w + h ? w : e < 2 * w + h ? 2 * w + h - e : 0;
      var py2 = e < w ? 0 : e < w + h ? e - w : e < 2 * w + h ? h : 2 * (w + h) - e;
      pts.push(r[0] + px2, r[1] + py2, DIM);
    }
    for (var s = pts.length / 3 - 1; s > 0; s--) { var j = (Math.random() * (s + 1)) | 0; for (var q = 0; q < 3; q++) { var tmp = pts[s * 3 + q]; pts[s * 3 + q] = pts[j * 3 + q]; pts[j * 3 + q] = tmp; } }
    shapeCache[key] = pts;
    return pts;
  }
  function sample(kind) {
    if (kind.indexOf("shot") === 0) { var sp = sampleShot(+kind.slice(4)); if (sp) return sp; kind = ["inbox", "diff", "agent", "checks", "merge"][+kind.slice(4)]; }
    var b = box(kind), w = Math.max(40, Math.round(b[2])), h = Math.max(40, Math.round(b[3]));
    var key = kind + w + "x" + h;
    if (shapeCache[key]) return shapeCache[key];
    var cv = document.createElement("canvas"); cv.width = w; cv.height = h;
    var c = cv.getContext("2d");
    DRAW[kind](c, w, h);
    var data = c.getImageData(0, 0, w, h).data, pts = [], step = Math.max(2, Math.round(Math.sqrt(w * h / (N * 2.2))));
    for (var y = 0; y < h; y += step) for (var x = 0; x < w; x += step) {
      var jx = Math.min(w - 1, x + ((Math.random() * step) | 0)), jy = Math.min(h - 1, y + ((Math.random() * step) | 0));
      var o = (jy * w + jx) * 4;
      if (data[o + 3] < 90) continue;
      var r = data[o], g = data[o + 1], bl = data[o + 2], best = 0, bd = 1e9;
      for (var k = 0; k < PAL.length; k++) { var dr = PAL[k][0] - r, dg = PAL[k][1] - g, db = PAL[k][2] - bl, dd = dr * dr + dg * dg + db * db; if (dd < bd) { bd = dd; best = k; } }
      pts.push(b[0] + jx, b[1] + jy, best);
    }
    for (var s = pts.length / 3 - 1; s > 0; s--) { var j = (Math.random() * (s + 1)) | 0; for (var q = 0; q < 3; q++) { var tmp = pts[s * 3 + q]; pts[s * 3 + q] = pts[j * 3 + q]; pts[j * 3 + q] = tmp; } }
    shapeCache[key] = pts;
    return pts;
  }
  var AMB_SCENES = { ambient: [0.2, 0.88], dim: [0.09, 0.95], sparks: [0.26, 0.7], grid: [0.26, 0.95], stream: [0.75, 0.95], split: [0.34, 0.95], river: [0.5, 0.95], off: [0, 1] };
  var FX = { heroP: 0, sa: null, sb: null, sDone: false, splitX: 0, riverY: 0, hover: null, NS: Math.round(N * 0.42) };
  var SCENE_A = { pr: 0.95, inbox: 0.95, diff: 0.95, agent: 0.95, checks: 0.95, merge: 0.95, ship: 0.5 };
  function setScene(k) {
    if (k === scene || !fx) return;
    scene = k;
    var now = performance.now();
    if (AMB_SCENES[k]) {
      clearTimeout(shotTimer);
      fsEls.forEach(function (el) { el.classList.remove("on"); });
      sceneAmb = true;
      alphaT = AMB_SCENES[k][0];
      for (var i = 0; i < N; i++) {
        GO[i] = now + SEED[i] * 500;
        NCOL[i] = k === "stream" ? (i < FX.NS ? COR : DIM) : k === "split" ? (BX[i] < 0.5 ? DIM : SKY) : k === "river" ? (SEED[i] < 0.25 ? SKY : SEED[i] < 0.45 ? DIM : INK) : k === "sparks" ? (SEED[i] < 0.3 ? COR : SEED[i] < 0.38 ? AMB : INK) : SEED[i] < AMB_SCENES[k][1] ? (SEED[i] < 0.12 ? DIM : INK) : SKY;
        NX[i] = NaN;
      }
      return;
    }
    sceneAmb = false;
    alphaT = SCENE_A[k] || 0.9;
    clearTimeout(shotTimer);
    fsEls.forEach(function (el) { el.classList.remove("on"); });
    if (k.indexOf("shot") === 0) {
      var si2 = +k.slice(4);
      shotTimer = setTimeout(function () { if (scene === k) { fsEls[si2].classList.add("on"); alphaT = 0.05; } }, 520);
    }
    var pts = sample(k), n = pts.length / 3;
    for (var j = 0; j < N; j++) {
      var p = (j % n) * 3;
      NX[j] = pts[p] + (j >= n ? (Math.random() - 0.5) * 3 : 0); NY[j] = pts[p + 1] + (j >= n ? (Math.random() - 0.5) * 3 : 0); NCOL[j] = pts[p + 2];
      GO[j] = now + SEED[j] * (k.indexOf("shot") === 0 ? 140 : 420);
    }
  }
  function sizeField() {
    if (!fx) return;
    dpr = Math.min(1.25, devicePixelRatio || 1);
    field.width = W * dpr; field.height = H * dpr;
    fx.setTransform(dpr, 0, 0, dpr, 0, 0);
    shapeCache = {};
    var s = scene; scene = ""; if (s) setScene(s);
  }
  function fieldStart() {
    if (!fx || reduce) return;
    fieldOn = true;
    sizeField();
    setScene("pr");
    requestAnimationFrame(fieldLoop);
    var kinds = ["shot0", "shot1", "shot2", "shot3", "shot4", "ship"], ki = 0;
    var warm = function () { if (ki < kinds.length) { sample(kinds[ki++]); setTimeout(warm, 120); } };
    setTimeout(warm, 900);
  }
  var lastT = performance.now(), lastSY = scrollY, svel = 0, gridCols = 0;
  var buckets = PAL.map(function () { return []; });
  function fieldLoop(now) {
    requestAnimationFrame(fieldLoop);
    if (document.hidden) return;
    var f = clamp((now - lastT) / 16.67, 0.2, 3); lastT = now;
    var sy = scrollY, dsy = sy - lastSY; lastSY = sy;
    svel += (dsy - svel) * 0.25;
    alpha += (alphaT - alpha) * (alphaT < alpha ? 0.14 : 0.06) * f;
    fx.clearRect(0, 0, W, H);
    if (alpha < 0.01) return;
    var damp = Math.pow(0.86, f), live = shocks.filter(function (s) { return now - s.t < 900; });
    shocks = live;
    for (var b = 0; b < buckets.length; b++) buckets[b].length = 0;
    var lits = [];
    var tt = now * 0.00025, isGrid = scene === "grid", kMul = scene.indexOf("shot") === 0 ? 3.6 : 1;
    var isStream = scene === "stream" && FX.sa && FX.sb, isSplit = scene === "split", isRiver = scene === "river", isPr = scene === "pr" && FX.heroP > 0.01;
    var hv = isGrid ? FX.hover : null, capLit = sceneAmb ? 0.4 : 1;
    if (isStream) {
      var ax0 = FX.sa[0], ay0 = FX.sa[1], bx0 = FX.sb[0], by0 = FX.sb[1];
      var c1x = ax0 + 40, c1y = ay0 + (by0 - ay0) * 0.9, c2x = bx0 - 260, c2y = by0 - 40;
    }
    if (isGrid && !gridCols) gridCols = Math.ceil(Math.sqrt(N * W / H));
    for (var i = 0; i < N; i++) {
      if (GO[i] && now >= GO[i]) {
        GO[i] = 0; COL[i] = NCOL[i];
        if (!isNaN(NX[i])) { TX[i] = NX[i]; TY[i] = NY[i]; }
        else { TX[i] = NaN; }
      }
      var tx, ty, k = (0.012 + SEED[i] * 0.022) * kMul;
      if (isNaN(TX[i])) {
        if (isGrid) {
          var gx = i % gridCols, gy = (i / gridCols) | 0, rows = Math.ceil(N / gridCols);
          tx = (gx + 0.5) * W / gridCols; ty = ((gy + 0.5) * H / rows - sy * 0.15 * DEP[i]) % H; if (ty < 0) ty += H;
          tx += Math.sin(tt * 3 + gy * 0.4) * 3;
        } else {
          tx = BX[i] * W + Math.sin(tt * (1 + SEED[i]) + SEED[i] * 40) * 40;
          ty = ((BY[i] * H - sy * 0.25 * DEP[i]) % H + H) % H + Math.cos(tt * (1.3 + SEED[i]) + SEED[i] * 20) * 30;
          if (isStream && i < FX.NS) {
            var u = (SEED[i] + now * 0.00011 * (0.7 + DEP[i] * 0.6)) % 1, v = 1 - u;
            var bx1 = v * v * v * ax0 + 3 * v * v * u * c1x + 3 * v * u * u * c2x + u * u * u * bx0;
            var by1 = v * v * v * ay0 + 3 * v * v * u * c1y + 3 * v * u * u * c2y + u * u * u * by0;
            var sp = Math.sin(SEED[i] * 77 + now * 0.002) * (6 + 14 * Math.sin(u * 3.14));
            tx = bx1 + sp; ty = by1 + Math.cos(SEED[i] * 31) * (4 + 10 * Math.sin(u * 3.14));
            COL[i] = FX.sDone ? GRN : COR;
            k = 0.09; PX[i] += (tx - PX[i]) * 0.25; PY[i] += (ty - PY[i]) * 0.25;
          } else if (isSplit) {
            if (BX[i] < 0.5) { tx = BX[i] * 2 * FX.splitX + Math.sin(now * 0.017 + SEED[i] * 99) * 7; ty += Math.cos(now * 0.021 + SEED[i] * 55) * 7; }
            else { var col0 = FX.splitX + (BX[i] - 0.5) * 2 * (W - FX.splitX); tx = Math.round(col0 / 28) * 28; ty = ((BY[i] * H + now * 0.02 * (0.4 + DEP[i]) - sy * 0.1) % H + H) % H; }
          } else if (isRiver) {
            var fr = (BX[i] + now * 0.00003 * (0.5 + SEED[i])) % 1;
            tx = Math.pow(fr, 0.75) * W; ty = FX.riverY + (BY[i] - 0.5) * (BY[i] - 0.5) * Math.sign(BY[i] - 0.5) * 160 + Math.sin(tt * 6 + SEED[i] * 9) * 4;
          }
        }
        k *= 0.5;
        if (Math.abs(ty - PY[i]) > H * 0.6) { PY[i] = ty; VY[i] = 0; }
      } else {
        tx = TX[i] + Math.sin(tt * 4 + SEED[i] * 30) * 1.6; ty = TY[i] + Math.cos(tt * 4 + SEED[i] * 30) * 1.6;
        if (isPr) {
          var fp = clamp(FX.heroP * 1.9 - SEED[i] * 0.6 + (COL[i] === SKY ? 0.35 : 0), 0, 1);
          if (fp > 0) {
            var ax = BX[i] * W, ay = ((BY[i] * H - sy * 0.25 * DEP[i]) % H + H) % H;
            tx += (ax - tx) * fp; ty += (ay - ty) * fp + fp * (1 - fp) * 120 * DEP[i];
          }
        }
      }
      VX[i] = (VX[i] + (tx - PX[i]) * k * f) * damp;
      VY[i] = (VY[i] + (ty - PY[i]) * k * f - dsy * 0.05 * DEP[i]) * damp;
      var lit = 0;
      if (mOn) {
        var ddx = PX[i] - mx, ddy = PY[i] - my, d2 = ddx * ddx + ddy * ddy;
        if (d2 < 32400) {
          var d = Math.sqrt(d2) || 1;
          lit = 1 - d / 180;
          if (d < 110) { var push = (1 - d / 110) * 1.4 * f; VX[i] += ddx / d * push; VY[i] += ddy / d * push; }
        }
      }
      for (var s = 0; s < live.length; s++) {
        var sh = live[s], age = (now - sh.t) / 900, rad = age * 700, ex = PX[i] - sh.x, ey = PY[i] - sh.y, dd = Math.sqrt(ex * ex + ey * ey) || 1, band = 1 - Math.abs(dd - rad) / 70;
        if (band > 0) { var pu = band * 5 * (1 - age) * f; VX[i] += ex / dd * pu; VY[i] += ey / dd * pu; lit = Math.max(lit, band * (1 - age)); }
      }
      PX[i] += VX[i] * f; PY[i] += VY[i] * f;
      if (hv && PX[i] > hv[0] && PX[i] < hv[2] && PY[i] > hv[1] && PY[i] < hv[3]) lit = Math.max(lit, 0.75);
      else if (lit > capLit) lit = capLit;
      if (lit > 0.04) lits.push(i, lit); else buckets[COL[i]].push(i);
    }
    var sz = W < 700 ? 1.5 : 1.8, stretch = clamp(Math.abs(svel) * 0.35, 0, 14);
    for (var c = 0; c < buckets.length; c++) {
      var bk = buckets[c]; if (!bk.length) continue;
      fx.fillStyle = PALS[c];
      fx.globalAlpha = alpha * (c === DIM ? 0.55 : c === INK && sceneAmb ? 0.5 : 0.85) * (scene === "pr" ? 1 - FX.heroP * 0.8 : 1);
      fx.beginPath();
      for (var q = 0; q < bk.length; q++) { var ii = bk[q], ss = sz * (0.7 + DEP[ii] * 0.6); fx.rect(PX[ii] - ss / 2, PY[ii] - ss / 2, ss, ss + stretch * DEP[ii]); }
      fx.fill();
    }
    for (var l = 0; l < lits.length; l += 2) {
      var li = lits[l], lv = lits[l + 1], sl = sz * (1 + lv * 1.6);
      fx.globalAlpha = Math.min(1, alpha * 0.85 + lv * 0.6) * (scene === "pr" ? 1 - FX.heroP * 0.8 : 1);
      fx.fillStyle = sceneAmb && COL[li] === INK ? PALS[SKY] : PALS[COL[li]];
      fx.fillRect(PX[li] - sl / 2, PY[li] - sl / 2, sl, sl + stretch * DEP[li]);
    }
    fx.globalAlpha = 1;
  }

  var hero = $(".s-hero"), reel = $("[data-reel]"), reelFrame = $("[data-reel-frame]"), rcs = $$(".rc"), rimgs = $$(".reel-img"), man = $("[data-man]"), mws = $$(".mw");
  var flow = $("[data-flow]"), stops = $$(".stop"), fcs = $$(".fc"), fss = $$(".flow-steps li"), fnCol = $("[data-fn]");
  var agSec = $("[data-agent-sec]"), atLines = $$("[data-at]"), atState = $("[data-at-state]"), term = $("[data-ag-term]");
  var deskWrap = $(".s-try .desk-wrap"), vsRows = $$(".vs tbody tr"), tlItems = $$(".story-tl li"), endSec = $("[data-end]"), footWord = $("[data-foot-word]");
  var marq = $("[data-marq]"), mxp = 0;
  var hudN = $("[data-hud-n]"), hudT = $("[data-hud-t]"), hudPct = $("[data-hud-pct]"), rail = $("[data-rail]");
  var labeled = $$("[data-hud-label]"), navLinks = $$("[data-nav-to]");
  var grain = $(".grain");
  var heads = $$("h2 [data-letters]").map(function (el) { return { el: el, lt: el._lt || [], k: -1 }; });
  var FLOW_SHAPES = ["shot0", "shot1", "shot2", "shot3", "shot4"];
  var curLabel = "", curStop = -1, reached = {};
  var stopNames = ["Inbox", "Diff", "Fix with agent", "Checks", "Merge"];

  var measured = [], maxTotal = 0;
  function vr(el) {
    if (!el._m) { var b = el.getBoundingClientRect(); el._m = { t: b.top + scrollY, h: b.height }; measured.push(el); }
    var t = el._m.t - curY;
    return { top: t, bottom: t + el._m.h, height: el._m.h };
  }
  function remeasure() { maxTotal = 0; measured.forEach(function (el) { el._m = null; }); measured = []; }
  if ("ResizeObserver" in window) new ResizeObserver(function () { remeasure(); }).observe(document.body);
  var curY = scrollY;
  function prog(el) { var r = vr(el); return { r: r, p: clamp(-r.top / Math.max(1, r.height - H), 0, 1) }; }
  function inView(r) { return r.top < H * 0.55 && r.bottom > H * 0.45; }

  function frame(now) {
    requestAnimationFrame(frame);
    var y = scrollY, gv = Math.abs(svel);
    curY = y;
    if (grain) grain.style.setProperty("--g", (0.045 + Math.min(0.08, gv * 0.004)).toFixed(3));
    var want = null;

    if (hero) {
      var hr = vr(hero), hp = clamp(-hr.top / hr.height, 0, 1);
      hero.style.setProperty("--hp", hp.toFixed(4));
      if (hr.bottom > H * 0.45) want = "pr";
    }
    if (marq) {
      mxp -= (0.6 + Math.min(10, gv * 0.4));
      if (Math.abs(svel) > 0.5) marq._dir = svel < 0 ? -1 : 1;
      mxp += (0.6 + Math.min(10, gv * 0.4)) * (1 - (marq._dir || 1));
      marq.style.setProperty("--msk", clamp(-svel * 0.35, -14, 14).toFixed(2) + "deg");
      var half = marq.scrollWidth / 2;
      if (mxp > 0) mxp -= half;
      if (-mxp > half) mxp += half;
      marq.style.setProperty("--mx", mxp.toFixed(1) + "px");
    }
    if (reel) {
      var rp = prog(reel), e = eio(clamp(rp.p / 0.5, 0, 1));
      if (rp.r.top < H && rp.r.bottom > 0) {
        var fw0 = Math.min(W * 0.32, 470), fh0 = fw0 * 1091 / 1800;
        var fw1 = Math.min(W - 2 * Math.max(20, W * 0.04), (H - 150) * 1800 / 1091), fh1 = fw1 * 1091 / 1800;
        var ix = (W - (fw0 + (fw1 - fw0) * e)) / 2, iy = (H - (fh0 + (fh1 - fh0) * e)) / 2;
        if (reel._w !== W || reel._h !== H) {
          reel._w = W; reel._h = H;
          reelFrame.style.setProperty("--iw", fw1.toFixed(1) + "px");
          reelFrame.style.setProperty("--ih", fh1.toFixed(1) + "px");
          reel.style.setProperty("--capx", ((W - fw1) / 2 + 22).toFixed(1) + "px");
          reel.style.setProperty("--capy", ((H - fh1) / 2 + 20).toFixed(1) + "px");
        }
        reelFrame.style.setProperty("--ct", iy.toFixed(1) + "px");
        reelFrame.style.setProperty("--cb", iy.toFixed(1) + "px");
        reelFrame.style.setProperty("--cl", ix.toFixed(1) + "px");
        reelFrame.style.setProperty("--cr", ix.toFixed(1) + "px");
        reelFrame.style.setProperty("--cR", (14 - 4 * e).toFixed(1) + "px");
        reel.style.setProperty("--rp", e.toFixed(4));
        reelFrame.style.setProperty("--rs", (1.22 - 0.22 * e).toFixed(4));
        var rc = clamp((rp.p - 0.48) / 0.06, 0, 1);
        reel.style.setProperty("--rc", rc.toFixed(3));
        reelFrame.style.setProperty("--rc", rc.toFixed(3));
        var ci = rp.p < 0.5 ? -1 : rp.p < 0.6 ? 0 : rp.p < 0.72 ? 1 : rp.p < 0.84 ? 2 : 3;
        rcs.forEach(function (c, i) { c.classList.toggle("on", i === ci); });
        rimgs.forEach(function (im, i) { im.classList.toggle("on", i === 0 ? ci < 1 : i === ci); });
        if (inView(rp.r)) want = "dim";
      }
    }
    if (man) {
      var mp = prog(man), n = Math.floor(clamp(mp.p * 1.15, 0, 1) * (mws.length + 1));
      if (n !== man._n) { man._n = n; mws.forEach(function (w, i) { w.classList.toggle("lit", i < n); }); }
      if (inView(mp.r)) want = "ambient";
    }
    if (flow) {
      var fp = prog(flow), fpos = fp.p * 5.2 - 0.1, si = clamp(Math.floor(fpos), 0, 4);
      if (si !== curStop) {
        curStop = si;
        stops.forEach(function (s, i) { s.classList.toggle("on", i === si); s.classList.toggle("gone", i < si); });
        fss.forEach(function (l, i) { l.classList.toggle("on", i === si); });
        if (inView(fp.r)) track("tour-chapter", { n: si + 1, v: 2 });
      }
      fss.forEach(function (l, i) { l.style.setProperty("--f", clamp(fpos - i, 0, 1).toFixed(3)); });
      var loc = clamp(fpos - si, 0, 1), fsA = fsEls[si];
      if (fsA && fp.r.top < H && fp.r.bottom > 0) {
        var shown = fsA.classList.contains("on"), tl = shown ? 1 - eo(clamp(loc / 0.3, 0, 1)) : 1, lz = shown ? eo(clamp((loc - 0.3) / 0.25, 0, 1)) : 0;
        fsEls.forEach(function (el, i) {
          if (i !== si) { if (el._lift) el._lift.style.setProperty("--lz", 0); el.classList.remove("lifted"); return; }
          el.style.transform = shown ? "perspective(1400px) rotateY(" + (tl * -18).toFixed(2) + "deg) rotateX(" + (tl * 7).toFixed(2) + "deg) scale(" + (1 - tl * 0.06).toFixed(4) + ")" : "";
          if (el._lift) el._lift.style.setProperty("--lz", lz.toFixed(3));
          el.classList.toggle("lifted", lz > 0.05);
        });
      }
      if (fp.r.top < H * 0.5 && fp.r.bottom > H * 0.5) want = FLOW_SHAPES[si];
    }
    if (agSec) {
      var ar = vr(agSec);
      if (term && ar.top < H && ar.bottom > 0) {
        var tr0 = vr(term), tk0 = eo(clamp((H * 1.02 - tr0.top) / (H * 0.55), 0, 1));
        if (term._k !== tk0) { term._k = tk0; term.style.transform = tk0 < 0.999 ? "perspective(1400px) rotateX(" + ((1 - tk0) * 26).toFixed(2) + "deg) translateY(" + ((1 - tk0) * 70).toFixed(1) + "px) scale(" + (0.94 + tk0 * 0.06).toFixed(4) + ")" : ""; }
        agSec.classList.toggle("ag-done", term.classList.contains("done"));
      }
      if (ar.top < H * 0.5 && ar.bottom > H * 0.5) want = "off";
      if (term) {
        var tr = vr(term), tk = clamp((H * 0.95 - tr.top) / (H * 0.75), 0, 1), tn = Math.floor(tk * (atLines.length + 0.99));
        if (tn !== term._n) {
          term._n = tn;
          atLines.forEach(function (l, i) { l.classList.toggle("on", i < tn); });
          atState.textContent = tn >= atLines.length ? "pushed" : "working";
          atState.classList.toggle("done", tn >= atLines.length);
          term.classList.toggle("done", tn >= atLines.length);
        }
      }
    }
    if (deskWrap) {
      var dr = vr(deskWrap);

    }
    vsRows.forEach(function (row, i) {
      var r = vr(row);
      if (r.top > H * 1.1 || r.bottom < -50) return;
      row.style.setProperty("--sk", eo(clamp((H * 0.85 - r.top) / (H * 0.3), 0, 1)).toFixed(3));
    });
    tlItems.forEach(function (li, i) {
      var r = vr(li);
      if (r.top > H * 1.1) return;
      li.style.setProperty("--tl", eo(clamp((H * 0.92 - r.top) / (H * 0.3) - i * 0.25, 0, 1)).toFixed(3));
    });
    if (endSec) {
      var ep = prog(endSec);
      if (ep.r.top < H && ep.r.bottom > 0) {
        endSec.style.setProperty("--ek", eo(clamp((ep.p + (ep.r.top > 0 ? -ep.r.top / H * 0.5 : 0)) / 0.45 + 0.35, 0, 1)).toFixed(4));
        var ek2 = eo(clamp((ep.p - 0.3) / 0.35, 0, 1));
        endSec.style.setProperty("--ek2", ek2.toFixed(4));
        var et = clamp((ep.p + clamp(-ep.r.top / H, -1, 0) * 0.4 + 0.08) / 0.34, 0, 1);
        endSec.style.setProperty("--etx", eio(clamp(et / 0.42, 0, 1)).toFixed(4));
        endSec.style.setProperty("--etc", eio(clamp((et - 0.55) / 0.45, 0, 1)).toFixed(4));
        endSec.classList.toggle("et-press", et > 0.4 && et < 0.62);
        endSec.classList.toggle("cta-show", ek2 > 0.02);
        endSec.classList.toggle("cta-live", ek2 > 0.6);
      }
      if (ep.r.top < H * 0.5 && ep.r.bottom > H * 0.3) want = "off";
      if (ep.p > 0.6 && !reached.finale) { reached.finale = 1; track("finale-seen", { v: 2 }); }
    }
    if (footWord) {
      var fr = vr(footWord);
      footWord.style.setProperty("--fw", eo(clamp((H - fr.top) / (fr.height * 1.6), 0, 1)).toFixed(4));
    }
    if (!want) {
      var cur = labeled.filter(function (s) { var r = vr(s); return r.top < H * 0.5 && r.bottom > H * 0.5; })[0];
      want = cur && cur.getAttribute("data-scene") || "dim";
    }
    if (fieldOn) setScene(want);
    if (endSec) root.classList.toggle("sea-on", vr(endSec).top < H * 0.45);
    if (hero) FX.heroP = clamp(-vr(hero).top / (H * 0.8), 0, 1);
    if (want === "stream" && term) {
      if (!FX._t || ++FX._t > 8) {
        FX._t = 1;
        var agT = $(".ag-t .ser"), tr2 = term.getBoundingClientRect(), ar2 = agT ? agT.getBoundingClientRect() : tr2;
        FX.sa = [ar2.left + ar2.width * 0.3, ar2.bottom + 10];
        FX.sb = [tr2.left + 4, clamp(tr2.top + 90, 120, H - 80)];
      }
      FX.sDone = term.classList.contains("done");
    }
    if (want === "split") { var vsH = $(".vs thead th:last-child"); FX.splitX = vsH ? vsH.getBoundingClientRect().left - 20 : W * 0.56; }
    if (want === "river") { var tlr = $(".story-tl"); FX.riverY = tlr ? clamp(tlr.getBoundingClientRect().top, H * 0.2, H * 0.95) : H * 0.7; }
    if (FX.hoverEl) { var hr2 = FX.hoverEl.getBoundingClientRect(); FX.hover = [hr2.left, hr2.top, hr2.right, hr2.bottom]; } else FX.hover = null;

    heads.forEach(function (h) {
      var r = vr(h.el);
      if (r.top > H * 1.05 || r.bottom < -H * 0.2) return;
      var k = clamp((H * 0.98 - r.top) / (H * 0.5), 0, 1), inv = reduce ? 0 : 1 - eo(k);
      if (Math.abs(h.k - inv) < 0.001) return;
      h.k = inv;
      h.lt.forEach(function (l) {
        var st = l.style, sx = +st.getPropertyValue("--rx"), syy = +st.getPropertyValue("--ry"), sr = +st.getPropertyValue("--rr");
        st.transform = inv > 0.002 ? "translate(" + (sx * 50 * inv).toFixed(1) + "px," + ((30 + syy * 140) * inv).toFixed(1) + "px) rotate(" + (sr * 40 * inv).toFixed(1) + "deg)" : "";
        st.opacity = (1 - inv * 0.92).toFixed(3);
      });
    });

    var total = maxTotal || (maxTotal = maxY()), sp = total > 0 ? y / total : 0;
    if (hudPct) hudPct.textContent = String(Math.round(sp * 100)).padStart(3, "0");
    if (rail) rail.style.setProperty("--sp", sp.toFixed(4));
    var act = null, ai = 0;
    for (var i = 0, vi = 0; i < labeled.length; i++) { if (labeled[i].hidden) continue; vi++; var r = vr(labeled[i]); if (r.top < H * 0.5 && r.bottom > H * 0.5) { act = labeled[i]; ai = vi - 1; break; } }
    var lab = act ? act.getAttribute("data-hud-label") : curLabel;
    if (act === flow && curStop >= 0) lab = stopNames[curStop];
    if (act && lab !== curLabel) {
      curLabel = lab;
      hudN.textContent = String(ai + 1).padStart(2, "0");
      scramble(hudT, lab, 450);
      var id = act.id;
      navLinks.forEach(function (a) { if (a.getAttribute("data-nav-to") === id) a.setAttribute("aria-current", "true"); else a.removeAttribute("aria-current"); });
      var base = act.getAttribute("data-hud-label");
      if (!reached[base]) { reached[base] = 1; track("reach", { section: base, v: 2 }); }
    }
  }
  requestAnimationFrame(frame);

  var manCode = $(".man-code"), mcLines = manCode ? $$("span.a,span.d", manCode) : [];
  var vsTabs = $("[data-vs-tabs]"), vts = vsTabs ? $$(".vt", vsTabs) : [], vsSec = $("[data-vs]");
  var inCol = $("[data-in-col]"), idxLis = $$(".idx li"), storyGit = $("[data-story-git]");
  var glog = $("[data-glog]"), glRows = $$("[data-gl-row]"), glSvg = $("[data-glog-svg]"), glMain = glSvg ? $(".gl-main", glSvg) : null, glBr = glSvg ? $$(".gl-b", glSvg) : [];
  if (glog && reduce) glRows.forEach(function (r) { r.classList.add("on"); });
  var hoverIdx = -1, idxShot = $("[data-idx-shot]"), idxCap = $("[data-idx-cap]"), faqQ = $("[data-faq-q]"), deskWrap2 = $(".s-try .desk-wrap"), deskFrame = deskWrap2 && window.matchMedia("(min-width:701px)").matches && !reduce ? $(".desk-frame", deskWrap2) : null;
  if (!deskFrame && deskWrap2) deskWrap2.classList.add("booted");
  var dlx = null, dlxT = [];
  function dlxClose() { if (!dlx) return; dlx.classList.remove("dx-on"); dlxT.forEach(clearTimeout); dlxT = []; }
  document.addEventListener("keydown", function (e) { if (e.key === "Escape") dlxClose(); });
  document.addEventListener("click", function (e) {
    var a = e.target.closest && e.target.closest("[data-download],[data-download-final],.os-side .btn");
    if (!a || reduce) return;
    var href = a.getAttribute("href") || "";
    if (href.charAt(0) === "#") return;
    var file = decodeURIComponent(href.split("/").pop() || "PullYard"), kind = /\.dmg$/.test(file) ? "mac" : /\.exe$|\.zip$/.test(file) ? "windows" : "linux";
    var NEXT = { mac: "Open the DMG and drag PullYard to Applications", windows: "Run the setup. It installs for you only", linux: "flatpak install --user " + file };
    if (!dlx) {
      dlx = document.createElement("div"); dlx.className = "dlx"; dlx.setAttribute("aria-live", "polite");
      dlx.innerHTML = '<div class="dlx-bg"></div><div class="dlx-core"><div class="dlx-icon"><svg class="dlx-ring" viewBox="0 0 100 100"><circle class="bg" cx="50" cy="50" r="47"/><circle class="fg" cx="50" cy="50" r="47" pathLength="1"/></svg><img src="icon-512.png" alt=""><span class="dlx-ok"><svg viewBox="0 0 24 24"><path d="m5 12.5 4.5 4.5L19 7.5"/></svg></span></div><p class="dlx-t"></p><p class="dlx-s"></p></div><div class="dlx-dock"><i></i><i></i><i></i><span class="dlx-slot"><img src="icon-512.png" alt=""></span><i></i></div><button type="button" class="dlx-x">Close</button>';
      document.body.appendChild(dlx);
      dlx.addEventListener("click", function (ev) { if (ev.target.closest(".dlx-x") || ev.target.classList.contains("dlx-bg")) dlxClose(); });
    }
    dlxT.forEach(clearTimeout); dlxT = [];
    var ic = $(".dlx-icon", dlx), r = a.getBoundingClientRect();
    dlx.className = "dlx";
    $(".dlx-t", dlx).textContent = file;
    $(".dlx-s", dlx).textContent = "Downloading";
    ic.style.transition = "none";
    ic.style.setProperty("--ix", (r.left + r.width / 2 - W / 2).toFixed(0) + "px");
    ic.style.setProperty("--iy", (r.top + r.height / 2 - H / 2 + 40).toFixed(0) + "px");
    ic.style.setProperty("--is", "0.2"); ic.style.setProperty("--ir", "-180deg");
    void ic.offsetWidth;
    ic.style.transition = "";
    dlx.classList.add("dx-on");
    requestAnimationFrame(function () { requestAnimationFrame(function () {
      ic.style.setProperty("--ix", "0px"); ic.style.setProperty("--iy", "0px"); ic.style.setProperty("--is", "1"); ic.style.setProperty("--ir", "0deg");
      dlx.classList.add("dx-go");
    }); });
    dlxT.push(setTimeout(function () { dlx.classList.add("dx-ok"); $(".dlx-s", dlx).textContent = "Next: " + NEXT[kind]; }, 2300));
    dlxT.push(setTimeout(function () { dlx.classList.add("dx-dock"); }, 3300));
    dlxT.push(setTimeout(function () { dlx.classList.add("dx-land"); }, 3900));
    dlxT.push(setTimeout(dlxClose, 8200));
  });
  idxLis.forEach(function (li, i) { li.addEventListener("pointerenter", function () { hoverIdx = i; }); li.addEventListener("pointerleave", function () { hoverIdx = -1; }); });
  (function sec2() {
    requestAnimationFrame(sec2);
    if (man && manCode) {
      var mp = prog(man);
      if (mp.r.top < H && mp.r.bottom > 0) {
        man.style.setProperty("--mp", mp.p.toFixed(4));
        var lit = Math.floor(mp.p * 1.15 * mcLines.length);
        if (lit !== manCode._l) { manCode._l = lit; mcLines.forEach(function (l, i) { l.classList.toggle("on", i < lit); }); }
      }
    }
    if (vsTabs && vsSec) {
      var vp = vr(vsSec), q = clamp((H * 0.5 - vp.top) / (vp.height * 0.7), 0, 1);
      var n = Math.min(vts.length, Math.round(q * 1.25 * vts.length) + 1);
      if (n !== vsTabs._n) { vsTabs._n = n; vts.forEach(function (v, i) { v.classList.toggle("on", i < n); }); }
      vsTabs.classList.toggle("done", q > 0.86);
    }
    if (inCol && idxLis.length && (function () { var r = vr(inCol.closest("section")); return r.top < H && r.bottom > 0; })()) {
      var ni = hoverIdx;
      if (ni < 0) { var best = 1e9; idxLis.forEach(function (li, i) { if (li.hidden) return; var r = li.getBoundingClientRect(), d = Math.abs(r.top + 40 - H * 0.42); if (d < best) { best = d; ni = i; } }); }
      if (ni !== inCol._n) {
        inCol._n = ni; inCol.style.setProperty("--ni", idxLis.slice(0, ni).filter(function (x) { return !x.hidden; }).length);
        idxLis.forEach(function (li, i) { li.classList.toggle("act", i === ni); });
        if (idxShot) {
          var src = idxLis[ni].getAttribute("data-img"), ims = idxShot.querySelectorAll("img"), cur = idxShot._f || 0;
          if (ims[cur].getAttribute("src") !== src) { var nx = 1 - cur; ims[nx].src = src; ims[nx].classList.add("on"); ims[cur].classList.remove("on"); idxShot._f = nx; }
          var em = idxLis[ni].querySelector("em"); if (idxCap && em) idxCap.textContent = em.textContent;
        }
      }
    }
    if (faqQ) {
      var fr0 = vr(faqQ.parentNode.parentNode);
      if (fr0.top < H && fr0.bottom > 0) faqQ.style.transform = "rotate(" + ((curY - (fr0.top + curY)) * 0.12).toFixed(1) + "deg)";
    }
    if (deskFrame) {
      var dw = vr(deskWrap2), tb = eo(clamp((H * 1.0 - dw.top) / (H * 0.55), 0, 1));
      if (tb !== deskFrame._tb) {
        deskFrame._tb = tb;
        deskFrame.style.clipPath = tb >= 1 ? "" : "circle(" + (tb * 80).toFixed(2) + "% at 50% 55%)";
        deskFrame.style.filter = tb >= 1 ? "" : "brightness(" + (1 + (1 - tb) * 1.5).toFixed(2) + ")";
        deskWrap2.classList.toggle("booted", tb > 0.85);
      }
    }
    if (glog) {
      var gr = glog.getBoundingClientRect();
      if (gr.top < H && gr.bottom > 0) {
        if (glog._h !== gr.height || !glog._ys) {
          glog._h = gr.height;
          var top0 = gr.top;
          glog._ys = glRows.map(function (row) { return row.getBoundingClientRect().top - top0 + 15; });
          var ys = glog._ys, X0 = W < 700 ? 20 : 20, X1 = W < 700 ? 48 : 76, last = ys[ys.length - 1];
          glMain.setAttribute("d", "M" + X0 + " 0 V" + (last + 60));
          glBr.forEach(function (pth, i) {
            var y0 = i === 0 ? 10 : ys[i - 1] + 20, y1 = ys[i], mid = Math.max(y0 + 70, y1 - 70);
            pth.setAttribute("d", "M" + X0 + " " + y0 + " C" + X0 + " " + (y0 + 40) + " " + X1 + " " + (y0 + 30) + " " + X1 + " " + (y0 + 70) + " V" + mid + " C" + X1 + " " + (y1 - 30) + " " + X0 + " " + (y1 - 40) + " " + X0 + " " + y1);
          });
        }
        var gy = clamp(H * 0.7 - gr.top, 0, gr.height + 60), ysx = glog._ys;
        glMain.style.strokeDashoffset = (1 - gy / (gr.height + 60)).toFixed(4);
        glBr.forEach(function (pth, i) {
          var y0 = i === 0 ? 10 : ysx[i - 1] + 20, y1 = ysx[i];
          pth.style.strokeDashoffset = (1 - clamp((gy - y0) / (y1 - y0), 0, 1)).toFixed(4);
        });
        glRows.forEach(function (row, i) { row.classList.toggle("on", gy >= ysx[i] - 4); });
      }
    }
  })();
  var glyphBox = $(".inst-glyph"), glyph = $("[data-inst-glyph] use");
  if (glyph) {
    var GL = { mac: "#i-apple", windows: "#i-windows", linux: "#i-linux" };
    var setGlyph = function (o, anim) {
      if (!GL[o]) return;
      if (!anim || reduce) { glyph.setAttribute("href", GL[o]); return; }
      glyphBox.classList.add("swap");
      setTimeout(function () { glyph.setAttribute("href", GL[o]); glyphBox.classList.remove("swap"); }, 380);
    };
    setGlyph(os, false);
    $$("[data-os-tab]").forEach(function (tb) { tb.addEventListener("click", function () { setGlyph(tb.getAttribute("data-os-tab"), true); }); });
  }

  var agPin = $("[data-ag-pin]"), agCard = $("[data-ag-card]"), agcL = $$("[data-agc-l]"), agcN = $("[data-agc-n]"), agcState = $("[data-agc-state]"), agSteps = $$(".ag-steps li");
  var SRC = ["Fires a request on every", "keystroke. Debounce it and", "cancel the old request."];
  var DST = ["+ const q = useDebounce(query, 200)", "+ const results = fetchResults(q)", "+ useAbortOnChange(q)"];
  var GLY = "<>/{}[]=+-*#$%&01";
  var JIT = []; for (var ji = 0; ji < 60; ji++) JIT.push(Math.random());
  function morph(src, dst, q) {
    var len = Math.max(src.length, dst.length), out = "", n = 0;
    for (var i = 0; i < len; i++) {
      var at = i / len * 0.75 + JIT[i % 60] * 0.25;
      if (q >= at + 0.12) out += dst[i] || "";
      else if (q >= at) { out += '<span class="g">' + GLY[(Math.random() * GLY.length) | 0] + "</span>"; n++; }
      else out += (src[i] || "").replace(/&/g, "&amp;").replace(/</g, "&lt;");
    }
    return out;
  }
  if (agPin && agCard) {
    var agLast = "", tiltX = 0, tiltY = 0, tX0 = 0, tY0 = 0;
    if (fine && !reduce) agCard.addEventListener("pointermove", function (e) { var r = agCard.getBoundingClientRect(); tX0 = ((e.clientY - r.top) / r.height - 0.5) * -7; tY0 = ((e.clientX - r.left) / r.width - 0.5) * 9; });
    agCard.addEventListener("pointerleave", function () { tX0 = 0; tY0 = 0; });
    (function agLoop() {
      requestAnimationFrame(agLoop);
      var pr = prog(agPin);
      if (pr.r.top > H || pr.r.bottom < 0) return;
      var p = reduce ? 1 : pr.p;
      var ca = eo(clamp(p / 0.12 + 0.35, 0, 1)), m = clamp((p - 0.22) / 0.3, 0, 1), ct = eo(clamp((p - 0.56) / 0.18, 0, 1));
      tiltX += (tX0 - tiltX) * 0.1; tiltY += (tY0 - tiltY) * 0.1;
      agCard.style.setProperty("--ca", ca.toFixed(3));
      agCard.style.setProperty("--ct", ct.toFixed(3));
      agCard.style.setProperty("--rx", tiltX.toFixed(2) + "deg");
      agCard.style.setProperty("--ry", tiltY.toFixed(2) + "deg");
      var key = Math.round(m * 400) + "|" + (m > 0 && m < 1 ? Math.floor(performance.now() / 70) : 0);
      if (key !== agLast) {
        agLast = key;
        agcL.forEach(function (l, i) {
          var q = clamp(m * 1.25 - i * 0.12, 0, 1);
          l.innerHTML = q <= 0 ? SRC[i] : q >= 1 ? DST[i].replace(/</g, "&lt;") : morph(SRC[i], DST[i], q);
          l.classList.toggle("code", q > 0.45);
        });
      }
      agcN.textContent = Math.round(23 * ct);
      var stage = p < 0.2 ? 0 : p < 0.56 ? 1 : p < 0.8 ? 2 : 3;
      agCard.classList.toggle("press", p > 0.17 && p < 0.25);
      agCard.classList.toggle("working", p >= 0.2 && p < 0.8);
      agCard.classList.toggle("pushed", p >= 0.8);
      var st = ["Changes requested", "Agent working", "Running tests", "Re-review requested"][stage];
      if (agcState.textContent !== st) agcState.textContent = st;
      agSteps.forEach(function (li, i) {
        var lo = [0, 0.2, 0.56, 0.8][i], hi = [0.2, 0.56, 0.8, 0.95][i];
        li.style.setProperty("--f", clamp((p - lo) / (hi - lo), 0, 1).toFixed(3));
        li.classList.toggle("on", i === stage);
      });
    })();
  }

  var bdPin = $("[data-bd-pin]"), bdHero = $("[data-bd-hero]"), bdCols = $$("[data-bcol]"), bdCounts = $$("[data-bcount]");
  if (bdPin && bdHero) {
    var bdBase = [2, 1, 1, 2], bdLast = -1;
    (function bdLoop() {
      requestAnimationFrame(bdLoop);
      var pr = prog(bdPin);
      if (pr.r.top > H || pr.r.bottom < 0) return;
      var p = reduce ? 1 : pr.p;
      var pos = p < 0.25 ? 1 : p < 0.45 ? 1 + eio((p - 0.25) / 0.2) : p < 0.62 ? 2 : p < 0.82 ? 2 + eio((p - 0.62) / 0.2) : 3;
      if (pos === bdLast) return;
      bdLast = pos;
      var board = bdHero.parentElement.getBoundingClientRect(), i0 = Math.floor(pos), fr = pos - i0, i1 = Math.min(3, i0 + 1);
      var r0 = $(".bd-cards", bdCols[i0]).getBoundingClientRect(), r1 = $(".bd-cards", bdCols[i1]).getBoundingClientRect();
      var occ0 = $(".bd-cards", bdCols[i0]).style.getPropertyValue("--occ") || 0;
      var x = r0.left + (r1.left - r0.left) * fr - board.left, y = r0.top - board.top - occ0 * 76;
      var lift = Math.sin(fr * Math.PI);
      bdHero.style.setProperty("--cw", r0.width + "px");
      bdHero.style.setProperty("--hx", x.toFixed(1) + "px");
      bdHero.style.setProperty("--hy", (y - lift * 34).toFixed(1) + "px");
      bdHero.style.setProperty("--lift", lift.toFixed(3));
      bdCols.forEach(function (col, i) {
        var occ = clamp(1 - Math.abs(pos - i), 0, 1);
        $(".bd-cards", col).style.setProperty("--occ", eo(occ).toFixed(3));
        col.classList.toggle("hot", lift > 0.2 && i === (fr > 0.5 ? i1 : i0));
        bdCounts[i].textContent = bdBase[i] + (Math.round(pos) === i ? 1 : 0);
      });
    })();
  }

  var bxPin = $("[data-bx-pin]"), bxTrack = $("[data-bx-track]"), bxHero = $("[data-bx-hero]"), bxSt = $("[data-bx-st]"), bxCols = $$("[data-bxcol]");
  if (bxPin && bxTrack && bxHero) {
    var BXN = ["Todo", "In progress", "In review", "Done"], BXC = ["#7d8394", "#e8b44c", "#5bb8ec", "#5dbe8a"], bxCur = -1, bxLastP = -1;
    (function bxLoop() {
      requestAnimationFrame(bxLoop);
      if (bxPin.closest("[hidden]")) return;
      var pr = prog(bxPin);
      if (pr.r.top > H || pr.r.bottom < 0) return;
      var p = reduce ? 1 : pr.p;
      if (Math.abs(p - bxLastP) < 0.0002) return;
      bxLastP = p;
      var tw = bxTrack.scrollWidth, shift = -(tw - W) * p;
      bxTrack.style.setProperty("--bx", shift.toFixed(1) + "px");
      bxTrack.style.setProperty("--bxp", (p * -120).toFixed(1));
      var cw = bxCols[0].offsetWidth, padL = bxCols[0].offsetLeft, cx = W / 2 - shift - padL;
      var ci = clamp(Math.floor(cx / cw), 0, 3);
      var edge = ((cx / cw) % 1 + 1) % 1, near = Math.min(edge, 1 - edge);
      bxHero.style.setProperty("--hy", (-Math.max(0, 0.08 - near) * 300).toFixed(1) + "px");
      bxHero.style.setProperty("--hr", (-2 + Math.max(0, 0.08 - near) * 60 * (edge > 0.5 ? 1 : -1)).toFixed(2) + "deg");
      if (cx < 0) ci = 0;
      if (ci !== bxCur) {
        bxCur = ci;
        bxSt.textContent = BXN[ci];
        bxHero.style.setProperty("--hc", BXC[ci]);
        bxCols.forEach(function (c, i) { c.classList.toggle("on", i === ci); });
        bxHero.classList.remove("drop"); void bxHero.offsetWidth; bxHero.classList.add("drop");
      }
    })();
  }

  var azPin = $("[data-az-pin]");
  if (azPin) {
    var azQ = $("[data-az-quote]"), azW = $$(".azw", azQ), azBtn = $("[data-az-btn]"), azFl = $("[data-az-flood]"), azT = $("[data-az-term]"), azMeta = $("[data-az-meta]");
    var azL = $$("[data-azl]"), azFull = azL.map(function (l) { return l.getAttribute("data-azl"); }), azTot = azFull.reduce(function (a, x) { return a + x.length; }, 0);
    var azStamp = $("[data-az-stamp]"), azCopy = $("[data-az-copy]"), azState = $("[data-az-state]"), azSteps = $$(".az-steps li"), azLastP = -1, azShown = -1;
    var setv = function (el, k, v) { el.style.setProperty(k, v); };
    (function azLoop() {
      requestAnimationFrame(azLoop);
      var pr = prog(azPin);
      if (pr.r.top > H || pr.r.bottom < 0) return;
      var p = reduce ? 1 : pr.p;
      if (Math.abs(p - azLastP) < 0.0001) return;
      azLastP = p;
      var lit = Math.floor(clamp(p / 0.15, 0, 1) * azW.length + 0.5);
      azW.forEach(function (w, i) { w.classList.toggle("on", i < lit); });
      var z = eio(clamp((p - 0.2) / 0.12, 0, 1));
      setv(azQ, "--qs", (1 - 0.88 * z).toFixed(4)); setv(azQ, "--qo", (1 - z).toFixed(3)); setv(azQ, "--qb", (z * 10).toFixed(1) + "px");
      setv(azMeta, "--mo", (1 - z).toFixed(3));
      var bs = p < 0.15 ? 0 : p < 0.2 ? eo((p - 0.15) / 0.05) * 1.06 : p < 0.3 ? 1 + 0.06 * (1 - (p - 0.2) / 0.1) : 1 - 0.1 * clamp((p - 0.3) / 0.04, 0, 1);
      setv(azBtn, "--bs", bs.toFixed(4));
      var fl = clamp((p - 0.32) / 0.08, 0, 1);
      var diag = Math.sqrt(W * W + H * H) / 120 * 1.15;
      setv(azFl, "--fs", (Math.pow(fl, 2.2) * diag).toFixed(3));
      setv(azFl, "--fo", (fl > 0 ? 1 - clamp((p - 0.42) / 0.06, 0, 1) : 0).toFixed(3));
      setv(azT, "--to", clamp((p - 0.4) / 0.04, 0, 1).toFixed(3));
      var tp = clamp((p - 0.44) / 0.26, 0, 1), chars = Math.round(tp * azTot);
      if (chars !== azShown) {
        azShown = chars;
        var left = chars;
        azL.forEach(function (l, i) { var n = clamp(left, 0, azFull[i].length); l.textContent = azFull[i].slice(0, n); left -= azFull[i].length; });
      }
      var zo = eio(clamp((p - 0.74) / 0.14, 0, 1)), mob = W < 1000;
      setv(azT, "--zo", zo.toFixed(3));
      setv(azT, "--ts", (1 - zo * (mob ? 0.16 : 0.44)).toFixed(4));
      setv(azT, "--ty", (zo * (mob ? 8 : 4) * H / 100).toFixed(1) + "px");
      setv(azT, "--tr", (zo * 22).toFixed(1) + "px");
      if (!mob) azT.style.marginLeft = (zo * W * 0.2).toFixed(1) + "px";
      var done = p > 0.88;
      azT.classList.toggle("done", done);
      azStamp.classList.toggle("on", done);
      if (!mob) azStamp.style.marginLeft = (W * 0.2).toFixed(1) + "px";
      azState.textContent = done ? "pushed" : "working";
      setv(azCopy, "--co", eo(clamp((p - 0.8) / 0.1, 0, 1)).toFixed(3));
      var stage = p < 0.15 ? 0 : p < 0.4 ? 1 : p < 0.88 ? 2 : 3, bounds = [0, 0.15, 0.4, 0.88, 1];
      azSteps.forEach(function (li, i) { li.style.setProperty("--f", clamp((p - bounds[i]) / (bounds[i + 1] - bounds[i]), 0, 1).toFixed(3)); li.classList.toggle("on", i === stage); });
    })();
  }

  (function agentTab() {
    var app = $(".win-app .app"), side = app && $(".app-side", app);
    if (!app || !side) return;
    var tab = $$(".sd", side).filter(function (x) { return /Agents/.test(x.textContent); })[0], rev = $$("button.sd", side)[0];
    if (!tab) return;
    tab.setAttribute("data-agents-tab", ""); tab.setAttribute("role", "button"); tab.tabIndex = 0;
    var pane = document.createElement("div");
    pane.className = "agp";
    pane.innerHTML = '<aside class="agp-side"><p class="agp-h">harbor-api</p>' +
      '<button type="button" class="agp-s on" data-s="0"><i class="live"></i><span><b>Fix the failing CI</b><code>fix/webhook-retry · #488</code></span></button>' +
      '<button type="button" class="agp-s" data-s="1"><i></i><span><b>Debounce search queries</b><code>fix/search-debounce · #482</code></span></button>' +
      '<p class="agp-h">pullyard</p><button type="button" class="agp-s" data-s="2"><i class="idle"></i><span><b>Group sessions by branch</b><code>agents/group · asleep</code></span></button>' +
      '<button type="button" class="agp-new">+ New session</button></aside>' +
      '<div class="agp-main"><div class="agp-bar"><b data-agp-repo>harbor-api</b><code data-agp-br>claude/fix-webhook-ci</code><span class="agp-state" data-agp-state>Working</span><span class="agp-model">opus · high</span></div>' +
      '<div class="agp-stream" data-agp-stream></div><p class="agp-work" data-agp-work><i></i><span>Working…</span></p>' +
      '<form class="agp-compose" data-agp-form><input type="text" placeholder="Message Claude…" aria-label="Message the agent"><button type="submit">Send</button></form></div>';
    app.appendChild(pane);
    var stream = $("[data-agp-stream]", pane), state = $("[data-agp-state]", pane), work = $("[data-agp-work]", pane), form = $("[data-agp-form]", pane), inp = $("input", form);
    var timers = [], busy = false, started = false, queued = [], cur = 0;
    function esc2(x) { return String(x).replace(/&/g, "&amp;").replace(/</g, "&lt;"); }
    function add(html, cls) { var d = document.createElement("div"); d.className = "agm " + (cls || ""); d.innerHTML = html; stream.appendChild(d); stream.scrollTop = stream.scrollHeight; return d; }
    function ai(text) { return add('<p class="who"><img src="icon.svg" alt="">Agent</p><p>' + text + "</p>", "ai"); }
    function chip(text, ok) { var d = add(text); d.className = "agm agc" + (ok ? " ok" : ""); return d; }
    function later(fn, ms) { timers.push(setTimeout(fn, ms)); }
    function setState(t, cls) { state.textContent = t; state.className = "agp-state" + (cls ? " " + cls : ""); work.classList.toggle("off", cls === "done" || cls === "wait"); busy = cls !== "done"; }
    function flushQueue() { if (!queued.length) return; var q = queued.shift(); later(function () { ai("Got it: " + esc2(q) + ". I'll keep that in this branch."); flushQueue(); }, 900); }
    function finish() { setState("Done", "done"); $(".agp-s.on i", pane).className = ""; flushQueue(); }
    function afterAllow() {
      setState("Working");
      later(function () { chip("npm test webhooks · 23 passed", true); }, 1100);
      later(function () { chip("Pushed to fix/webhook-retry · CI running again"); }, 2200);
      later(function () { ai("Done. The retry now backs off on 5xx responses, and the CI run is green again."); finish(); }, 3300);
    }
    function run0() {
      stream.innerHTML = ""; timers.forEach(clearTimeout); timers = [];
      setState("Working");
      add('<b>Fix the failing CI on #488</b><small>test / unit: expected 3 delivery attempts, got 1</small>', "you");
      later(function () { ai("The retry loop gives up after the first 503. I'll retry 5xx responses with backoff before failing."); }, 900);
      later(function () { chip("Read the CI log · 42 lines, 2 files"); }, 2000);
      later(function () { add('<div class="agd"><p><span>✎ Edited src/webhooks/deliver.ts</span><i>+5 −2</i></p><code class="d">- for (let a = 0; a &lt; 1; a++) {</code><code class="a">+ for (let a = 0; a &lt; max; a++) {</code><code class="a">+   if (res.status >= 500) await sleep(backoff(a))</code></div>'); }, 3100);
      later(function () {
        setState("Needs approval", "wait");
        var ask = add('<div class="aga"><p>Run <code>npm test webhooks</code>?</p><span><button type="button" class="y">Allow once</button><button type="button">Always</button><button type="button">Deny</button></span></div>');
        var box = $(".aga", ask), done = false;
        var pick = function (allow) { if (done) return; done = true; box.classList.add("done"); if (allow) afterAllow(); else { ai("Okay, I won't run it. The change is ready for you to test locally."); finish(); } };
        $$("button", box).forEach(function (bt, k) { bt.addEventListener("click", function (e) { e.stopPropagation(); pick(k < 2); }); });
        later(function () { pick(true); }, 7000);
      }, 4300);
    }
    function show1() {
      timers.forEach(clearTimeout); timers = []; stream.innerHTML = "";
      add('<b>Fix review comments on #482</b><small>1 unresolved thread from dana</small>', "you");
      ai("The handler fires on every keystroke. I'll debounce the query and cancel the previous request.");
      add('<div class="agd"><p><span>✎ Edited src/search/useSearch.ts</span><i>+4 −1</i></p><code class="d">-  const results = fetchResults(query)</code><code class="a">+  const q = useDebounce(query, 200)</code><code class="a">+  const results = fetchResults(q)</code><code class="a">+  useAbortOnChange(q)</code></div>');
      chip("npm test search · 14 passed", true);
      chip("Pushed · re-review requested from dana", true);
      setState("Done", "done");
    }
    function show2() { timers.forEach(clearTimeout); timers = []; stream.innerHTML = ""; add('<b>Group agent sessions by branch</b>', "you"); ai("This session is asleep. Send a message and it wakes up where it left off."); setState("Asleep", "done"); }
    function open() {
      app.classList.add("show-agents"); tab.classList.add("is-on"); if (rev) rev.classList.remove("is-on");
      if (!started) { started = true; run0(); }
    }
    function close() { app.classList.remove("show-agents"); tab.classList.remove("is-on"); if (rev) rev.classList.add("is-on"); }
    tab.addEventListener("click", open);
    tab.addEventListener("keydown", function (e) { if (e.key === "Enter" || e.key === " ") { e.preventDefault(); open(); } });
    if (rev) rev.addEventListener("click", close);
    $$(".agp-s", pane).forEach(function (bt) {
      bt.addEventListener("click", function () {
        $$(".agp-s", pane).forEach(function (x) { x.classList.toggle("on", x === bt); });
        cur = +bt.getAttribute("data-s");
        $("[data-agp-repo]", pane).textContent = cur === 2 ? "pullyard" : "harbor-api";
        $("[data-agp-br]", pane).textContent = ["claude/fix-webhook-ci", "fix/search-debounce", "agents/group"][cur];
        if (cur === 0) run0(); else if (cur === 1) show1(); else show2();
      });
    });
    $(".agp-new", pane).addEventListener("click", function () { timers.forEach(clearTimeout); timers = []; stream.innerHTML = ""; setState("Ready", "done"); ai("New session on harbor-api. What should I work on?"); inp.focus(); });
    form.addEventListener("submit", function (e) {
      e.preventDefault();
      var v = inp.value.trim(); if (!v) return;
      inp.value = "";
      if (busy && state.textContent !== "Done") { add("<b>" + esc2(v) + '</b><small>Queued · goes out after the current turn</small>', "you"); queued.push(v); }
      else { add("<b>" + esc2(v) + "</b>", "you"); setState("Working"); later(function () { ai("Got it: " + esc2(v) + ". In the app I'd work on this in the session's branch."); setState("Done", "done"); }, 1200); }
    });
  })();

  var h1a = $(".h1-a");
  if (h1a && !reduce) {
    $$(".lt", h1a).forEach(function (l, i) {
      l.style.setProperty("--sx", (Math.random() * 2 - 1).toFixed(2));
      l.style.setProperty("--sy", ((i % 2 ? -1 : 1) * (0.4 + Math.random() * 0.8)).toFixed(2));
      l.style.setProperty("--sr", (Math.random() * 2 - 1).toFixed(2));
    });
    setTimeout(function () { h1a.classList.add("split"); }, 2300);
  }

  var RV = [
    [".ag-lead,.try-head p,.vs-sub,.idx-sub,.faq-side .define", "", 0],
    [".ag-list li", "", 0.08], [".vs tbody tr td:nth-child(2)", "rvl-l", 0], [".vs tbody tr td:nth-child(3)", "rvl-r", 0],
    [".idx li", "rvl-wipe", 0.05], [".story-q p", "rvl-blur", 0.15], [".story-by", "", 0], [".faq-list details", "", 0.04],
    [".s-inst .steps li", "", 0.1], [".s-inst .cmd", "", 0.08], [".s-inst .os-side", "rvl-r", 0], [".v2-foot .foot-grid > *", "", 0.07]
  ];
  var rvEls = [];
  RV.forEach(function (g) {
    var els = $$(g[0]);
    els.forEach(function (el, i) {
      el.classList.add("rvl"); if (g[1]) el.classList.add(g[1]);
      el.style.setProperty("--d", (Math.min(i, 8) * g[2]).toFixed(2) + "s");
      rvEls.push(el);
    });
  });
  function typeCmd(code) {
    if (code._typed || reduce) return;
    code._typed = true;
    var full = code.textContent, n = 0;
    code.textContent = ""; code.classList.add("typing");
    var tick = function () { n += 2; code.textContent = full.slice(0, n); if (n < full.length) setTimeout(tick, 22); else setTimeout(function () { code.classList.remove("typing"); }, 900); };
    setTimeout(tick, 350);
  }
  if ("IntersectionObserver" in window && !reduce) {
    var rio = new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        if (!e.isIntersecting) return;
        e.target.classList.add("in");
        rio.unobserve(e.target);
        if (e.target.classList.contains("cmd")) { var cd = $("code", e.target); if (cd && !e.target.closest("[hidden]")) typeCmd(cd); }
      });
    }, { threshold: 0.15, rootMargin: "0px 0px -8% 0px" });
    rvEls.forEach(function (el) { rio.observe(el); });
    $$("[data-os-tab]").forEach(function (tb) {
      tb.addEventListener("click", function () {
        setTimeout(function () { $$("[data-os-panel]:not([hidden]) .cmd code").forEach(typeCmd); $$("[data-os-panel]:not([hidden]) .rvl").forEach(function (el) { el.classList.add("in"); }); }, 60);
      });
    });
  } else rvEls.forEach(function (el) { el.classList.add("in"); });

  var passEl = $('[data-at="6"]');
  if (passEl && "MutationObserver" in window && !reduce) {
    var passDone = false;
    new MutationObserver(function () {
      if (passDone || !passEl.classList.contains("on")) return;
      passDone = true;
      var t0 = performance.now();
      (function st(now) {
        var k = clamp((now - t0) / 900, 0, 1);
        passEl.textContent = "npm test webhooks \u00b7 " + Math.round(23 * eo(k)) + " passed";
        if (k < 1) requestAnimationFrame(st);
      })(t0);
    }).observe(passEl, { attributes: true, attributeFilter: ["class"] });
  }

  var idx = $("[data-idx]"), prev = $("[data-idx-prev]");
  if (idx && prev && fine && !reduce) {
    var imgs = $$("img", prev), front = 0, pX = 0, pY = 0, tX = 0, tY = 0, lastSrc = "", on = false, vx = 0;
    $$("li", idx).forEach(function (li) {
      li.addEventListener("pointerenter", function () {
        FX.hoverEl = li;
        var src = li.getAttribute("data-img");
        on = true; prev.classList.add("on");
        if (src !== lastSrc) {
          lastSrc = src; front = 1 - front;
          imgs[front].src = src; imgs[front].style.opacity = 1; imgs[front].style.transform = "scale(1.08)";
          imgs[1 - front].style.opacity = 0;
          requestAnimationFrame(function () { imgs[front].style.transform = "scale(1)"; });
        }
      });
    });
    idx.addEventListener("pointerleave", function () { on = false; FX.hoverEl = null; prev.classList.remove("on"); });
    idx.addEventListener("pointermove", function (e) { tX = e.clientX; tY = e.clientY; }, { passive: true });
    (function pl() {
      requestAnimationFrame(pl);
      if (!on && !prev.classList.contains("on")) return;
      var nx = pX + (tX - pX) * 0.14, ny = pY + (tY - pY) * 0.14;
      vx += ((nx - pX) - vx) * 0.2;
      pX = nx; pY = ny;
      var pw = prev.offsetWidth, ph = prev.offsetHeight;
      prev.style.setProperty("--px", (pX + 40 > W - pw ? pX - pw - 40 : pX + 40).toFixed(1) + "px");
      prev.style.setProperty("--py", (pY - ph / 2).toFixed(1) + "px");
      prev.style.setProperty("--pr", clamp(vx * 0.4, -8, 8).toFixed(2) + "deg");
    })();
  }

  addEventListener("resize", function () {
    var w = innerWidth, h = innerHeight;
    if (w === W && Math.abs(h - H) < 120) { H = h; return; }
    W = w; H = h; gridCols = 0;
    remeasure();
    layoutShots();
    sizeField();
  });
})();

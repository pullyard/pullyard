(function () {
  var root = document.documentElement;
  var reduceMQ = window.matchMedia("(prefers-reduced-motion: reduce)");
  var motion = !reduceMQ.matches && root.classList.contains("motion");
  var finePointer = window.matchMedia("(hover: hover) and (pointer: fine)").matches;
  var hasIO = "IntersectionObserver" in window;
  var SVGNS = "http://www.w3.org/2000/svg";
  var uid = 0;

  function clamp(v, a, b) { return v < a ? a : v > b ? b : v; }
  function ease(t) { return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2; }
  function stage(p, a, b) { return ease(clamp((p - a) / (b - a), 0, 1)); }
  function smooth(t) { t = clamp(t, 0, 1); return t * t * (3 - 2 * t); }
  function outCubic(t) { t = clamp(t, 0, 1); return 1 - Math.pow(1 - t, 3); }
  function lerp(a, b, t) { return a + (b - a) * t; }
  function damp(k, dt) { return 1 - Math.exp(-k * dt); }
  function docTop(el) { return el.getBoundingClientRect().top + window.scrollY; }
  var INTERACTIVE = "a,button,input,textarea,select,summary,label,video,[role=application],[tabindex]:not([tabindex='-1'])";
  var scenes = [], actors = [], ticking = false, dirty = true, vh = window.innerHeight, vw = window.innerWidth;
  var sy = window.scrollY, lastT = 0, glide = null, onScrollHooks = [];
  var SMOOTH = 10;
  function requestFrame() { if (!ticking) { ticking = true; requestAnimationFrame(frame); } }
  function invalidate() { dirty = true; requestFrame(); }
  function wake(a) { if (actors.indexOf(a) < 0) actors.push(a); requestFrame(); }
  function frame(now) {
    ticking = false;
    var dt = lastT ? clamp((now - lastT) / 1000, 0.001, 0.064) : 1 / 60;
    lastT = now;
    if (glide) glide(now);
    if (dirty) {
      dirty = false;
      vh = window.innerHeight;
      vw = window.innerWidth;
      for (var m = 0; m < scenes.length; m++) if (scenes[m].measure) scenes[m].measure();
    }
    var y = window.scrollY;
    if (motion) {
      var cap = vh * 2.5;
      if (y - sy > cap) sy = y - cap; else if (sy - y > cap) sy = y + cap;
      sy += (y - sy) * damp(SMOOTH, dt);
      if (Math.abs(y - sy) < 0.3) sy = y;
    } else {
      sy = y;
    }
    for (var i = 0; i < scenes.length; i++) if (scenes[i].on) scenes[i].update(sy, y, dt);
    for (var j = actors.length - 1; j >= 0; j--) if (!actors[j].tick(dt, now, y)) actors.splice(j, 1);
    if (sy !== y || glide || actors.length) requestFrame(); else lastT = 0;
  }
  function watch(scene, el, margin) {
    scenes.push(scene);
    if (!hasIO || !el) { scene.on = true; return; }
    new IntersectionObserver(function (entries) {
      entries.forEach(function (e) { scene.on = e.isIntersecting; if (scene.toggle) scene.toggle(e.isIntersecting); });
      requestFrame();
    }, { rootMargin: margin || "0px" }).observe(el);
  }
  window.addEventListener("scroll", function () {
    requestFrame();
    for (var i = 0; i < onScrollHooks.length; i++) onScrollHooks[i]();
  }, { passive: true });
  window.addEventListener("resize", invalidate);
  if ("ResizeObserver" in window) new ResizeObserver(invalidate).observe(document.body);
  document.addEventListener("visibilitychange", function () { root.classList.toggle("anim-paused", document.hidden); });

  function stopGlide() {
    if (!glide) return;
    glide = null;
    root.style.scrollBehavior = "";
  }
  function glideTo(top, done) {
    var max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
    top = clamp(Math.round(top), 0, max);
    var from = window.scrollY, d = top - from;
    stopGlide();
    if (!motion || Math.abs(d) < 2) {
      root.style.scrollBehavior = "auto";
      window.scrollTo(0, top);
      root.style.scrollBehavior = "";
      if (done) done();
      return;
    }
    var dur = clamp(300 + Math.sqrt(Math.abs(d)) * 13, 420, 1150), t0 = 0;
    root.style.scrollBehavior = "auto";
    glide = function (now) {
      if (!t0) t0 = now;
      var t = clamp((now - t0) / dur, 0, 1);
      window.scrollTo(0, from + d * ease(t));
      if (t >= 1) { stopGlide(); if (done) done(); }
    };
    requestFrame();
  }
  function sailTo(top) {
    var max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
    top = clamp(Math.round(top), 0, max);
    var from = window.scrollY, d = top - from;
    stopGlide();
    if (!motion || Math.abs(d) < 2) {
      root.style.scrollBehavior = "auto";
      window.scrollTo(0, top);
      root.style.scrollBehavior = "";
      return;
    }
    var dur = clamp(Math.abs(d) / 0.4, 3000, 40000), t0 = 0;
    root.style.scrollBehavior = "auto";
    glide = function (now) {
      if (!t0) t0 = now;
      var t = clamp((now - t0) / dur, 0, 1);
      window.scrollTo(0, from + d * (0.5 - Math.cos(Math.PI * t) / 2));
      if (t >= 1) stopGlide();
    };
    glide.voyage = true;
    requestFrame();
  }
  var sailingAtDown = false;
  ["pointerdown", "keydown"].forEach(function (ev) { document.addEventListener(ev, function () { sailingAtDown = !!(glide && glide.voyage); }, true); });
  ["wheel", "touchstart", "keydown", "mousedown"].forEach(function (ev) { window.addEventListener(ev, stopGlide, { passive: true }); });
  var yard = document.querySelector("[data-yard]");
  if (yard) voyage();

  function voyage() {
    var ysvg = yard.querySelector(".yard-svg"), yInner = yard.querySelector(".yard-inner");
    var stacksG = ysvg.querySelector(".yd-stacks"), trolley = ysvg.querySelector(".yd-trolley"), cable = ysvg.querySelector(".yd-cable"), hookG = ysvg.querySelector(".yd-hookg"), lift = ysvg.querySelector(".yd-lift");
    var tip = yard.querySelector(".yard-tip"), toast = yard.querySelector(".yard-toast");
    var STATE = { open: ["#5dbe8a", "Open"], merged: ["#9d8cf0", "Merged"], draft: ["#8b97ab", "Draft"], closed: ["#ee6f5f", "Closed"] };
    var COLS = [50, 90, 130, 170, 210], CW = 34, DECK = 104, BERTH = 395, TR_REST = 282, HOOK_REST = 34, CARRY = 26, MAXH = 3, HZ = 30, SEA_H = 170;
    var STACK = [
      [[594, "Detect quoted file paths with spaces as implicit links", "merged"], [708, "Notify hosts of in-place row shifts and count buffer resets", "merged"]],
      [[710, "macOS: re-snap the cell grid when the backing scale changes", "merged"], [731, "iOS Metal: dirty only the updated rows, not the whole grid", "open"], [744, "Let the host draw links in a color of its own", "draft"]],
      [[736, "Expose copied active-buffer input state for terminal hosts", "closed"]],
      [[482, "Fix flaky SearchBar test", "merged"], [753, "Content snapshots: buffer selection and ranged regions", "open"]],
      [[735, "Fix wrapped search navigation and selection summaries", "open"]]
    ];
    var QUEUE = [[760, "Cancel stale searches"], [763, "Fix flaky SearchBar test on Linux"], [766, "Keep selection summaries after output"], [769, "Dirty only the updated rows on Windows"]];
    var cols = [[], [], [], [], []];

    function setBox(g, n, title, state) {
      g.__pr = { n: n, t: title, s: state };
      g.style.setProperty("--c", STATE[state][0]);
      g.querySelector("text").textContent = "#" + n;
    }
    function boxMarkup() {
      return '<rect class="ct-body" width="34" height="15" rx="1.6"/><path class="ct-rib" d="M4 3.5v8M30 3.5v8"/><rect class="ct-flash" x="-1" y="-1" width="36" height="17" rx="2.4"/><text x="17" y="10.4"></text>';
    }
    function addBox(ci, n, title, state) {
      var g = document.createElementNS(SVGNS, "g");
      g.setAttribute("class", "ct");
      g.innerHTML = boxMarkup();
      setBox(g, n, title, state);
      var k = cols[ci].length;
      g.setAttribute("transform", "translate(" + COLS[ci] + " " + (DECK - (k + 1) * 16 + 1) + ")");
      stacksG.appendChild(g);
      cols[ci].push(g);
      return g;
    }
    STACK.forEach(function (col, ci) { col.forEach(function (b) { addBox(ci, b[0], b[1], b[2]); }); });
    lift.innerHTML = boxMarkup();

    var tipFor = null;
    function showTip(g) {
      var pr = g.__pr, r = g.getBoundingClientRect(), b = yInner.getBoundingClientRect();
      tipFor = g;
      tip.querySelector(".tip-n").textContent = "#" + pr.n;
      tip.querySelector(".tip-t").textContent = pr.t;
      var s = tip.querySelector(".tip-s");
      s.textContent = STATE[pr.s][1];
      s.style.setProperty("--c", STATE[pr.s][0]);
      var x = r.left + r.width / 2 - b.left, w = tip.offsetWidth || 220;
      x = clamp(x, w / 2 + 4 - b.left, vw - b.left - w / 2 - 4);
      tip.style.left = x.toFixed(1) + "px";
      tip.style.top = (r.top - b.top).toFixed(1) + "px";
      tip.classList.add("is-on");
      stacksG.querySelectorAll(".is-hover").forEach(function (o) { o.classList.remove("is-hover"); });
      g.classList.add("is-hover");
    }
    function hideTip() {
      tipFor = null;
      tip.classList.remove("is-on");
      stacksG.querySelectorAll(".is-hover").forEach(function (o) { o.classList.remove("is-hover"); });
    }
    stacksG.addEventListener("pointerover", function (e) { var g = e.target.closest(".ct"); if (g && g !== tipFor) showTip(g); });
    stacksG.addEventListener("pointerout", function (e) { var g = e.target.closest(".ct"); if (g && !(e.relatedTarget && g.contains(e.relatedTarget))) hideTip(); });

    var sea = document.createElement("div");
    sea.className = "sea";
    sea.setAttribute("aria-hidden", "true");
    var seed = 7, rnd = function () { seed = (seed * 16807) % 2147483647; return (seed - 1) / 2147483646; };
    var stars = "";
    for (var si = 0; si < 18; si++) {
      var sx = rnd() * 100;
      if (sx > 30 && sx < 70) sx = sx < 50 ? sx - 26 : sx + 26;
      stars += '<i class="st" style="--x:' + clamp(sx, 1, 99).toFixed(2) + "%;--y:" + (10 + rnd() * 92).toFixed(1) + "px;--z:" + (1.1 + rnd() * 1.4).toFixed(2) + "px;--d:" + (2.4 + rnd() * 4.6).toFixed(2) + "s;--l:-" + (rnd() * 7).toFixed(2) + 's"></i>';
    }
    stars += '<i class="st big" style="--x:88.5%;--y:34px;--z:3px;--d:5.2s;--l:-2s"></i>';
    stars += '<i class="shoot"></i>';
    var gull = '<svg viewBox="0 0 16 7"><path d="M1 6 Q4.5 1.2 8 5 Q11.5 1.2 15 6"/></svg>';
    sea.innerHTML = '<div class="sea-stars">' + stars + "</div>" +
      '<div class="sea-clouds"><i class="cl c1"></i><i class="cl c2"></i><i class="cl c3"></i></div>' +
      '<div class="sea-gulls"><i class="gl g1">' + gull + '</i><i class="gl g2">' + gull + "</i></div>" +
      '<div class="sea-water"></div><div class="sea-line"></div><i class="sea-wave"></i><i class="sea-wave w2"></i>' +
      '<div class="sea-floats"><i class="fl" style="--c:#5dbe8a;--t:118s;--l:-38s"><i></i></i><i class="fl" style="--c:#9d8cf0;--t:156s;--l:-121s"><i></i></i><i class="fl" style="--c:#ee6f5f;--t:197s;--l:-12s"><i></i></i></div>' +
      '<div class="sea-fx"></div>';
    document.body.appendChild(sea);
    var fx = sea.querySelector(".sea-fx");

    var boat = document.createElement("button");
    boat.type = "button";
    boat.className = "boat";
    boat.setAttribute("aria-label", "PullYard boat: sail to the yard");
    boat.innerHTML = '<span class="boat-tilt"><span class="boat-hop"><span class="boat-bob"><span class="boat-flip">' +
      '<svg viewBox="440 340 460 420" aria-hidden="true" focusable="false"><defs><linearGradient id="bt-h" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#FB7185"/><stop offset="1" stop-color="#D61F4E"/></linearGradient></defs>' +
      '<g class="bt-cargo"><rect class="bt-box" x="486" y="500" width="94" height="66" rx="7"/><path class="bt-rib" d="M504 514v38M562 514v38"/></g>' +
      '<rect x="702" y="392" width="40" height="86" rx="8" fill="#E2E8F0"/><rect x="702" y="392" width="40" height="20" rx="6" fill="#FB7185"/>' +
      '<rect x="584" y="462" width="176" height="104" rx="16" fill="#F8FAFC"/><rect x="584" y="540" width="176" height="26" fill="#E2E8F0"/>' +
      '<rect class="bt-win" x="610" y="488" width="38" height="34" rx="8" fill="#1E293B"/><rect class="bt-win" x="664" y="488" width="38" height="34" rx="8" fill="#1E293B"/>' +
      '<path d="M470 566 L866 566 L800 728 L540 728 Z" fill="url(#bt-h)"/><path d="M470 566 L866 566 L857 590 L480 590 Z" fill="#FECDD3"/>' +
      '<circle cx="770" cy="642" r="15" fill="#FFE4E6" opacity=".9"/></svg></span></span></span></span>';
    var tilt = boat.querySelector(".boat-tilt"), hop = boat.querySelector(".boat-hop"), flip = boat.querySelector(".boat-flip"), cargoEl = boat.querySelector(".bt-cargo"), boatSvg = boat.querySelector("svg");

    var bubble = document.createElement("div");
    bubble.className = "ahoy";
    bubble.setAttribute("role", "status");

    var B = { x: 0, v: 0, face: 1, W: 58, H: 53, berth: 0, start: 40, maxY: 1, svgScale: 1, sc: 1, lastX: 0, dist: 0, cargo: null, qi: 0, merging: false, lastBig: 0, sv: 0, lastRaw: window.scrollY, init: false, key: "", tkey: "" };
    var yardOn = !hasIO;

    if (motion) {
      document.body.appendChild(boat);
    } else {
      boat.classList.add("is-static");
      yInner.appendChild(boat);
    }
    document.body.appendChild(bubble);

    function loadCargo(animate) {
      var q = QUEUE[B.qi++ % QUEUE.length];
      B.cargo = { n: q[0], t: q[1] };
      boat.style.setProperty("--cargo", STATE.open[0]);
      boat.classList.remove("is-unloaded");
      if (animate && cargoEl.animate) cargoEl.animate([{ transform: "translateY(-60px)", opacity: 0 }, { transform: "translateY(6px)", opacity: 1, offset: 0.7 }, { transform: "none", opacity: 1 }], { duration: 620, easing: "cubic-bezier(.3,.7,.3,1)" });
    }
    loadCargo(false);

    function vprog(y) { return clamp((y - (B.from || 0)) / Math.max(1, B.maxY - (B.from || 0)), 0, 1); }
    function targetX(y) { return B.start + (B.berth - B.start) * vprog(y); }
    function chimney() {
      var relx = B.face > 0 ? 0.613 : 0.387;
      return { x: B.x + (relx - 0.5) * B.W * B.sc, y: SEA_H - HZ - 0.733 * B.H * B.sc };
    }
    function tr(x, y, s) { return "translate3d(" + x.toFixed(1) + "px," + y.toFixed(1) + "px,0) scale(" + s + ")"; }
    function pool(cls, n, html) {
      var list = [];
      for (var i = 0; i < n; i++) {
        var e = document.createElement("i");
        e.className = cls;
        if (html) e.innerHTML = html;
        fx.appendChild(e);
        list.push(e);
      }
      var k = 0;
      return function () { k = (k + 1) % n; return list[k]; };
    }
    var nextPuff = pool("pf", 12), nextRing = pool("rg", 4), nextWake = pool("wk", 14, '<svg viewBox="0 0 18 6"><path d="M1 4.6 C4 1.4 7 1.4 9 3.4 S14 5.6 17 2.4"/></svg>');
    function puff(big, delay) {
      if (!motion) return;
      var c = chimney(), e = nextPuff(), dir = -B.face;
      var s0 = big ? 0.7 : 0.45, s1 = big ? 2.5 : 1.6, dx = dir * (big ? 30 : 16) + (Math.random() * 8 - 4), dy = big ? -54 : -36;
      e.animate([
        { transform: tr(c.x, c.y, s0), opacity: big ? 0.8 : 0.6 },
        { transform: tr(c.x + dx * 0.45, c.y + dy * 0.55, (s0 + s1) / 2), opacity: big ? 0.5 : 0.38, offset: 0.45 },
        { transform: tr(c.x + dx, c.y + dy, s1), opacity: 0 }
      ], { duration: big ? 2100 : 1800, delay: delay || 0, easing: "cubic-bezier(.2,.6,.3,1)", fill: "backwards" });
    }
    function bigPuff() { puff(true); puff(true, 150); puff(false, 320); }
    function wakeAt() {
      var e = nextWake(), dir = -B.face, sx = B.x + dir * 0.31 * B.W * B.sc, y = SEA_H - HZ + 1;
      e.animate([
        { transform: "translate3d(" + sx.toFixed(1) + "px," + y + "px,0) scale(" + (0.55 * dir) + ",.6)", opacity: 0.7 },
        { transform: "translate3d(" + (sx + dir * 12).toFixed(1) + "px," + (y + 3) + "px,0) scale(" + (1.5 * dir) + ",1)", opacity: 0 }
      ], { duration: 1300, easing: "cubic-bezier(.2,.7,.3,1)" });
    }
    function setFace(f) {
      B.face = f;
      flip.classList.toggle("is-back", f < 0);
    }

    var boatActor = {
      tick: function (dt, now, y) {
        var p = vprog(y), tx = targetX(y);
        var n = Math.ceil(dt / 0.008), h = dt / n, k = 26, c = 2 * Math.sqrt(k) * 0.95;
        for (var s = 0; s < n; s++) { B.v += (k * (tx - B.x) - c * B.v) * h; B.x += B.v * h; }
        var sv = (y - B.lastRaw) / dt;
        B.lastRaw = y;
        B.sv += (sv - B.sv) * damp(9, dt);
        if (Math.abs(B.sv) > 2600 && now - B.lastBig > 1200) { B.lastBig = now; bigPuff(); }
        if (B.v < -45 && B.face > 0) setFace(-1); else if (B.v > 45 && B.face < 0) setFace(1);
        B.dist += Math.abs(B.x - B.lastX);
        B.lastX = B.x;
        if (B.dist > 15 && Math.abs(B.v) > 28) { B.dist = 0; wakeAt(); }
        var settled = Math.abs(tx - B.x) < 0.25 && Math.abs(B.v) < 3 && Math.abs(B.sv) < 4;
        if (settled) { B.x = tx; B.v = 0; B.sv = 0; }
        B.sc = 1 + 0.28 * smooth((p - 0.9) / 0.1);
        var rot = clamp(-B.v * 0.0065, -6, 6);
        var css = "translate3d(" + (B.x - B.W / 2).toFixed(2) + "px,0,0)";
        if (css !== B.key) { B.key = css; boat.style.transform = css; }
        var tcss = "rotate(" + rot.toFixed(2) + "deg) scale(" + B.sc.toFixed(4) + ")";
        if (tcss !== B.tkey) { B.tkey = tcss; tilt.style.transform = tcss; }
        if (p > 0.995 && settled && B.cargo && !B.merging && yardOn) startMerge();
        if (p < 0.85 && !B.cargo && !B.merging) loadCargo(true);
        return !settled;
      }
    };

    var voyageScene = {
      on: true,
      measure: function () {
        B.W = boat.offsetWidth || 58;
        B.H = boat.offsetHeight || 53;
        var pad = parseFloat(getComputedStyle(yInner).paddingLeft) || 0;
        B.svgScale = Math.min(1, (yInner.clientWidth - pad * 2) / 440);
        ysvg.style.transform = B.svgScale < 1 ? "scale(" + B.svgScale.toFixed(4) + ")" : "";
        var r = ysvg.getBoundingClientRect();
        B.berth = r.left + BERTH * B.svgScale;
        B.start = clamp(vw * 0.07, 34, 150);
        B.maxY = Math.max(1, document.documentElement.scrollHeight - vh);
        var vf = document.querySelector("[data-voyage-from]");
        B.from = vf ? Math.max(0, docTop(vf) - vh * 0.4) : 0;
        if (!motion) {
          var b = yInner.getBoundingClientRect();
          boat.style.left = (B.berth - b.left - B.W / 2).toFixed(1) + "px";
          tilt.style.transform = "scale(1.28)";
          B.sc = 1.28;
          return;
        }
        if (!B.init) { B.init = true; B.x = B.lastX = targetX(window.scrollY); }
        wake(boatActor);
      },
      update: function () {}
    };
    scenes.push(voyageScene);
    onScrollHooks.push(function () { if (motion) wake(boatActor); });

    if (hasIO) {
      new IntersectionObserver(function (entries) {
        entries.forEach(function (e) {
          yardOn = e.isIntersecting;
          yard.classList.toggle("is-off", !yardOn);
          if (yardOn && motion) wake(boatActor);
        });
      }, { rootMargin: "0px 0px 40px 0px" }).observe(yard);
    }

    var M = null;
    function svgPoint(cx, cy) {
      var r = ysvg.getBoundingClientRect(), s = B.svgScale;
      return { x: (cx - r.left) / s, y: (cy - r.top) / s };
    }
    function startMerge() {
      var ci = -1, best = 99;
      cols.forEach(function (c, i) { if (c.length < MAXH && c.length < best) { best = c.length; ci = i; } });
      if (ci < 0) {
        ci = 0;
        cols[0].forEach(function (g) { g.classList.add("is-shipped"); setTimeout(function () { g.remove(); }, 420); });
        cols[0] = [];
      }
      var cr = cargoEl.getBoundingClientRect(), pt = svgPoint(cr.left + cr.width / 2, cr.top);
      B.merging = true;
      M = { t: 0, ci: ci, grabX: pt.x, grabY: pt.y - 3, s0: clamp(cr.width / B.svgScale / CW, 0.3, 1.2), grabbed: false, released: false, colX: COLS[ci] + CW / 2, landY: DECK - (cols[ci].length + 1) * 16 + 1 - 3, lastTx: TR_REST, sway: 0 };
      setBox(lift, B.cargo.n, B.cargo.t, "open");
      wake(mergeActor);
    }
    function seg(t, a, b) { return ease(clamp((t - a) / (b - a), 0, 1)); }
    var mergeActor = {
      tick: function (dt) {
        var m = M;
        if (!m) return false;
        m.t += dt * 1000;
        var t = m.t, tx, hy, sc = 1;
        if (t < 650) { tx = lerp(TR_REST, m.grabX, seg(t, 0, 650)); hy = HOOK_REST; }
        else if (t < 1100) { tx = m.grabX; hy = lerp(HOOK_REST, m.grabY, seg(t, 650, 1100)); }
        else if (t < 1750) { tx = m.grabX; hy = lerp(m.grabY, CARRY, seg(t, 1100, 1750)); sc = lerp(m.s0, 1, seg(t, 1100, 1750)); }
        else if (t < 2600) { tx = lerp(m.grabX, m.colX, seg(t, 1750, 2600)); hy = CARRY; }
        else if (t < 3050) { tx = m.colX; hy = lerp(CARRY, m.landY, seg(t, 2600, 3050)); }
        else if (t < 3450) { tx = m.colX; hy = lerp(m.landY, HOOK_REST, seg(t, 3050, 3450)); }
        else { tx = lerp(m.colX, TR_REST, seg(t, 3450, 4100)); hy = HOOK_REST; }
        if (!m.grabbed && t >= 1100) {
          m.grabbed = true;
          if (Math.abs(B.x - B.berth) > 8 || !B.cargo) {
            m.released = true;
            m.colX = m.grabX; m.landY = m.grabY;
            m.t = 3050;
          } else {
            boat.classList.add("is-unloaded");
            lift.style.display = "";
          }
        }
        if (m.grabbed && !m.released && t >= 3050) {
          m.released = true;
          lift.style.display = "none";
          var g = addBox(m.ci, B.cargo.n, B.cargo.t, "open");
          B.cargo = null;
          setTimeout(function () {
            setBox(g, g.__pr.n, g.__pr.t, "merged");
            g.classList.add("is-flash");
            showToast(m.colX, m.landY + 3);
            puff(false);
          }, 160);
        }
        var vel = (tx - m.lastTx) / Math.max(dt, 0.001);
        m.lastTx = tx;
        m.sway += (clamp(-vel * 0.05, -9, 9) - m.sway) * damp(6, dt);
        trolley.setAttribute("transform", "translate(" + tx.toFixed(2) + " 0)");
        cable.setAttribute("y2", hy.toFixed(2));
        hookG.setAttribute("transform", "translate(0 " + hy.toFixed(2) + ")");
        if (m.grabbed && !m.released) lift.setAttribute("transform", "translate(" + tx.toFixed(2) + " " + (hy + 3).toFixed(2) + ") rotate(" + m.sway.toFixed(2) + ") scale(" + sc.toFixed(3) + ") translate(-17 0)");
        if (m.t >= 4100) { M = null; B.merging = false; return false; }
        return true;
      }
    };
    var toastTimer = 0;
    function showToast(x, y) {
      var r = ysvg.getBoundingClientRect(), b = yInner.getBoundingClientRect(), s = B.svgScale;
      toast.style.left = (r.left - b.left + x * s).toFixed(1) + "px";
      toast.style.top = (r.top - b.top + y * s - 8).toFixed(1) + "px";
      toast.classList.add("is-on");
      clearTimeout(toastTimer);
      toastTimer = setTimeout(function () { toast.classList.remove("is-on"); }, 2600);
    }

    var honks = 0, bubbleTimer = 0;
    var ANCHOR = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true" focusable="false"><circle cx="12" cy="5" r="2.2"/><path d="M12 7.2V21M8 10.5h8M4.5 13.5c.7 4.3 3.7 7.5 7.5 7.5s6.8-3.2 7.5-7.5"/><path d="M3 15.5l1.5-2 2 1.4M21 15.5l-1.5-2-2 1.4"/></svg>';
    function ahoy() {
      bubble.innerHTML = ANCHOR + "<span><b>Ahoy, reviewer!</b><small>Five honks. The yard approves.</small></span>";
      var r = boatSvg.getBoundingClientRect(), x = r.left + r.width / 2, y = r.top - 14;
      if (r.bottom < 0 || r.top > vh) { x = vw / 2; y = vh - 150; }
      bubble.style.left = clamp(x, 130, vw - 130).toFixed(1) + "px";
      bubble.style.top = clamp(y, 90, vh - 20).toFixed(1) + "px";
      bubble.classList.add("is-on");
      clearTimeout(bubbleTimer);
      bubbleTimer = setTimeout(function () { bubble.classList.remove("is-on"); }, 3800);
    }
    function horn() {
      honks++;
      if (motion) {
        hop.animate([
          { transform: "none" },
          { transform: "translateY(-9px) rotate(-5deg)", offset: 0.32 },
          { transform: "translateY(1px) rotate(1.5deg)", offset: 0.72 },
          { transform: "none" }
        ], { duration: 680, easing: "cubic-bezier(.3,.7,.4,1)" });
        var c = chimney();
        for (var i = 0; i < 3; i++) {
          nextRing().animate([
            { transform: tr(c.x, c.y - 4, 0.3), opacity: 0.85 },
            { transform: tr(c.x - B.face * 6, c.y - 16, 2.6), opacity: 0 }
          ], { duration: 950, delay: i * 170, easing: "cubic-bezier(.2,.7,.3,1)", fill: "backwards" });
        }
        puff(false, 60); puff(false, 260);
      }
      if (honks % 5 === 0) ahoy();
    }
    function inBoat(x, y) {
      var r = boatSvg.getBoundingClientRect(), pad = 6;
      return x >= r.left - pad && x <= r.right + pad && y >= r.top - pad && y <= r.bottom + pad;
    }
    function voyage() {
      var wasSailing = sailingAtDown || !!(glide && glide.voyage);
      sailingAtDown = false;
      if (wasSailing) { stopGlide(); return; }
      horn();
      var max = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
      sailTo(window.scrollY >= max - 4 ? 0 : max);
    }
    boat.addEventListener("click", voyage);
    document.addEventListener("click", function (e) {
      if (e.defaultPrevented || boat.contains(e.target) || !e.detail) return;
      if (e.target.closest && e.target.closest(INTERACTIVE)) return;
      if (inBoat(e.clientX, e.clientY)) voyage();
    });
    document.addEventListener("keydown", function (e) {
      if (e.repeat || e.metaKey || e.ctrlKey || e.altKey || (e.key !== "h" && e.key !== "H")) return;
      var t = e.target;
      if (t && (t.isContentEditable || /^(INPUT|TEXTAREA|SELECT)$/.test(t.tagName) || (t.closest && t.closest("[role=application]")))) return;
      horn();
    });
    if (finePointer) {
      var hot = false, hp = null, hpRaf = 0;
      var checkHot = function () {
        hpRaf = 0;
        if (!hp) return;
        var on = inBoat(hp.x, hp.y) && !(hp.t && hp.t.closest && hp.t.closest(INTERACTIVE));
        if (on !== hot) { hot = on; boat.classList.toggle("is-hot", on); root.classList.toggle("boat-hot", on); }
      };
      document.addEventListener("pointermove", function (e) {
        hp = { x: e.clientX, y: e.clientY, t: e.target };
        if (!hpRaf) hpRaf = requestAnimationFrame(checkHot);
      }, { passive: true });
    }

    if (motion) {
      (function idlePuff() {
        setTimeout(function () {
          if (!document.hidden) puff(false);
          idlePuff();
        }, 3200 + Math.random() * 4200);
      })();
    }
  }

})();

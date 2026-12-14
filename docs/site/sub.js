(function () {
  var root = document.documentElement;
  var reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  var fine = window.matchMedia("(hover:hover) and (pointer:fine)").matches;
  function $$(s, el) { return Array.prototype.slice.call((el || document).querySelectorAll(s)); }
  function clamp(v, a, b) { return v < a ? a : v > b ? b : v; }
  if (!reduce) root.classList.add("motion");

  var g = document.createElement("div");
  g.className = "sub-grain"; g.setAttribute("aria-hidden", "true");
  document.body.appendChild(g);

  var h1 = document.querySelector(".head h1");
  if (h1 && !reduce && !h1.children.length) {
    var txt = h1.textContent, i = 0;
    h1.setAttribute("aria-label", txt);
    h1.innerHTML = txt.split(" ").map(function (w) {
      return '<span style="display:inline-block;white-space:nowrap" aria-hidden="true">' + w.split("").map(function (c) { return '<span class="lt" style="--i:' + (i++) + '">' + c + "</span>"; }).join("") + "</span>";
    }).join(" ");
    requestAnimationFrame(function () { requestAnimationFrame(function () { h1.classList.add("go"); }); });
  }

  var foot = document.querySelector("footer");
  var word = null;
  if (foot) {
    word = document.createElement("p");
    word.className = "sub-word"; word.setAttribute("aria-hidden", "true");
    word.innerHTML = "PullYard".split("").map(function (c, k) { return '<span style="--i:' + k + '">' + c + "</span>"; }).join("");
    foot.appendChild(word);
  }

  var items = $$(".head .lede, .head .row, .head .crumbs, main > *, .card, .release, .faq details, .final > *, section > .wrap > *");
  items = items.filter(function (el, k) { return items.indexOf(el) === k && !el.closest(".head h1"); });
  if ("IntersectionObserver" in window && !reduce) {
    items.forEach(function (el, k) { el.classList.add("sv"); });
    var io = new IntersectionObserver(function (es) {
      es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add("in"); io.unobserve(e.target); } });
    }, { rootMargin: "0px 0px -6% 0px" });
    items.forEach(function (el) { io.observe(el); });
  }

  if (word && !reduce) {
    var tick = function () {
      var r = word.getBoundingClientRect(), H = innerHeight;
      var k = clamp((H - r.top) / (r.height * 1.6), 0, 1);
      word.style.setProperty("--fw", (1 - Math.pow(1 - k, 3)).toFixed(4));
    };
    addEventListener("scroll", function () { requestAnimationFrame(tick); }, { passive: true });
    tick();
  } else if (word) word.style.setProperty("--fw", 1);

  if (fine && !reduce) {
    root.classList.add("sub-cur");
    var fr = document.createElement("div"), pt = document.createElement("div");
    fr.className = "cur-frame"; fr.innerHTML = '<i class="c1"></i><i class="c2"></i><i class="c3"></i><i class="c4"></i>';
    pt.className = "cur-pt";
    document.body.appendChild(fr); document.body.appendChild(pt);
    var mx = innerWidth / 2, my = innerHeight / 2, fx = mx, fy = my, fw = 22, fh = 22, lock = null;
    document.addEventListener("pointermove", function (e) {
      mx = e.clientX; my = e.clientY;
      lock = e.target.closest ? e.target.closest("a,button,summary") : null;
      fr.classList.toggle("lock", !!lock);
    }, { passive: true });
    (function loop() {
      requestAnimationFrame(loop);
      var tx, ty, tw, th;
      if (lock) { var r = lock.getBoundingClientRect(); if (r.width > innerWidth * 0.7) r = { left: mx - 60, top: r.top, width: 120, height: r.height }; tx = r.left - 6; ty = r.top - 6; tw = r.width + 12; th = r.height + 12; }
      else { tx = mx - 11; ty = my - 11; tw = 22; th = 22; }
      fx += (tx - fx) * 0.26; fy += (ty - fy) * 0.26; fw += (tw - fw) * 0.26; fh += (th - fh) * 0.26;
      fr.style.transform = "translate(" + fx.toFixed(1) + "px," + fy.toFixed(1) + "px)";
      fr.style.width = fw.toFixed(1) + "px"; fr.style.height = fh.toFixed(1) + "px";
      pt.style.transform = "translate(" + mx + "px," + my + "px)";
    })();
  }
})();

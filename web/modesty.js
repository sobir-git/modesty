/* modesty for the web (Apache-2.0):
   checks the photos of a page in the visitor's browser and blurs revealing
   ones. No photo leaves the browser. */
(function (root) {
  "use strict";

  var MODEL = "a24577edb523db58"; // the start of the model's SHA-256: a new model forgets old scores
  var THRESHOLD = 0.455037385225296;
  var STORE = "modesty:" + MODEL, KEEP = 3000;
  var EYE = "M10 5.4 C15.5 4.3 19.6 8 21.6 12 Q20.5 14.4 18.7 15.8 M14 18.6 C8.5 19.7 4.4 16 2.4 12 Q3.5 9.6 5.3 8.2 M9.3 10.1 C7.5 13.2 10.6 16.4 13.8 14.7 M3.6 3.6 L20.4 20.4";
  var LARGEST = 1600; // longer sides are drawn smaller before the check

  // One photo of the Alibaba CDN in all its sizes: the address without the
  // size at its end. Null for other hosts.
  function variantKey(url) {
    var u;
    try { u = new URL(url, location.href); } catch (e) { return null; }
    if (!/(^|\.)alicdn\.com$/.test(u.hostname)) return null;
    var cut = /\.(?:jpe?g|png|webp|gif)_/i.exec(u.pathname);
    return u.hostname + (cut ? u.pathname.slice(0, cut.index + cut[0].length - 1) : u.pathname);
  }

  // A short name for a long address (cyrb53).
  function short(text) {
    var a = 0xdeadbeef, b = 0x41c6ce57;
    for (var i = 0; i < text.length; i++) {
      var c = text.charCodeAt(i);
      a = Math.imul(a ^ c, 2654435761);
      b = Math.imul(b ^ c, 1597334677);
    }
    a = Math.imul(a ^ (a >>> 16), 2246822507) ^ Math.imul(b ^ (b >>> 13), 3266489909);
    b = Math.imul(b ^ (b >>> 16), 2246822507) ^ Math.imul(a ^ (a >>> 13), 3266489909);
    return (4294967296 * (2097151 & b) + (a >>> 0)).toString(36);
  }

  // The scores of photos checked before, oldest first.
  function Scores() {
    this.map = new Map();
    try { this.map = new Map(JSON.parse(localStorage.getItem(STORE) || "[]")); } catch (e) { /* no storage: this page only */ }
  }
  Scores.prototype.get = function (key) { return this.map.get(short(key)); };
  Scores.prototype.set = function (key, score) {
    this.map.set(short(key), Math.round(score * 1e4) / 1e4);
    var self = this;
    clearTimeout(this.timer);
    this.timer = setTimeout(function () { self.save(); }, 500);
  };
  Scores.prototype.save = function () {
    clearTimeout(this.timer);
    var extra = this.map.size - KEEP, map = this.map;
    if (extra > 0) Array.from(map.keys()).slice(0, extra).forEach(function (k) { map.delete(k); });
    try { localStorage.setItem(STORE, JSON.stringify(Array.from(map))); } catch (e) { /* full or forbidden */ }
  };

  // Runs in a worker, so that the page never waits for the model.
  function worker() {
    var net, load, address;
    var simd = [0, 97, 115, 109, 1, 0, 0, 0, 1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 10, 1, 8, 0, 65, 0, 253, 15, 253, 98, 11];
    function start() {
      load = load || fetch(WebAssembly.validate(new Uint8Array(simd)) ? address[0] : address[1]).then(function (r) {
        if (!r.ok) throw new Error("http_" + r.status);
        return r.arrayBuffer();
      }).then(function (b) { return WebAssembly.instantiate(b); }).then(function (m) { net = m.instance.exports; });
      return load.catch(function (e) { load = null; throw e; }); // the next photo tries again
    }
    self.onmessage = function (ev) {
      var d = ev.data;
      if (d.address) { address = d.address; start().catch(function () {}); return; }
      start().then(function () {
        var w = d.width, h = d.height, rgba = d.rgba;
        if (d.bitmap) {
          var g = new OffscreenCanvas(w, h).getContext("2d", { willReadFrequently: true });
          g.fillStyle = "#fff"; g.fillRect(0, 0, w, h); g.drawImage(d.bitmap, 0, 0, w, h);
          rgba = g.getImageData(0, 0, w, h).data;
        }
        var at = net.pixels(w, h);
        if (!at) throw new Error("size");
        new Uint8Array(net.memory.buffer, at, w * h * 4).set(rgba);
        var score = net.score(w, h);
        if (!(score >= 0 && score <= 1)) throw new Error("score");
        postMessage({ id: d.id, score: score });
      }).catch(function (e) {
        postMessage({ id: d.id, error: net ? "check" : "model", detail: String(e && e.message || e).slice(0, 60) });
      });
    };
  }

  function canvas(w, h) {
    var c = document.createElement("canvas");
    c.width = w; c.height = h;
    return c;
  }

  // The blurred stand-in: the photo at 24 pixels, smoothed, a light wash and
  // a small crossed-out eye. The page gets this picture in place of the photo.
  function blurred(img) {
    var w = img.naturalWidth, h = img.naturalHeight, k = 24 / Math.min(w, h);
    var sw = Math.max(1, Math.round(Math.min(w * k, 240))), sh = Math.max(1, Math.round(Math.min(h * k, 240)));
    var small = canvas(sw, sh), g = small.getContext("2d");
    g.fillStyle = "#fff"; g.fillRect(0, 0, sw, sh);
    g.imageSmoothingQuality = "high";
    // In halves: some browsers read only a few pixels when they shrink a lot.
    var from = img, fw = w, fh = h;
    while (fw > sw * 2 && fh > sh * 2) {
      var half = canvas(Math.ceil(fw / 2), Math.ceil(fh / 2));
      half.getContext("2d").drawImage(from, 0, 0, half.width, half.height);
      from = half; fw = half.width; fh = half.height;
    }
    g.drawImage(from, 0, 0, sw, sh);
    var pic = g.getImageData(0, 0, sw, sh);
    for (var i = 0; i < 3; i++) { smooth(pic.data, sw, sh, 1, sw, 4); smooth(pic.data, sh, sw, sw, 1, 4); }
    g.putImageData(pic, 0, 0);

    // As large as it is shown, so that the eye is sharp.
    var box = img.getBoundingClientRect(), side = Math.min(box.width || 200, box.height || box.width || 200);
    var zoom = Math.max(4, Math.min(side * Math.min(root.devicePixelRatio || 1, 2), 1000) / 24);
    zoom = Math.min(zoom, 4000 / Math.max(sw, sh));
    var bw = Math.round(sw * zoom), bh = Math.round(sh * zoom), out = canvas(bw, bh);
    g = out.getContext("2d");
    g.imageSmoothingQuality = "high";
    g.drawImage(small, 0, 0, bw, bh);
    g.fillStyle = matchMedia("(prefers-color-scheme: dark)").matches ? "rgba(0,0,0,.2)" : "rgba(255,255,255,.25)";
    g.fillRect(0, 0, bw, bh);
    if (side >= 56) {
      // 36 pixels on the page, whatever size the photo is shown at.
      var r = 18 * Math.min(bw, bh) / side;
      g.translate(bw / 2, bh / 2);
      g.beginPath(); g.arc(0, 0, r, 0, 7); g.fillStyle = "rgba(0,0,0,.28)"; g.fill();
      g.scale(r / 21.6, r / 21.6); g.translate(-12, -12);
      g.strokeStyle = "#fff"; g.lineCap = g.lineJoin = "round"; g.lineWidth = 2;
      g.stroke(new Path2D(EYE));
    }
    return out.toDataURL("image/jpeg", 0.92);
  }

  // One pass of a box blur, 9 pixels wide, along each line.
  function smooth(d, n, lines, step, jump, reach) {
    var line = new Float32Array(n);
    for (var l = 0; l < lines; l++) for (var c = 0; c < 3; c++) {
      for (var i = 0; i < n; i++) line[i] = d[(l * jump + i * step) * 4 + c];
      for (i = 0; i < n; i++) {
        var sum = 0;
        for (var j = i - reach; j <= i + reach; j++) sum += line[Math.max(0, Math.min(n - 1, j))];
        d[(l * jump + i * step) * 4 + c] = sum / (2 * reach + 1);
      }
    }
  }

  /* Checks every photo that matches `photos`. Such an <img> carries
     crossorigin="anonymous" and an empty data-modesty; the page's style hides
     it until data-modesty says "safe" or "blurred" ("wait": being checked;
     "failed": the photo cannot be read, it stays hidden).
     options: wasm and wasmOld (the addresses of modesty.wasm and
     modesty-nosimd.wasm), photos, threshold.
     Returns {stats, watch(image)}; watch is for an image added later. */
  function start(options) {
    var scores = new Scores(), limit = options.threshold || THRESHOLD;
    var waiting = new Map(), ids = 0, checker = null, reason = "";
    // wait: milliseconds from the first checked photo's arrival to its verdict.
    var stats = { safe: 0, blurred: 0, failed: {}, wait: null };

    function helper() {
      if (checker || reason) return checker;
      try {
        checker = new Worker(URL.createObjectURL(new Blob(["(" + worker + ")()"], { type: "text/javascript" })));
        checker.postMessage({ address: [options.wasm, options.wasmOld].map(function (a) { return new URL(a, location.href).href; }) });
        checker.onmessage = function (ev) {
          var job = waiting.get(ev.data.id);
          waiting.delete(ev.data.id);
          if (job) job(ev.data);
        };
        checker.onerror = function () { broken("worker"); };
      } catch (e) { broken("worker"); }
      return checker;
    }
    function broken(why) {
      reason = why; checker = null;
      waiting.forEach(function (job) { job({ error: why }); });
      waiting.clear();
    }

    function show(img) { img.dataset.modesty = "safe"; stats.safe++; }
    function cover(img) {
      try {
        var src = blurred(img);
        img.dataset.modesty = "blurred";
        img.removeAttribute("srcset");
        img.src = src;
      } catch (e) { img.dataset.modesty = "failed"; }
    }
    // Nothing unchecked is shown: what cannot be checked is blurred.
    function fail(img, why) {
      stats.failed[why] = (stats.failed[why] || 0) + 1;
      cover(img);
    }
    function settle(img, group, score) {
      if (score < limit) { show(img); return; }
      stats.blurred++;
      cover(img);
      if (!group || scores.get(group) !== undefined) return;
      // The same photo in another size, shown before: revealing too.
      scores.set(group, score);
      document.querySelectorAll('img[data-modesty="safe"]').forEach(function (other) {
        if (variantKey(other.currentSrc || other.src) === group && other.complete) cover(other);
      });
    }

    function check(img, key, group, again) {
      if (!helper()) { fail(img, reason); return; }
      var w = img.naturalWidth, h = img.naturalHeight, k = Math.min(1, LARGEST / Math.max(w, h));
      if (!w || !h) { fail(img, "read"); return; }
      w = Math.max(1, Math.round(w * k)); h = Math.max(1, Math.round(h * k));
      var id = ++ids, began = performance.now();
      waiting.set(id, function (answer) {
        if (answer.error === "model" && !again) { // the network, most likely: once more
          setTimeout(function () { check(img, key, group, true); }, 2000);
          return;
        }
        if (answer.error) { fail(img, answer.error); return; }
        if (stats.wait === null) stats.wait = Math.round(performance.now() - began);
        scores.set(key, answer.score);
        settle(img, group, answer.score);
      });
      var send = function (bitmap) {
        if (!checker) return;
        if (bitmap) { checker.postMessage({ id: id, width: w, height: h, bitmap: bitmap }, [bitmap]); return; }
        try {
          var g = canvas(w, h).getContext("2d", { willReadFrequently: true });
          g.fillStyle = "#fff"; g.fillRect(0, 0, w, h); g.drawImage(img, 0, 0, w, h);
          var rgba = g.getImageData(0, 0, w, h).data;
          checker.postMessage({ id: id, width: w, height: h, rgba: rgba }, [rgba.buffer]);
        } catch (e) { waiting.delete(id); fail(img, "read"); }
      };
      if (root.OffscreenCanvas && root.createImageBitmap) createImageBitmap(img).then(send, function () { send(null); });
      else send(null);
    }

    // What is known without the model; an obscured photo is so in every size.
    function known(url, group) {
      var all = group ? scores.get(group) : undefined;
      return all === undefined ? scores.get(url) : all;
    }
    function watch(img) {
      if (img.dataset.modesty) return;
      img.dataset.modesty = "wait";
      var url = img.currentSrc || img.src, score = known(url, variantKey(url));
      if (score < limit) { show(img); return; }
      if (score === undefined) helper(); // the model loads while the photo does
      var ready = function () {
        url = img.currentSrc || img.src;
        var group = variantKey(url);
        score = known(url, group);
        if (score === undefined) check(img, url, group);
        else settle(img, group, score);
      };
      if (img.complete && img.naturalWidth) ready();
      else {
        img.addEventListener("load", ready, { once: true });
        img.addEventListener("error", function () { if (img.dataset.modesty === "wait") fail(img, "load"); }, { once: true });
      }
    }

    document.querySelectorAll(options.photos).forEach(watch);
    addEventListener("pagehide", function () { scores.save(); });
    return { stats: stats, watch: watch };
  }

  root.modesty = { start: start, variantKey: variantKey };
})(window);

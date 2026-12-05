/* Grove: gentle study habits for the handbook. Everything lives in this browser's localStorage; nothing is sent
   anywhere. Features:
   - the "Progress" checkboxes at the top of each chapter are clickable and remembered
   - an end-of-chapter card: mark the chapter done, see the part's progress, go to the next chapter
   - reading time counted only while the tab is visible and you have scrolled, clicked or typed in the last 90 s
   - a daily goal and a streak, shown in the header; a dashboard page with a garden of finished chapters
   - "pick up where you left off" on the home page, and a button to jump back to where you stopped on a chapter
   - spaced review: finished chapters come back for a self-check after 3, 7 and 21 days
   - a 20-20-20 eye-break reminder after a stretch of continuous reading (can be switched off) */
(function () {
  'use strict';
  var KEY = 'grove.v1';
  var DEFAULTS = { goal: 25, breaks: true, breakEvery: 25, art: true };
  var REVIEW_DAYS = [3, 7, 21];

  function load() {
    var s;
    try { s = JSON.parse(localStorage.getItem(KEY)) || {}; } catch (e) { s = {}; }
    s.days = s.days || {}; s.done = s.done || {}; s.checks = s.checks || {}; s.pos = s.pos || {};
    s.chapterSec = s.chapterSec || {}; s.settings = Object.assign({}, DEFAULTS, s.settings || {});
    return s;
  }
  var S = load();
  function save() { try { localStorage.setItem(KEY, JSON.stringify(S)); } catch (e) { /* storage full or blocked */ } }

  function dayKey(d) { d = d || new Date(); return d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0'); }
  function today() { var k = dayKey(); S.days[k] = S.days[k] || { sec: 0, done: [] }; return S.days[k]; }
  function daysAgo(n) { var d = new Date(); d.setDate(d.getDate() - n); return dayKey(d); }
  function minutes(sec) { return Math.floor(sec / 60); }

  function siteBase() {
    try { var c = JSON.parse(document.getElementById('__config').textContent); return new URL(c.base + '/', location.href).href; }
    catch (e) { return new URL('/', location.href).href; }
  }
  var BASE = siteBase();
  function pagePath(href) { return new URL(href, location.href).pathname.replace(/index\.html$/, ''); }
  var HERE = pagePath(location.href);

  /* ---------- chapters from the navigation ---------- */
  var CH_RE = /^([A-N])(\d{1,2})\s+(.+)$/;
  function chaptersFromNav() {
    var out = [], seen = {}, parts = {};
    // Part headings ("I. Network Engineering") are labels or links depending on whether the part has an index page.
    document.querySelectorAll('.md-nav--primary .md-nav__link, .md-nav--primary .md-nav__title').forEach(function (l) {
      var m = l.textContent.trim().replace(/\s+/g, ' ').match(/^([A-N])\.\s+(.+)$/);
      if (m && !parts[m[1]]) parts[m[1]] = m[2];
    });
    document.querySelectorAll('.md-nav--primary a.md-nav__link').forEach(function (a) {
      var t = a.textContent.trim().replace(/\s+/g, ' '), m = t.match(CH_RE);
      if (!m || seen[m[1] + m[2]]) return;
      seen[m[1] + m[2]] = 1;
      out.push({ id: m[1] + m[2], part: m[1], title: m[3], href: a.href, path: pagePath(a.href) });
    });
    return { list: out, parts: parts };
  }
  var NAV = chaptersFromNav();
  var h1 = document.querySelector('.md-content article h1');
  var THIS = null;
  if (h1) {
    var h1c = h1.cloneNode(true); h1c.querySelectorAll('.headerlink').forEach(function (x) { x.remove(); });   // drop the ¶ anchor
    var m = h1c.textContent.trim().match(CH_RE);
    if (m) THIS = { id: m[1] + m[2], part: m[1], title: m[3] };
  }

  /* ---------- streak ---------- */
  function qualifies(k) { var d = S.days[k]; return !!d && (d.sec >= Math.min(10, S.settings.goal) * 60 || (d.done && d.done.length > 0)); }
  function streak() {
    var n = 0, i = qualifies(dayKey()) ? 0 : 1;
    while (qualifies(daysAgo(i))) { n++; i++; }
    return n;
  }

  /* ---------- toasts ---------- */
  function toast(title, text, actions, ms) {
    var old = document.querySelector('.grove-toast'); if (old) old.remove();
    var t = document.createElement('div'); t.className = 'grove-toast'; t.setAttribute('role', 'status');
    t.innerHTML = '<b></b><span></span>'; t.querySelector('b').textContent = title; t.querySelector('span').textContent = text;
    if (actions && actions.length) {
      var row = document.createElement('div'); row.className = 'grove-toast-actions';
      actions.forEach(function (a) {
        var b = document.createElement('button'); b.className = 'grove-btn' + (a.ghost ? ' grove-btn--ghost' : ''); b.textContent = a.label;
        b.onclick = function () { a.fn && a.fn(); t.remove(); }; row.appendChild(b);
      });
      t.appendChild(row);
    }
    document.body.appendChild(t); requestAnimationFrame(function () { t.classList.add('show'); });
    if (ms) setTimeout(function () { t.classList.remove('show'); setTimeout(function () { t.remove(); }, 500); }, ms);
  }

  /* ---------- header pill ---------- */
  var LEAF = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M17 8C8 10 5.9 16.17 3.82 21.34l1.89.66.95-2.3c.48.17.98.3 1.34.3C19 20 22 3 22 3c-1 2-8 2.25-13 3.25S2 11.5 2 13.5s1.75 3.75 1.75 3.75C7 8 17 8 17 8z"/></svg>';
  var pill;
  function renderPill() {
    var inner = document.querySelector('.md-header__inner'); if (!inner) return;
    if (!pill) {
      pill = document.createElement('a'); pill.className = 'grove-pill'; pill.href = BASE + 'progress/';
      var anchor = inner.querySelector('.md-header__option') || inner.querySelector('.md-search');
      inner.insertBefore(pill, anchor);
    }
    var min = minutes(today().sec), goal = S.settings.goal, frac = Math.min(1, min / goal), st = streak();
    var r = 9, c = 2 * Math.PI * r;
    pill.title = 'Streak: ' + st + ' day' + (st === 1 ? '' : 's') + ' · today ' + min + ' of ' + goal + ' minutes · open your progress';
    pill.innerHTML = LEAF + '<span class="grove-pill-text">' + st + 'd</span>' +
      '<svg class="grove-ring" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="' + r + '" fill="none" stroke="currentColor" stroke-opacity="0.25" stroke-width="3"/>' +
      '<circle cx="12" cy="12" r="' + r + '" fill="none" stroke="currentColor" stroke-width="3" stroke-linecap="round" stroke-dasharray="' + (c * frac) + ' ' + c + '" transform="rotate(-90 12 12)"/></svg>' +
      '<span class="grove-pill-text">' + min + '/' + goal + ' min</span>';
  }

  /* ---------- active reading time and eye breaks ---------- */
  var lastActive = Date.now(), streakSec = 0, goalShown = today().sec >= S.settings.goal * 60;
  ['scroll', 'mousemove', 'keydown', 'click', 'touchstart'].forEach(function (ev) {
    window.addEventListener(ev, function () { if (Date.now() - lastActive > 5 * 60 * 1000) streakSec = 0; lastActive = Date.now(); }, { passive: true });
  });
  setInterval(function () {
    if (document.visibilityState !== 'visible' || Date.now() - lastActive > 90 * 1000) return;
    today().sec += 5; streakSec += 5;
    if (THIS) S.chapterSec[THIS.id] = (S.chapterSec[THIS.id] || 0) + 5;
    save(); renderPill();
    if (!goalShown && today().sec >= S.settings.goal * 60) {
      goalShown = true;
      toast('Daily goal reached', S.settings.goal + ' minutes today. Anything more is a bonus; stopping here is fine too.', null, 9000);
    }
    if (S.settings.breaks && streakSec >= S.settings.breakEvery * 60) {
      streakSec = 0;
      toast('Rest your eyes', 'You have been reading for ' + S.settings.breakEvery + ' minutes. Look at something about 6 metres away for 20 seconds, blink a few times, maybe stretch.',
        [{ label: 'Done' }, { label: 'Turn off reminders', ghost: true, fn: function () { S.settings.breaks = false; save(); } }]);
    }
  }, 5000);

  /* ---------- the Progress checkboxes ---------- */
  function wireChecks() {
    var boxes = document.querySelectorAll('.md-typeset .task-list-item input[type="checkbox"]');
    if (!boxes.length) return;
    var saved = S.checks[HERE] || [];
    boxes.forEach(function (b, i) {
      b.disabled = false; b.checked = !!saved[i];
      var li = b.closest('.task-list-item');
      if (li) {   // the whole line toggles, not only the small box
        li.classList.add('grove-goal');
        li.addEventListener('click', function (e) {
          if (e.target.closest('label, a, input')) return;
          b.checked = !b.checked; b.dispatchEvent(new Event('change'));
        });
      }
      b.addEventListener('change', function () {
        S.checks[HERE] = Array.prototype.map.call(boxes, function (x) { return x.checked; }); save();
        var all = Array.prototype.every.call(boxes, function (x) { return x.checked; });
        if (all && THIS && !S.done[THIS.id]) {
          toast('Every goal ticked', 'Ready to mark ' + THIS.id + ' as done?', [{ label: 'Mark done', fn: function () { setDone(true); } }, { label: 'Not yet', ghost: true }]);
        }
      });
    });
  }

  /* ---------- chapter done, up next ---------- */
  var card;
  function partStats(letter) {
    var inPart = NAV.list.filter(function (c) { return c.part === letter; });
    return { total: inPart.length, done: inPart.filter(function (c) { return S.done[c.id]; }).length };
  }
  function setDone(on) {
    if (!THIS) return;
    var t = today();
    if (on) {
      S.done[THIS.id] = { t: Date.now(), path: HERE, title: THIS.title, reviews: [] };
      if (t.done.indexOf(THIS.id) < 0) t.done.push(THIS.id);
      var p = partStats(THIS.part), total = NAV.list.filter(function (c) { return S.done[c.id]; }).length;
      if (p.total && p.done === p.total) toast('Part ' + THIS.part + ' complete', 'Every chapter in this part is done. ' + total + ' of ' + NAV.list.length + ' chapters in your grove.', null, 10000);
      else toast('A new leaf in your grove', THIS.id + ' done. Part ' + THIS.part + ': ' + p.done + ' of ' + p.total + '. It comes back for a short self-check in ' + REVIEW_DAYS[0] + ' days.', null, 8000);
    } else {
      delete S.done[THIS.id]; t.done = t.done.filter(function (x) { return x !== THIS.id; });
    }
    save(); renderCard(); renderPill();
  }
  function renderCard() {
    if (!THIS) return;
    var article = document.querySelector('.md-content__inner'); if (!article) return;
    if (!card) { card = document.createElement('div'); card.className = 'grove-card'; article.appendChild(card); }
    var done = !!S.done[THIS.id], p = partStats(THIS.part), next = document.querySelector('a.md-footer__link--next');
    var nextTitle = next ? (next.querySelector('.md-ellipsis') || next).textContent.trim() : '';
    var spent = minutes(S.chapterSec[THIS.id] || 0);
    card.innerHTML = '';
    var left = document.createElement('div');
    left.innerHTML = '<p><b></b></p><p class="grove-meta"></p>';
    left.querySelector('b').textContent = done ? 'Done. Nicely grown.' : 'Finished reading?';
    left.querySelector('.grove-meta').textContent = 'Part ' + THIS.part + ': ' + p.done + ' of ' + p.total + ' chapters done' + (spent ? ' · ' + spent + ' min on this chapter' : '');
    var right = document.createElement('div'); right.style.display = 'flex'; right.style.gap = '0.6em'; right.style.flexWrap = 'wrap';
    var btn = document.createElement('button'); btn.className = 'grove-btn' + (done ? ' grove-done' : '');
    btn.textContent = done ? 'Done ✓ (undo)' : 'Mark chapter done';
    btn.onclick = function () { setDone(!done); };
    right.appendChild(btn);
    if (next) {
      var a = document.createElement('a'); a.className = 'grove-btn grove-btn--ghost grove-next'; a.href = next.href;
      a.textContent = 'Up next: ' + nextTitle + ' →'; right.appendChild(a);
    }
    card.appendChild(left); card.appendChild(right);
  }

  /* ---------- where you left off ---------- */
  function trackPosition() {
    if (!THIS) return;
    S.last = { path: HERE, href: location.href.split('#')[0], title: THIS.id + ' ' + THIS.title, t: Date.now() }; save();
    var saved = S.pos[HERE];
    if (saved && saved > 0.08 && saved < 0.95 && !location.hash) {
      var b = document.createElement('button'); b.className = 'grove-btn grove-jump';
      b.textContent = 'Jump back to where you stopped (' + Math.round(saved * 100) + '%)';
      b.onclick = function () { window.scrollTo({ top: saved * (document.documentElement.scrollHeight - innerHeight), behavior: 'smooth' }); b.remove(); };
      document.body.appendChild(b);
      setTimeout(function () { b.remove(); }, 15000);
      window.addEventListener('scroll', function once() { if (scrollY > 400) { b.remove(); window.removeEventListener('scroll', once); } }, { passive: true });
    }
    var tmr;
    window.addEventListener('scroll', function () {
      clearTimeout(tmr);
      tmr = setTimeout(function () {
        var h = document.documentElement.scrollHeight - innerHeight;
        if (h > 0) { S.pos[HERE] = Math.min(1, scrollY / h); save(); }
      }, 400);
    }, { passive: true });
  }

  /* ---------- spaced review ---------- */
  function dueReviews() {
    var now = Date.now(), out = [];
    Object.keys(S.done).forEach(function (id) {
      var d = S.done[id], n = (d.reviews || []).length;
      if (n >= REVIEW_DAYS.length) return;
      var due = d.t + REVIEW_DAYS[n] * 86400000;
      if (now >= due) out.push({ id: id, d: d, overdue: now - due });
    });
    return out.sort(function (a, b) { return b.overdue - a.overdue; });
  }
  function reviewLink(r) {
    var ch = NAV.list.filter(function (c) { return c.id === r.id; })[0];
    var a = document.createElement('a'); a.href = (ch ? ch.href : r.d.path) + '#self-check';
    a.textContent = r.id + ' ' + (ch ? ch.title : r.d.title);
    a.onclick = function () { (S.done[r.id].reviews = S.done[r.id].reviews || []).push(Date.now()); save(); };
    return a;
  }
  function nextUnread() {
    var lastDoneIdx = -1;
    NAV.list.forEach(function (c, i) { if (S.done[c.id]) lastDoneIdx = i; });
    for (var i = lastDoneIdx + 1; i < NAV.list.length; i++) if (!S.done[NAV.list[i].id]) return NAV.list[i];
    return NAV.list.filter(function (c) { return !S.done[c.id]; })[0];
  }

  /* ---------- home page: pick up where you left off ---------- */
  function renderResume() {
    var el = document.getElementById('grove-resume'); if (!el) return;
    el.className = 'grove-resume'; el.innerHTML = '';
    var p = document.createElement('p');
    var lastId = S.last && (S.last.title.match(/^([A-N]\d{1,2})\s/) || [])[1];
    var lastFinished = S.last && ((lastId && S.done[lastId]) || (S.pos[S.last.path] || 0) >= 0.95);
    if (S.last && S.last.path !== HERE && !lastFinished) {
      p.append('Pick up where you left off: ');
      var a = document.createElement('a'); a.href = S.last.href; a.textContent = S.last.title; p.appendChild(a);
      var pct = S.pos[S.last.path]; if (pct) p.append(' (' + Math.round(pct * 100) + '% read)');
    } else {
      var n = nextUnread();
      p.append(n ? (S.last ? 'Up next: ' : 'Start here: ') : 'Every chapter is done. ');
      if (n) { var a2 = document.createElement('a'); a2.href = n.href; a2.textContent = n.id + ' ' + n.title; p.appendChild(a2); }
    }
    el.appendChild(p);
    var due = dueReviews();
    if (due.length) {
      var q = document.createElement('p'); q.append('Ready for a 5-minute review: ');
      due.slice(0, 3).forEach(function (r, i) { if (i) q.append(', '); q.appendChild(reviewLink(r)); });
      el.appendChild(q);
    }
    var s = document.createElement('p'); s.className = 'grove-meta';
    var st = streak(); s.textContent = 'Streak ' + st + (st === 1 ? ' day' : ' days') + ' · today ' + minutes(today().sec) + ' of ' + S.settings.goal + ' minutes · ';
    var d = document.createElement('a'); d.href = BASE + 'progress/'; d.textContent = 'your grove'; s.appendChild(d);
    el.appendChild(s);
  }

  /* ---------- dashboard ---------- */
  function renderDashboard() {
    var el = document.getElementById('grove-dashboard'); if (!el) return;
    var doneN = NAV.list.filter(function (c) { return S.done[c.id]; }).length, total = 0;
    Object.keys(S.days).forEach(function (k) { total += S.days[k].sec || 0; });
    var html = '<div class="grove-dash">' +
      stat(streak() + (streak() === 1 ? ' day' : ' days'), 'current streak (10 minutes or one chapter a day)') +
      stat(minutes(today().sec) + ' / ' + S.settings.goal + ' min', 'today') +
      stat(Math.round(total / 360) / 10 + ' h', 'reading time, all days') +
      stat(doneN + ' / ' + NAV.list.length, 'chapters done') + '</div>';
    html += '<h2>Your grove</h2><p class="grove-meta">One leaf per chapter, in reading order. Green: done; amber: done today.</p><div class="grove-garden">';
    NAV.list.forEach(function (c) {
      var d = S.done[c.id], cls = d ? (dayKey(new Date(d.t)) === dayKey() ? 'today' : 'on') : '';
      html += '<a href="' + c.href + '" title="' + esc(c.id + ' ' + c.title) + '"><i class="' + cls + '"></i></a>';
    });
    html += '</div><h2>The last four weeks</h2><div class="grove-days">';
    for (var i = 27; i >= 0; i--) {
      var k = daysAgo(i), m = minutes((S.days[k] || {}).sec || 0), lv = m >= S.settings.goal ? 3 : m >= 10 ? 2 : m > 0 ? 1 : 0;
      html += '<i class="l' + lv + '" title="' + k + ': ' + m + ' min"></i>';
    }
    html += '</div><h2>Parts</h2><div class="grove-parts">';
    Object.keys(NAV.parts).sort().forEach(function (L) {
      var p = partStats(L); if (!p.total) return;
      var first = NAV.list.filter(function (c) { return c.part === L; })[0];
      html += '<div class="grove-part"><a href="' + first.href + '">' + L + '. ' + esc(NAV.parts[L]) + '</a><div class="grove-bar"><span style="width:' +
        Math.round(100 * p.done / p.total) + '%"></span></div><span>' + p.done + ' / ' + p.total + '</span></div>';
    });
    html += '</div><h2>Due for review</h2><div id="grove-due"></div>' +
      '<h2>Settings</h2><div class="grove-settings">' +
      '<label>Daily goal <input type="number" min="5" max="240" step="5" id="g-goal" value="' + S.settings.goal + '"> minutes</label>' +
      '<label><input type="checkbox" id="g-breaks"' + (S.settings.breaks ? ' checked' : '') + '> Remind me to rest my eyes every <input type="number" min="10" max="90" step="5" id="g-every" value="' + S.settings.breakEvery + '"> minutes of reading</label>' +
      '<label><input type="checkbox" id="g-art"' + (S.settings.art ? ' checked' : '') + '> Show the faint fern, branch and ridge in the background</label>' +
      '<p class="grove-meta">Progress is stored only in this browser. Export it to move to another browser or keep a backup.</p>' +
      '<p><button class="grove-btn grove-btn--ghost" id="g-export">Export progress</button> <label class="grove-btn grove-btn--ghost" style="display:inline-flex">Import<input type="file" id="g-import" accept="application/json" hidden></label> ' +
      '<button class="grove-btn grove-btn--ghost" id="g-reset">Reset everything</button></p></div>';
    el.innerHTML = html;
    var due = dueReviews(), box = document.getElementById('grove-due');
    if (!due.length) box.innerHTML = '<p class="grove-meta">Nothing due. Finished chapters come back after ' + REVIEW_DAYS.join(', ') + ' days for their self-check.</p>';
    else { var ul = document.createElement('ul'); due.forEach(function (r) { var li = document.createElement('li'); li.appendChild(reviewLink(r)); ul.appendChild(li); }); box.appendChild(ul); }
    document.getElementById('g-goal').onchange = function () { S.settings.goal = Math.max(5, +this.value || 25); save(); renderPill(); };
    document.getElementById('g-breaks').onchange = function () { S.settings.breaks = this.checked; save(); };
    document.getElementById('g-art').onchange = function () { S.settings.art = this.checked; save(); renderArt(); };
    document.getElementById('g-every').onchange = function () { S.settings.breakEvery = Math.max(10, +this.value || 25); save(); };
    document.getElementById('g-export').onclick = function () {
      var a = document.createElement('a'); a.href = URL.createObjectURL(new Blob([JSON.stringify(S, null, 1)], { type: 'application/json' }));
      a.download = 'handbook-progress-' + dayKey() + '.json'; a.click();
    };
    document.getElementById('g-import').onchange = function () {
      var f = this.files[0]; if (!f) return;
      f.text().then(function (t) { try { localStorage.setItem(KEY, JSON.stringify(JSON.parse(t))); location.reload(); } catch (e) { toast('Import failed', 'That file is not a progress export.', null, 6000); } });
    };
    document.getElementById('g-reset').onclick = function () {
      toast('Reset all progress?', 'Streaks, reading time, finished chapters and settings in this browser will be deleted.',
        [{ label: 'Reset', fn: function () { localStorage.removeItem(KEY); location.reload(); } }, { label: 'Cancel', ghost: true }]);
    };
  }
  function stat(v, l) { return '<div class="grove-stat"><div class="v">' + esc(v) + '</div><div class="l">' + esc(l) + '</div></div>'; }
  function esc(s) { return String(s).replace(/[&<>"]/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }

  /* ---------- background watermarks ---------- */
  function renderArt() {
    if (!document.querySelector('.grove-art')) {
      ['ridge', 'branch', 'fern'].forEach(function (k) {
        var d = document.createElement('div'); d.className = 'grove-art grove-art--' + k; d.setAttribute('aria-hidden', 'true');
        document.body.insertBefore(d, document.body.firstChild);
      });
    }
    document.body.classList.toggle('grove-noart', !S.settings.art);
  }

  function start() {
    renderArt(); renderPill(); wireChecks(); renderCard(); trackPosition(); renderResume(); renderDashboard();
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();

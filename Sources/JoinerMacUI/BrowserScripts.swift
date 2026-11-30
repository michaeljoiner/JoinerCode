import Foundation

/// JavaScript injected into every page. `capture` (console and network) runs in the page's own world,
/// since it has to wrap the page's `console` and `fetch`; whatever it reports is page data. `helpers`
/// (find, click, fill, press, scroll, snapshot) run in a private content world, where page and iframe
/// scripts can neither see nor replace `window.__joiner`.
enum BrowserScripts {
    static let capture = #"""
    (function () {
      if (window.__joinerCapture) return;
      Object.defineProperty(window, '__joinerCapture', { value: true });
      var seq = 0;
      function post(m) { try { window.webkit.messageHandlers.joiner.postMessage(m); } catch (e) {} }
      function fmt(v) {
        if (typeof v === 'string') return v;
        if (v instanceof Error) return v.name + ': ' + v.message;
        try { return JSON.stringify(v); } catch (e) { return String(v); }
      }
      ['log', 'info', 'warn', 'error', 'debug'].forEach(function (level) {
        var orig = console[level];
        console[level] = function () {
          try { post({ t: 'console', level: level, text: Array.prototype.map.call(arguments, fmt).join(' ') }); } catch (e) {}
          return orig.apply(console, arguments);
        };
      });
      window.addEventListener('error', function (e) {
        post({ t: 'console', level: 'error', text: (e.message || 'Error') + (e.filename ? ' (' + e.filename + ':' + e.lineno + ')' : '') });
      });
      window.addEventListener('unhandledrejection', function (e) {
        post({ t: 'console', level: 'error', text: 'Unhandled rejection: ' + fmt(e.reason) });
      });
      var of = window.fetch;
      if (of) {
        window.fetch = function (input, init) {
          var url = typeof input === 'string' ? input : (input && input.url) || String(input);
          var method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          var t0 = performance.now(), id = ++seq;
          return of.apply(this, arguments).then(function (r) {
            post({ t: 'net', id: id, method: method, url: url, status: r.status, ms: Math.round(performance.now() - t0) });
            return r;
          }, function (err) {
            post({ t: 'net', id: id, method: method, url: url, status: 0, failed: true, ms: Math.round(performance.now() - t0) });
            throw err;
          });
        };
      }
      var xo = XMLHttpRequest.prototype.open, xs = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (m, u) { this.__j = { method: String(m).toUpperCase(), url: String(u) }; return xo.apply(this, arguments); };
      XMLHttpRequest.prototype.send = function () {
        var x = this, t0 = performance.now(), id = ++seq;
        x.addEventListener('loadend', function () {
          if (x.__j) post({ t: 'net', id: id, method: x.__j.method, url: x.__j.url, status: x.status, failed: x.status === 0, ms: Math.round(performance.now() - t0) });
        });
        return xs.apply(this, arguments);
      };
    })();
    """#

    static let helpers = #"""
    (function () {
      if (window.__joiner) return;
      var INTERACTIVE = 'a,button,input,select,textarea,summary,label,[role=button],[role=link],[role=tab],[onclick],[tabindex]';
      function visible(el) {
        var r = el.getBoundingClientRect(), cs = getComputedStyle(el);
        return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none';
      }
      function label(el) {
        return (el.getAttribute('aria-label') || el.innerText || el.value || el.placeholder || el.alt || el.title || '').trim().replace(/\s+/g, ' ').slice(0, 80);
      }
      function find(t) {
        if (t.selector) { var e = document.querySelector(t.selector); if (!e) throw new Error('No element matches ' + t.selector); return e; }
        if (t.text) {
          var q = t.text.trim().toLowerCase(), best = null, partial = null;
          var els = document.querySelectorAll(INTERACTIVE);
          for (var i = 0; i < els.length; i++) {
            if (!visible(els[i])) continue;
            var l = label(els[i]).toLowerCase();
            if (l === q) { best = els[i]; break; }
            if (!partial && l.indexOf(q) >= 0) partial = els[i];
          }
          if (best || partial) return best || partial;
          var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), n, hit = null;
          while ((n = w.nextNode())) { if (n.nodeValue.toLowerCase().indexOf(q) >= 0 && n.parentElement && visible(n.parentElement)) { hit = n.parentElement; break; } }
          if (hit) return hit;
          throw new Error('No element with text "' + t.text + '"');
        }
        throw new Error('Give a selector or text');
      }
      function desc(el) { var r = el.getBoundingClientRect(); return { tag: el.tagName.toLowerCase(), text: label(el), x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2) }; }
      function sel(el) {
        if (el.id) return '#' + el.id;
        var n = el.getAttribute('name'); if (n) return el.tagName.toLowerCase() + '[name="' + n + '"]';
        var tid = el.getAttribute('data-testid'); if (tid) return '[data-testid="' + tid + '"]';
        return el.tagName.toLowerCase();
      }
      window.__joiner = {
        click: function (t) {
          var el = find(t); el.scrollIntoView({ block: 'center', inline: 'center' });
          var d = desc(el), o = { bubbles: true, cancelable: true, clientX: d.x, clientY: d.y, view: window };
          ['pointerdown', 'mousedown', 'pointerup', 'mouseup'].forEach(function (n) { el.dispatchEvent(new MouseEvent(n, o)); });
          el.click(); return d;
        },
        fill: function (t, value) {
          var el = find(t); el.focus();
          var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : (el.tagName === 'SELECT' ? HTMLSelectElement.prototype : HTMLInputElement.prototype);
          var setter = Object.getOwnPropertyDescriptor(proto, 'value');
          if (setter && setter.set) setter.set.call(el, value); else el.value = value;
          el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
          return desc(el);
        },
        press: function (t, key) {
          var el = (t && (t.selector || t.text)) ? find(t) : (document.activeElement || document.body);
          el.focus && el.focus();
          var o = { key: key, code: key, bubbles: true, cancelable: true };
          el.dispatchEvent(new KeyboardEvent('keydown', o)); el.dispatchEvent(new KeyboardEvent('keypress', o));
          if (key === 'Enter' && el.form && el.tagName !== 'TEXTAREA') { if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit(); }
          el.dispatchEvent(new KeyboardEvent('keyup', o)); return desc(el);
        },
        scroll: function (t, x, y, to) {
          if (t && (t.selector || t.text)) { var el = find(t); el.scrollIntoView({ block: 'center' }); }
          else if (to === 'top') window.scrollTo(0, 0);
          else if (to === 'bottom') window.scrollTo(0, document.documentElement.scrollHeight);
          else window.scrollBy(x || 0, y || 0);
          return { x: Math.round(window.scrollX), y: Math.round(window.scrollY), height: document.documentElement.scrollHeight };
        },
        exists: function (t) { try { return !!find(t); } catch (e) { return false; } },
        snapshot: function () {
          var count = 0, MAX = 400;
          function walk(el, depth) {
            if (count >= MAX || depth > 12 || !(el instanceof Element)) return null;
            var tag = el.tagName.toLowerCase();
            if (['script', 'style', 'noscript', 'svg', 'meta', 'link', 'head'].indexOf(tag) >= 0) return null;
            if (el !== document.body && !visible(el)) return null;
            var kids = [];
            for (var i = 0; i < el.children.length; i++) { var k = walk(el.children[i], depth + 1); if (k) kids.push(k); }
            var interactive = el.matches(INTERACTIVE) || /^h[1-6]$/.test(tag) || ['nav', 'main', 'form', 'header', 'footer', 'img', 'li'].indexOf(tag) >= 0;
            var own = '';
            for (var j = 0; j < el.childNodes.length; j++) if (el.childNodes[j].nodeType === 3) own += el.childNodes[j].nodeValue;
            own = own.trim().replace(/\s+/g, ' ').slice(0, 120);
            if (!interactive && !own && kids.length === 0) return null;
            if (!interactive && !own && kids.length === 1) return kids[0];
            count++;
            var node = { role: el.getAttribute('role') || tag, selector: sel(el) };
            if (own || interactive) { var l = own || label(el); if (l) node.name = l; }
            if (el.value !== undefined && el.value !== '' && el.tagName !== 'BUTTON') node.value = String(el.value).slice(0, 80);
            if (el.disabled) node.disabled = true;
            if (el.href) node.href = el.href;
            if (el.type && el.tagName === 'INPUT') node.type = el.type;
            if (kids.length) node.children = kids;
            return node;
          }
          return { url: location.href, title: document.title, viewport: { width: innerWidth, height: innerHeight }, tree: walk(document.body, 0) };
        }
      };
    })();
    """#
}

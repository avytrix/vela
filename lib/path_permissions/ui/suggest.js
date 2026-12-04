/* Folder access page: search-as-you-type boxes and the level checkboxes. Plain JavaScript, no build step.
 * Everything here is a convenience. The form still works without it, and the server validates every value.
 * Text from GitLab (paths, names) is only ever set with textContent, never as HTML.
 *
 * Markup contract (see show.html.erb):
 *   input[data-vela-combo="paths"][data-url]            folders and files of the default branch
 *   input[data-vela-combo="principals"][data-url]       groups or users; type from [data-type-name] radios/select,
 *                                                       or fixed with data-fixed-type="user"
 *   data-path-type="#id"                                select that is set to folder or file when a path is picked
 */
(function () {
  'use strict';

  var DEBOUNCE_MS = 150;
  var uid = 0;

  var ICONS = {
    dir: 'M1.5 3.5A1.5 1.5 0 0 1 3 2h3l1.5 1.5H13A1.5 1.5 0 0 1 14.5 5v6.5A1.5 1.5 0 0 1 13 13H3a1.5 1.5 0 0 1-1.5-1.5z',
    file: 'M4 1.5h5L12.5 5v8.5a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-11a1 1 0 0 1 1-1zM9 1.5V5h3.5',
    user: 'M8 8a3 3 0 1 0 0-6 3 3 0 0 0 0 6zm-5.5 6c0-2.8 2.5-4.5 5.5-4.5s5.5 1.7 5.5 4.5',
    group: 'M5.5 7.5a2.3 2.3 0 1 0 0-4.6 2.3 2.3 0 0 0 0 4.6zM1 13c0-2.3 2-3.7 4.5-3.7S10 10.7 10 13m1-5.6a2 2 0 1 0 0-4m1.2 5.9c1.8.3 3 1.5 3 3.6'
  };

  function icon(kind) {
    var ns = 'http://www.w3.org/2000/svg';
    var svg = document.createElementNS(ns, 'svg');
    svg.setAttribute('viewBox', '0 0 16 16');
    svg.setAttribute('width', '16');
    svg.setAttribute('height', '16');
    svg.setAttribute('aria-hidden', 'true');
    svg.setAttribute('class', 'vela-icon');
    var path = document.createElementNS(ns, 'path');
    path.setAttribute('d', ICONS[kind] || ICONS.file);
    path.setAttribute('fill', 'none');
    path.setAttribute('stroke', 'currentColor');
    path.setAttribute('stroke-width', '1.4');
    path.setAttribute('stroke-linejoin', 'round');
    path.setAttribute('stroke-linecap', 'round');
    svg.appendChild(path);
    return svg;
  }

  function node(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }

  // text with the part that matches the typed text in bold, built from text nodes only
  function highlighted(text, needle) {
    var span = node('span', 'vela-opt-label');
    var at = needle ? text.toLowerCase().indexOf(needle.toLowerCase()) : -1;
    if (at < 0) {
      span.textContent = text;
      return span;
    }
    span.appendChild(document.createTextNode(text.slice(0, at)));
    span.appendChild(node('b', null, text.slice(at, at + needle.length)));
    span.appendChild(document.createTextNode(text.slice(at + needle.length)));
    return span;
  }

  function checkedValue(name) {
    var picked = document.querySelector('[name="' + name + '"]:checked');
    if (picked) return picked.value;
    var field = document.querySelector('select[name="' + name + '"]');
    return field ? field.value : '';
  }

  function Combo(input) {
    var self = this;
    this.input = input;
    this.kind = input.getAttribute('data-vela-combo');
    this.url = input.getAttribute('data-url');
    this.fixedType = input.getAttribute('data-fixed-type');
    this.typeName = input.getAttribute('data-type-name');
    this.pathTypeSelect = input.getAttribute('data-path-type') ? document.querySelector(input.getAttribute('data-path-type')) : null;
    this.items = [];
    this.active = -1;
    this.timer = null;
    this.request = null;
    this.seq = 0;
    this.open = false;

    var id = 'vela-list-' + (++uid);
    var wrap = node('div', 'vela-combo');
    input.parentNode.insertBefore(wrap, input);
    wrap.appendChild(input);
    this.list = node('ul', 'vela-pop');
    this.list.id = id;
    this.list.setAttribute('role', 'listbox');
    this.list.hidden = true;
    wrap.appendChild(this.list);

    input.setAttribute('role', 'combobox');
    input.setAttribute('aria-autocomplete', 'list');
    input.setAttribute('aria-expanded', 'false');
    input.setAttribute('aria-controls', id);
    input.setAttribute('autocomplete', 'off');
    input.setAttribute('spellcheck', 'false');

    input.addEventListener('focus', function () { self.schedule(0); });
    input.addEventListener('input', function () { self.check(); self.schedule(DEBOUNCE_MS); });
    input.addEventListener('keydown', function (e) { self.keydown(e); });
    input.addEventListener('blur', function () { window.setTimeout(function () { self.close(); }, 120); });
    // keep focus in the input while the pointer is on the list
    this.list.addEventListener('mousedown', function (e) { e.preventDefault(); });

    if (this.typeName) {
      var radios = document.querySelectorAll('[name="' + this.typeName + '"]');
      var hints = { group: 'Search groups, for example my-group/frontend-team', user: 'Search users by name or username' };
      Array.prototype.forEach.call(radios, function (r) {
        r.addEventListener('change', function () {
          input.value = '';
          input.setCustomValidity('');
          input.placeholder = hints[self.type()] || input.placeholder;
          if (document.activeElement === input) self.schedule(0);
        });
      });
    }
  }

  Combo.prototype.type = function () {
    return this.fixedType || (this.typeName ? checkedValue(this.typeName) : '') || 'group';
  };

  // A native validity message for paths the server would refuse, so the person sees why before submitting.
  Combo.prototype.check = function () {
    if (this.kind !== 'paths') return;
    var v = this.input.value.replace(/\/+$/, '');
    var bad = /^\//.test(v) || /\/\//.test(v) || /(^|\/)\.\.?(\/|$)/.test(v);
    this.input.setCustomValidity(bad ? 'Use a path like docs or docs/readme.md: no leading slash, no empty or .. parts.' : '');
  };

  Combo.prototype.schedule = function (delay) {
    var self = this;
    window.clearTimeout(this.timer);
    this.timer = window.setTimeout(function () { self.fetch(); }, delay);
  };

  Combo.prototype.fetch = function () {
    var self = this;
    var seq = ++this.seq;
    if (this.request && this.request.abort) this.request.abort();
    var ctl = typeof AbortController === 'function' ? new AbortController() : null;
    this.request = ctl;
    var q = this.input.value;
    var url = this.url + (this.url.indexOf('?') < 0 ? '?' : '&') + 'q=' + encodeURIComponent(q);
    if (this.kind === 'principals') url += '&type=' + encodeURIComponent(this.type());
    this.status('Searching…');
    window.fetch(url, { credentials: 'same-origin', headers: { Accept: 'application/json' }, signal: ctl ? ctl.signal : undefined })
      .then(function (r) { if (!r.ok) throw new Error('HTTP ' + r.status); return r.json(); })
      .then(function (data) {
        if (seq !== self.seq) return; // a newer search is already running
        self.show(data && data.items ? data.items : [], q, false);
      })
      .catch(function (err) {
        if (err && err.name === 'AbortError') return;
        if (seq === self.seq) self.show([], q, true);
      });
  };

  Combo.prototype.status = function (text) {
    this.render([], text);
  };

  Combo.prototype.show = function (items, q, failed) {
    this.items = items;
    this.active = -1;
    var message = null;
    if (failed) message = 'Suggestions are not available right now. You can still type it.';
    else if (!items.length) message = this.kind === 'paths' ? 'No match in the default branch. You can still type a new path.' : (q ? 'No match. You can still type it.' : 'Type to search.');
    this.render(items, message, q);
  };

  Combo.prototype.render = function (items, message, q) {
    var self = this;
    while (this.list.firstChild) this.list.removeChild(this.list.firstChild);
    var needle = (q == null ? this.input.value : q);
    if (this.kind === 'paths') needle = needle.slice(needle.lastIndexOf('/') + 1);
    items.forEach(function (item, i) {
      var li = node('li', 'vela-opt');
      li.id = self.list.id + '-' + i;
      li.setAttribute('role', 'option');
      li.setAttribute('aria-selected', 'false');
      var kind = self.kind === 'paths' ? item.type : (self.type() === 'user' ? 'user' : 'group');
      li.appendChild(icon(kind));
      var text = node('span', 'vela-opt-text');
      text.appendChild(highlighted(self.kind === 'paths' ? item.name + (item.type === 'dir' ? '/' : '') : item.label, needle));
      var sub = self.kind === 'paths' ? item.path : [item.name && item.name !== item.label ? item.name : '', item.detail].filter(Boolean).join(' · ');
      if (sub && sub !== item.name) text.appendChild(node('span', 'vela-opt-sub', sub));
      li.appendChild(text);
      if (self.kind === 'paths' && item.type === 'dir') {
        var open = node('button', 'vela-opt-open', '›');
        open.type = 'button';
        open.tabIndex = -1;
        open.setAttribute('aria-label', 'Open ' + item.name);
        open.title = 'Show what is inside';
        open.addEventListener('click', function (e) { e.stopPropagation(); self.drill(item); });
        li.appendChild(open);
      }
      li.addEventListener('click', function () { self.choose(item); });
      li.addEventListener('mousemove', function () { self.setActive(i); });
      self.list.appendChild(li);
    });
    if (message) {
      var note = node('li', 'vela-opt-note', message);
      note.setAttribute('role', 'presentation');
      this.list.appendChild(note);
    } else if (this.kind === 'paths' && items.length) {
      var tip = node('li', 'vela-opt-note', 'Enter picks it. Press → or › to look inside a folder.');
      tip.setAttribute('role', 'presentation');
      this.list.appendChild(tip);
    }
    this.list.hidden = false;
    this.open = true;
    this.input.setAttribute('aria-expanded', 'true');
    this.input.removeAttribute('aria-activedescendant');
  };

  Combo.prototype.setActive = function (i) {
    var opts = this.list.querySelectorAll('[role="option"]');
    if (!opts.length) return;
    if (i < 0) i = opts.length - 1;
    if (i >= opts.length) i = 0;
    for (var k = 0; k < opts.length; k++) {
      var on = k === i;
      opts[k].classList.toggle('vela-active', on);
      opts[k].setAttribute('aria-selected', on ? 'true' : 'false');
    }
    this.active = i;
    this.input.setAttribute('aria-activedescendant', opts[i].id);
    if (opts[i].scrollIntoView) opts[i].scrollIntoView({ block: 'nearest' });
  };

  Combo.prototype.close = function () {
    this.list.hidden = true;
    this.open = false;
    this.input.setAttribute('aria-expanded', 'false');
    this.input.removeAttribute('aria-activedescendant');
  };

  Combo.prototype.choose = function (item) {
    if (this.kind === 'paths') {
      this.input.value = item.path;
      if (this.pathTypeSelect) this.pathTypeSelect.value = item.type;
    } else {
      this.input.value = item.label;
    }
    this.check();
    this.close();
    this.input.dispatchEvent(new CustomEvent('vela:chosen', { bubbles: true }));
  };

  Combo.prototype.drill = function (item) {
    this.input.value = item.path + '/';
    this.check();
    this.input.focus();
    this.schedule(0);
  };

  Combo.prototype.keydown = function (e) {
    var key = e.key;
    if (key === 'ArrowDown' || key === 'ArrowUp') {
      e.preventDefault();
      if (!this.open) { this.schedule(0); return; }
      this.setActive(this.active < 0 ? (key === 'ArrowDown' ? 0 : -1) : this.active + (key === 'ArrowDown' ? 1 : -1));
    } else if (key === 'Enter') {
      if (this.open && this.active >= 0 && this.items[this.active]) { e.preventDefault(); this.choose(this.items[this.active]); }
    } else if (key === 'ArrowRight') {
      var item = this.items[this.active];
      var atEnd = this.input.selectionStart === this.input.value.length;
      if (this.open && this.kind === 'paths' && item && item.type === 'dir' && atEnd) { e.preventDefault(); this.drill(item); }
    } else if (key === 'Escape') {
      if (this.open) { e.preventDefault(); this.close(); }
    } else if (key === 'Tab') {
      this.close();
    }
  };

  // Levels depend on each other: Write needs Read, Read needs View. Ticking Allow Write also ticks Read and View.
  // For Deny it is the other way round, because blocking View also blocks Read and Write.
  function linkLevels(form) {
    var order = ['view', 'read', 'write'];
    var boxes = {};
    order.forEach(function (l) { boxes[l] = form.querySelector('input[name="levels[]"][value="' + l + '"]'); });
    if (!boxes.view || !boxes.read || !boxes.write) return;
    var hint = form.querySelector('[data-vela-level-hint]');
    function effect() { return checkedValue('effect') || 'allow'; }
    function describe() {
      if (!hint) return;
      hint.textContent = effect() === 'deny'
        ? 'Deny: blocking View also blocks Read and Write. Blocking only Write keeps people able to view and read.'
        : 'Allow: Write includes Read and View. People you list can then use the path; everyone else cannot.';
    }
    order.forEach(function (level, i) {
      boxes[level].addEventListener('change', function () {
        var on = boxes[level].checked;
        var deny = effect() === 'deny';
        order.forEach(function (other, j) {
          // allow: ticking needs the lower levels, unticking drops the higher ones; deny: the reverse
          var affected = deny ? (on ? j > i : j < i) : (on ? j < i : j > i);
          if (affected) boxes[other].checked = on;
        });
      });
    });
    Array.prototype.forEach.call(form.querySelectorAll('[name="effect"]'), function (r) { r.addEventListener('change', describe); });
    describe();
  }

  function init() {
    Array.prototype.forEach.call(document.querySelectorAll('input[data-vela-combo]'), function (input) {
      if (!input.getAttribute('data-vela-ready')) {
        input.setAttribute('data-vela-ready', '1');
        new Combo(input);
      }
    });
    Array.prototype.forEach.call(document.querySelectorAll('form[data-vela-levels]'), linkLevels);
    Array.prototype.forEach.call(document.querySelectorAll('form[data-vela-confirm]'), function (form) {
      form.addEventListener('submit', function (e) {
        if (!window.confirm(form.getAttribute('data-vela-confirm'))) e.preventDefault();
      });
    });
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();

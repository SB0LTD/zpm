// What a page's scripts find in a browser, over a few native functions ($).
(function ($, window) {
"use strict";
const def = (o, m) => {
  for (const k of Reflect.ownKeys(m)) {
    const d = Object.getOwnPropertyDescriptor(m, k);
    d.enumerable = false;
    Object.defineProperty(o, k, d);
  }
  return o;
};
/** The name of the worker that runs here; null: this is a page. */
const W = $.scope();
const MAC = $.onMac();
/** Of a page inside of another one: [its name, has it no origin, is the other one itself inside]; else null. */
const OUTER = $.around();
/** What a worker finds of all this. */
const forWorker = new Set("Event CustomEvent ErrorEvent MessageEvent ProgressEvent CloseEvent PromiseRejectionEvent EventTarget DOMException AbortController AbortSignal Blob File FileList FileReader FormData Headers Request Response fetch XMLHttpRequest URL URLSearchParams TextEncoder TextDecoder TextDecoderStream TextEncoderStream ReadableStream WritableStream TransformStream WebSocket EventSource MessageChannel MessagePort BroadcastChannel OffscreenCanvas ImageData Path2D CanvasGradient CanvasPattern createImageBitmap DOMMatrix DOMMatrixReadOnly DOMPoint DOMPointReadOnly DOMRect DOMRectReadOnly crypto structuredClone btoa atob performance PerformanceEntry PerformanceMark PerformanceMeasure PerformanceObserver navigator console setTimeout setInterval clearTimeout clearInterval queueMicrotask reportError isSecureContext crossOriginIsolated origin".split(" "));
const shown = [];
const show = (m) => { for (const k in m) shown.push(k), Object.defineProperty(window, k, { value: m[k], writable: true, configurable: true }); };
const told = new Set();
/** Says once what is missing. */
const missing = (what) => { if (!told.has(what)) { told.add(what); $.say(3, `${what} is not supported in this viewer.`); } };
const document = $.main();
const str = (v) => `${v}`;

// ── Errors ──
const codes = { IndexSizeError: 1, HierarchyRequestError: 3, InvalidCharacterError: 5, NotFoundError: 8, NotSupportedError: 9, InvalidStateError: 11, SyntaxError: 12, InvalidAccessError: 15, SecurityError: 18, NetworkError: 19, AbortError: 20, QuotaExceededError: 22, TimeoutError: 23, DataCloneError: 25 };
class DOMException extends Error {
  #name;
  constructor(m = "", n = "Error") { super(m); this.#name = n; }
  get name() { return this.#name; }
  get code() { return codes[this.#name] || 0; }
}

// ── Events ──
const L = Symbol("listeners"), H = Symbol("handlers"), E = Symbol("event");
let trusted = false;
class Event {
  constructor(type, o = {}) {
    this[E] = { type: str(type), bubbles: !!o.bubbles, cancelable: !!o.cancelable, composed: !!o.composed, prevented: false, stop: 0, passive: false, target: null, current: null, phase: 0, path: [], time: performance.now(), trusted };
  }
  get type() { return this[E].type; }
  get bubbles() { return this[E].bubbles; }
  get cancelable() { return this[E].cancelable; }
  get composed() { return this[E].composed; }
  get target() { return this[E].target; }
  get srcElement() { return this[E].target; }
  get currentTarget() { return this[E].current; }
  get eventPhase() { return this[E].phase; }
  get defaultPrevented() { return this[E].prevented; }
  get timeStamp() { return this[E].time; }
  get isTrusted() { return this[E].trusted; }
  get returnValue() { return !this[E].prevented; }
  set returnValue(v) { if (!v) this.preventDefault(); }
  get cancelBubble() { return this[E].stop > 0; }
  set cancelBubble(v) { if (v) this.stopPropagation(); }
  preventDefault() { const e = this[E]; if (e.cancelable && !e.passive) e.prevented = true; }
  stopPropagation() { this[E].stop = Math.max(1, this[E].stop); }
  stopImmediatePropagation() { this[E].stop = 2; }
  composedPath() { return this[E].path.slice(); }
  initEvent(t, b, c) { Object.assign(this[E], { type: str(t), bubbles: !!b, cancelable: !!c }); }
  get [Symbol.toStringTag]() { return this.constructor.name; }
}
def(Event, { NONE: 0, CAPTURING_PHASE: 1, AT_TARGET: 2, BUBBLING_PHASE: 3 });
/** An event class whose fields come from its options. */
const kind = (name, base, fields, more = {}) => {
  const c = { [name]: class extends base { constructor(t, o = {}) { super(t, o); for (const k in fields) this[E][k] = o[k] === undefined ? fields[k] : o[k]; } } }[name];
  for (const k in fields) Object.defineProperty(c.prototype, k, { get() { return this[E][k]; }, configurable: true, enumerable: true });
  def(c.prototype, more);
  return c;
};
const CustomEvent = kind("CustomEvent", Event, { detail: null }, { initCustomEvent(t, b, c, d) { this.initEvent(t, b, c); this[E].detail = d; } });
const UIEvent = kind("UIEvent", Event, { view: null, detail: 0 });
const mods = { ctrlKey: false, shiftKey: false, altKey: false, metaKey: false };
const modified = { getModifierState(k) { return !!{ Control: this.ctrlKey, Shift: this.shiftKey, Alt: this.altKey, Meta: this.metaKey }[k]; } };
const MouseEvent = kind("MouseEvent", UIEvent, { screenX: 0, screenY: 0, clientX: 0, clientY: 0, movementX: 0, movementY: 0, button: 0, buttons: 0, relatedTarget: null, ...mods }, {
  ...modified,
  get x() { return this.clientX; }, get y() { return this.clientY; },
  get pageX() { return this.clientX + $.scroll(0); }, get pageY() { return this.clientY + $.scroll(1); },
  get offsetX() { return this.clientX - inner(this, 0); }, get offsetY() { return this.clientY - inner(this, 1); },
  get layerX() { return this.offsetX; }, get layerY() { return this.offsetY; },
  get which() { return this.type === "mousemove" && !this.buttons ? 0 : this.button + 1; },
});
const inner = (e, i) => { const t = e.target; if (!(t instanceof Element)) return -$.scroll(i); const r = $.rect(t); return r[i] + $.geo(t, i === 0 ? 5 : 4); };
const PointerEvent = kind("PointerEvent", MouseEvent, { pointerId: 1, width: 1, height: 1, pressure: 0, tiltX: 0, tiltY: 0, twist: 0, pointerType: "mouse", isPrimary: true }, { getCoalescedEvents() { return [this]; } });
const WheelEvent = kind("WheelEvent", MouseEvent, { deltaX: 0, deltaY: 0, deltaZ: 0, deltaMode: 0 });
const DragEvent = kind("DragEvent", MouseEvent, { dataTransfer: null });
const old = { Enter: 13, Escape: 27, Backspace: 8, Tab: 9, " ": 32, ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, Delete: 46, Insert: 45, Home: 36, End: 35, PageUp: 33, PageDown: 34, Shift: 16, Control: 17, Alt: 18, Meta: 91, CapsLock: 20 };
const marks = { ";": 186, ":": 186, "=": 187, "+": 187, ",": 188, "<": 188, "-": 189, _: 189, ".": 190, ">": 190, "/": 191, "?": 191, "`": 192, "~": 192, "[": 219, "\\": 220, "]": 221, "'": 222, '"': 222 };
const KeyboardEvent = kind("KeyboardEvent", UIEvent, { key: "", code: "", location: 0, repeat: false, isComposing: false, ...mods }, {
  ...modified,
  get keyCode() {
    const { key: k, code: c, type } = this;
    if (type === "keypress") return k === "Enter" ? 13 : k.codePointAt(0) || 0;
    if (old[k]) return old[k];
    const f = /^F(\d+)$/.exec(k);
    if (f) return 111 + +f[1];
    if (/^(Key|Digit)/.test(c)) return c.charCodeAt(c.length - 1);
    return marks[k] || (k.length === 1 ? k.toUpperCase().charCodeAt(0) : 0);
  },
  get which() { return this.keyCode; },
  get charCode() { return this.type === "keypress" ? this.keyCode : 0; },
});
const InputEvent = kind("InputEvent", UIEvent, { data: null, inputType: "", isComposing: false, dataTransfer: null });
const FocusEvent = kind("FocusEvent", UIEvent, { relatedTarget: null });
const events = {
  Event, CustomEvent, UIEvent, MouseEvent, PointerEvent, WheelEvent, DragEvent, KeyboardEvent, InputEvent, FocusEvent,
  CompositionEvent: kind("CompositionEvent", UIEvent, { data: "" }),
  ErrorEvent: kind("ErrorEvent", Event, { message: "", filename: "", lineno: 0, colno: 0, error: null }),
  PromiseRejectionEvent: kind("PromiseRejectionEvent", Event, { promise: null, reason: undefined }),
  MessageEvent: kind("MessageEvent", Event, { data: null, origin: "", lastEventId: "", source: null, ports: [] }),
  CloseEvent: kind("CloseEvent", Event, { wasClean: false, code: 0, reason: "" }),
  ProgressEvent: kind("ProgressEvent", Event, { lengthComputable: false, loaded: 0, total: 0 }),
  StorageEvent: kind("StorageEvent", Event, { key: null, oldValue: null, newValue: null, url: "", storageArea: null }),
  HashChangeEvent: kind("HashChangeEvent", Event, { oldURL: "", newURL: "" }),
  PopStateEvent: kind("PopStateEvent", Event, { state: null }),
  PageTransitionEvent: kind("PageTransitionEvent", Event, { persisted: false }),
  SubmitEvent: kind("SubmitEvent", Event, { submitter: null }),
  FormDataEvent: kind("FormDataEvent", Event, { formData: null }),
  ToggleEvent: kind("ToggleEvent", Event, { oldState: "", newState: "" }),
  ClipboardEvent: kind("ClipboardEvent", Event, { clipboardData: null }),
  TransitionEvent: kind("TransitionEvent", Event, { propertyName: "", elapsedTime: 0, pseudoElement: "" }),
  AnimationEvent: kind("AnimationEvent", Event, { animationName: "", elapsedTime: 0, pseudoElement: "" }),
  MediaQueryListEvent: kind("MediaQueryListEvent", Event, { media: "", matches: false }),
  BeforeUnloadEvent: kind("BeforeUnloadEvent", Event, {}),
  TouchEvent: kind("TouchEvent", UIEvent, { touches: [], targetTouches: [], changedTouches: [], ...mods }),
};

class EventTarget {
  addEventListener(type, f, o) {
    const t = this ?? window;
    if (f === null || f === undefined) return;
    const capture = typeof o === "object" && o ? !!o.capture : !!o, once = !!o?.once;
    const s = o?.signal;
    if (s?.aborted) return;
    const all = t[L] || (def(t, { [L]: new Map() }), t[L]);
    let l = all.get(type = str(type));
    if (!l) all.set(type, l = []);
    if (l.some((x) => x.f === f && x.capture === capture)) return;
    l.push({ f, capture, once, passive: !!o?.passive, gone: false });
    s?.addEventListener("abort", () => t.removeEventListener(type, f, capture));
  }
  removeEventListener(type, f, o) {
    const t = this ?? window, l = t[L]?.get(str(type)), capture = typeof o === "object" && o ? !!o.capture : !!o;
    const i = l ? l.findIndex((x) => x.f === f && x.capture === capture) : -1;
    if (i >= 0) { l[i].gone = true; t[L].set(str(type), l.filter((_, k) => k !== i)); }
  }
  dispatchEvent(e) {
    if (!(e instanceof Event)) throw new TypeError("Failed to execute 'dispatchEvent' on 'EventTarget': parameter 1 is not of type 'Event'.");
    if (e[E].phase) throw new DOMException("The event is already being dispatched.", "InvalidStateError");
    e[E].trusted = trusted;
    return dispatch(this ?? window, e);
  }
}
const report = (err) => $.report(err);
/** The function for on…: set by a script, or the text of an attribute. */
const handler = (t, type) => {
  const h = t[H]?.get(type);
  if (h !== undefined) return h;
  let el = t;
  if (t === window) { el = document.body; if (!el || !/^(load|resize|scroll|hashchange|popstate|message|storage|error|blur|focus|online|offline|beforeunload|unload|pagehide|pageshow|beforeprint|afterprint)$/.test(type)) return null; }
  else if (!(t instanceof Element) || (t === document.body && /^(load|resize|blur|focus|error|scroll)$/.test(type))) return null;
  const src = $.attr(el, "on" + type);
  if (src === null) return null;
  let f = null;
  // (its words are looked for in the element, its form and the document first)
  const none = Object.create(null);
  try { f = $.handler(src, type)(...(t === window ? [none, none, none] : [document, $.form(t) ?? none, t])); } catch (e) { report(e); }
  setHandler(t, type, f);
  t[H].src = { ...t[H].src, [type]: src };
  return f;
};
const setHandler = (t, type, f) => { if (!t[H]) def(t, { [H]: new Map() }); t[H].set(type, typeof f === "function" || (typeof f === "object" && f) ? f : null); };
const invoke = (t, x, phase) => {
  const e = x[E];
  e.current = t; e.phase = phase;
  const l = t[L]?.get(e.type);
  const h = phase !== 1 ? handler(t, e.type) : null;
  if (h) {
    try {
      const f = typeof h === "function" ? h : h.handleEvent;
      const r = e.type === "error" && t === window ? f.call(t, x.message, x.filename, x.lineno, x.colno, x.error) : f.call(t, x);
      if (e.type === "error" && t === window ? r === true : r === false) x.preventDefault();
      else if (e.type === "beforeunload" && r) e.prevented = true;
    } catch (err) { report(err); }
  }
  if (l) for (const k of l) {
    if (e.stop === 2) break;
    if (k.gone || (phase === 1 && !k.capture) || (phase === 3 && k.capture)) continue;
    if (k.once) t.removeEventListener(e.type, k.f, k.capture);
    e.passive = k.passive;
    try { if (typeof k.f === "function") k.f.call(t, x); else k.f.handleEvent(x); } catch (err) { report(err); }
    e.passive = false;
  }
};
const treeOf = (n) => { for (let p; (p = n.parentNode); ) n = p; return n; };
const holds = (t, n) => { for (; n; n = $.host(n)) { n = treeOf(n); if (n === t) return true; } return false; };
/** n as it is seen from t: what lies in shadow trees that t is outside of is their element. */
const seenFrom = (n, t) => {
  if (!(n instanceof Node) || !(t instanceof Node) && t !== window) return n;
  for (;;) { const r = treeOf(n), h = $.host(r); if (!h || t !== window && holds(r, t)) return n; n = h; }
};
const parentOf = (t, e) => {
  if (t === window || !(t instanceof Node)) return null;
  if (t === document) return e[E].type === "load" ? null : window;
  const up = $.above(t);
  return up && !e[E].composed && $.host(t) === up && t === e[E].tree ? null : up;
};
const dispatch = (t, x) => {
  const e = x[E];
  e.target = t; e.stop = 0;
  const path = [t];
  e.tree = t instanceof Node ? treeOf(t) : null;
  for (let p = parentOf(t, x); p; p = parentOf(p, x)) path[path.length] = p;
  e.path = path;
  // Where shadow trees are on the way each sees its own target
  const seen = path.some((n) => n instanceof ShadowRoot) ? path.map((n) => seenFrom(t, n)) : null;
  const other = seen && e.relatedTarget;
  const go = (i, phase) => { if (seen) { e.target = seen[i]; if (other) e.relatedTarget = seenFrom(other, path[i]); } invoke(path[i], x, phase); };
  let act = null;
  if (e.type === "click" && t instanceof Element) for (let i = 0; i < path.length && !act; i++) if (path[i] instanceof Element && activation(path[i])) act = path[i];
  const undo = act ? before(act) : null;
  const was = window.event;
  if (W === null) window.event = x;
  for (let i = path.length - 1; i > 0 && !e.stop; i--) go(i, 1);
  if (!e.stop) go(0, 2);
  if (e.bubbles || seen) for (let i = 1; i < path.length && !e.stop; i++) if (e.bubbles || seen[i] === path[i]) go(i, 3);
  if (seen) e.target = seen.at(-1);
  if (W === null) window.event = was;
  e.phase = 0; e.current = null;
  if (act) { if (e.prevented) undo?.(); else activate(act, x, undo); }
  return !e.prevented;
};
const fire = (t, C, type, o) => {
  const was = trusted;
  trusted = true;
  const e = new C(type, o);
  trusted = was;
  return dispatch(t, e);
};
const simple = (t, type, o) => fire(t, Event, type, o);
show(events);
show({ EventTarget, DOMException });

// ── What a click does ──
const activation = (n) => {
  switch ($.tag(n)) {
    case "input": case "button": case "label": case "summary": case "option": return !(n.disabled);
    case "a": case "area": return n.hasAttribute("href");
    default: return false;
  }
};
const before = (n) => {
  if ($.tag(n) !== "input") return null;
  // (libraries put their own `checked` and `value` on elements to see what scripts do)
  const type = $.type(n);
  if (type === "checkbox") {
    const c = $.checked(n), m = $.mixed(n);
    $.setChecked(n, !c); $.setMixed(n, false);
    return () => { $.setChecked(n, c); $.setMixed(n, m); };
  }
  if (type === "radio") {
    const c = $.checked(n), prev = group(n).find((x) => $.checked(x));
    $.setChecked(n, true);
    const f = () => { $.setChecked(n, c); if (prev) $.setChecked(prev, true); };
    f.same = c;
    return f;
  }
  return null;
};
const group = (n) => [...(n.form ?? n.getRootNode()).querySelectorAll("input[type=radio]")].filter((x) => x.name === n.name && x.form === n.form && (n.name || x === n));
const changed = (n) => { fire(n, InputEvent, "input", { bubbles: true, composed: true }); simple(n, "change", { bubbles: true }); };
const activate = (n, e, undo) => {
  switch ($.tag(n)) {
    case "a": case "area": return follow(n, e);
    case "summary": {
      const d = n.parentNode;
      if (d instanceof HTMLDetailsElement && d.querySelector("summary") === n) d.open = !d.open;
      return;
    }
    case "label": {
      const c = n.control;
      if (!c || c.disabled || c.contains(e.target) || (e.target !== n && e.target.closest?.("a[href],button,input,select,textarea") && n.contains(e.target.closest("a[href],button,input,select,textarea")))) return;
      if (e.isTrusted) $.focus(c, false);
      c.click();
      return;
    }
    case "button": case "input": {
      const t = $.type(n);
      if (t === "checkbox" || (t === "radio" && !undo?.same)) { if (n.isConnected) changed(n); return; }
      const f = n.form;
      if (t === "submit" || t === "image") { if (f) f.requestSubmit(n); return; }
      if (t === "reset") { f?.reset(); return; }
      if (t === "file") { $.pick(n); return; }
      const to = n.getAttribute("popovertarget");
      if (to) { const p = document.getElementById(to); ({ show: () => p?.showPopover(), hide: () => p?.hidePopover() })[n.getAttribute("popovertargetaction")]?.() ?? p?.togglePopover(); }
      const cmd = n.getAttribute("command"), cf = cmd && document.getElementById(n.getAttribute("commandfor"));
      if (cf) ({ "show-modal": () => cf.showModal(), close: () => cf.close(), "show-popover": () => cf.showPopover(), "hide-popover": () => cf.hidePopover(), "toggle-popover": () => cf.togglePopover() })[cmd]?.();
    }
  }
};
const follow = (a, e) => {
  const url = a.href, raw = a.getAttribute("href").trim();
  if (/^javascript:/i.test(raw)) { try { $.eval(decodeURIComponent(raw.slice(11))); } catch (err) { report(err); } return; }
  if (a.hasAttribute("download")) {
    const name = a.getAttribute("download") || url.split(/[?#]/)[0].split("/").pop() || "download";
    const b = blobs.get(url);
    if (b) $.download(name, b.type, b[B]);
    else if (url.startsWith("data:")) { const d = $.data(url); if (d) $.download(name, d[0], d[1]); } else $.go(url, 2);
    return;
  }
  if (raw === "#" || raw === "") { if (raw === "#") { window.scrollTo(0, 0); } if (raw === "#" && location.hash) location.hash = ""; return; }
  if (MAC ? e?.metaKey : e?.ctrlKey) go(url, 1); else aim(a.target, url);
};
const noHash = (u) => u.split("#")[0];
/** Goes to an address in the window of that name; `body`: a form that is posted. */
const aim = (name, url, body = null) => {
  name = str(name || "");
  if (OUTER && /^_(top|parent)$/i.test(name)) return $.lift(url, body, /top/i.test(name));
  if (name && name[0] !== "_") { for (const f of $.all(document, "iframe")) if (f.getAttribute("name") === name) return $.steer($.frameNumber(f), url, body); }
  if (body !== null) $.go(url, 3, body); else go(url, !name || /^_(self|top|parent)$/i.test(name) || name === window.name ? 0 : 1);
};
const go = (url, how) => {
  const now = $.url();
  if (!how && url.includes("#") && noHash(url) === noHash(now)) {
    if (url !== now) { $.setUrl(url); entries.splice(at + 1); entries.push({ url, state: null }); at++; hashed(now, url); }
    toHash();
    return;
  }
  $.go(url, how);
};
const toHash = () => {
  const h = decodeURIComponent(location.hash.slice(1));
  const n = h && (document.getElementById(h) ?? document.querySelector(`a[name="${CSS.escape(h)}"]`));
  $.target(h);
  if (n) n.scrollIntoView(); else if (h === "top") window.scrollTo(0, 0);
};
const hashed = (oldURL, newURL) => setTimeout(() => fire(window, events.HashChangeEvent, "hashchange", { oldURL, newURL }), 0);

// ── Nodes ──
const illegal = () => { throw new TypeError("Illegal constructor"); };
class Node extends EventTarget {
  constructor() { super(); illegal(); }
  get ownerDocument() {
    if (this.nodeType === 9) return null;
    if (this.isConnected) return document;
    let r = this;
    for (let p; (p = r.parentNode);) r = p;
    return r.nodeType === 9 ? r : document;
  }
  get baseURI() { return $.url(); }
  getRootNode(o) { let n = this; for (let p; (p = n.parentNode ?? (o?.composed ? $.host(n) : null)); ) n = p; return n; }
  replaceChild(a, b) {
    if (b.parentNode !== this) throw new DOMException("The node to be replaced is not a child of this node.", "NotFoundError");
    const next = b.nextSibling === a ? a.nextSibling : b.nextSibling;
    this.removeChild(b);
    this.insertBefore(a, next);
    return b;
  }
  get childNodes() { return $.list(NodeList.prototype, this, 0, ""); }
  hasChildNodes() { return this.firstChild !== null; }
  normalize() {
    for (let c = this.firstChild; c; ) {
      const n = c.nextSibling;
      if (c.nodeType === 3) { if (!c.data) c.remove(); else if (n?.nodeType === 3) { c.data += n.data; n.remove(); continue; } } else c.normalize();
      c = n;
    }
  }
  isSameNode(o) { return this === o; }
  isEqualNode(o) { return !!o && o.nodeType === this.nodeType && (this.nodeType === 1 ? this.outerHTML === o.outerHTML : this.nodeValue === o.nodeValue); }
  compareDocumentPosition(o) {
    if (this === o) return 0;
    if (this.contains(o)) return 20;
    if (o.contains(this)) return 10;
    if (this.getRootNode() !== o.getRootNode()) return 35;
    return $.order(this, o) < 0 ? 4 : 2;
  }
  get [Symbol.toStringTag]() { return this.constructor.name; }
}
const kinds = { ELEMENT_NODE: 1, ATTRIBUTE_NODE: 2, TEXT_NODE: 3, COMMENT_NODE: 8, DOCUMENT_NODE: 9, DOCUMENT_TYPE_NODE: 10, DOCUMENT_FRAGMENT_NODE: 11, DOCUMENT_POSITION_DISCONNECTED: 1, DOCUMENT_POSITION_PRECEDING: 2, DOCUMENT_POSITION_FOLLOWING: 4, DOCUMENT_POSITION_CONTAINS: 8, DOCUMENT_POSITION_CONTAINED_BY: 16 };
def(Node, kinds); def(Node.prototype, kinds);
const toNode = (l) => {
  if (l.length === 1) return l[0] instanceof Node ? l[0] : $.text(str(l[0]));
  const f = $.fragment();
  for (const x of l) f.appendChild(x instanceof Node ? x : $.text(str(x)));
  return f;
};
const childish = {
  remove() { this.parentNode?.removeChild(this); },
  before(...l) { this.parentNode?.insertBefore(toNode(l), this); },
  after(...l) { const n = toNode(l); this.parentNode?.insertBefore(n, this.nextSibling); },
  replaceWith(...l) { const p = this.parentNode; if (!p) return; const n = this.nextSibling; p.removeChild(this); p.insertBefore(toNode(l), n); },
};
const parental = {
  append(...l) { this.appendChild(toNode(l)); },
  prepend(...l) { this.insertBefore(toNode(l), this.firstChild); },
  replaceChildren(...l) { while (this.firstChild) this.removeChild(this.firstChild); if (l.length) this.appendChild(toNode(l)); },
  get children() { return $.list(HTMLCollection.prototype, this, 1, ""); },
  querySelectorAll(s) { return $.fixed(NodeList.prototype, $.all(this, str(s))); },
};
class CharacterData extends Node {
  get data() { return this.nodeValue; }
  set data(v) { this.nodeValue = v ?? ""; }
  get length() { return this.data.length; }
  appendData(s) { this.data += s; }
  substringData(a, n) { return this.data.substr(a, n); }
  insertData(a, s) { this.replaceData(a, 0, s); }
  deleteData(a, n) { this.replaceData(a, n, ""); }
  replaceData(a, n, s) { const d = this.data; this.data = d.slice(0, a) + s + d.slice(a + n); }
  get nextElementSibling() { let n = this; while ((n = n.nextSibling) && n.nodeType !== 1); return n; }
  get previousElementSibling() { let n = this; while ((n = n.previousSibling) && n.nodeType !== 1); return n; }
}
def(CharacterData.prototype, childish);
class Text extends CharacterData {
  constructor(s = "") { return $.text(str(s)); }
  get wholeText() { return this.data; }
  splitText(i) { const n = $.text(this.data.slice(i)); this.data = this.data.slice(0, i); this.parentNode?.insertBefore(n, this.nextSibling); return n; }
}
class Comment extends CharacterData { constructor(s = "") { return $.comment(str(s)); } }
class DocumentType extends Node { get name() { return "html"; } get publicId() { return ""; } get systemId() { return ""; } }
def(DocumentType.prototype, childish);
class DocumentFragment extends Node {
  constructor() { return $.fragment(); }
  getElementById(id) { return this.querySelector("#" + CSS.escape(id)); }
}
def(DocumentFragment.prototype, parental);
const shut = new WeakSet(), given = new WeakSet(), worn = new WeakMap(), wear = (r) => $.adopt(r, worn.get(r).map((s) => s.text_).join("\n"));
class ShadowRoot extends DocumentFragment {
  get host() { return $.host(this); }
  get mode() { return shut.has(this) ? "closed" : "open"; }
  get activeElement() { const n = $.focused(); return n && holds(this, n) ? seenFrom(n, this) : null; }
  get styleSheets() { return $.all(this, "style,link[rel~=stylesheet]").map(sheetOf); }
  get adoptedStyleSheets() { return worn.get(this) ?? []; }
  set adoptedStyleSheets(l) { worn.set(this, [...l]); for (const s of l) s.on_.add(this); wear(this); }
  elementFromPoint(x, y) { const n = $.at(+x, +y); return n && seenFrom(n, this); }
}

// ── Lists ──
const listy = {
  item(i) { return this[i] ?? null; },
  *[Symbol.iterator]() { for (let i = 0; i < this.length; i++) yield this[i]; },
};
class NodeList {
  forEach(f, t) { for (let i = 0; i < this.length; i++) f.call(t, this[i], i, this); }
  *entries() { for (let i = 0; i < this.length; i++) yield [i, this[i]]; }
  *keys() { for (let i = 0; i < this.length; i++) yield i; }
  values() { return this[Symbol.iterator](); }
}
class RadioNodeList extends NodeList {
  get value() { for (const x of this) if (x.checked) return x.value; return ""; }
  set value(v) { for (const x of this) if (x.value === str(v)) x.checked = true; }
}
class HTMLCollection { namedItem(n) { for (const x of this) if (x.id === n || x.getAttribute("name") === n) return x; return null; } }
class HTMLOptionsCollection extends HTMLCollection {
  add(o, b = null) { this[S].add(o, b); }
  remove(i) { this[i]?.remove(); }
  get selectedIndex() { return this[S].selectedIndex; }
  set selectedIndex(i) { this[S].selectedIndex = i; }
}
const S = Symbol("select");
class HTMLFormControlsCollection extends HTMLCollection {
  namedItem(n) { const l = [...this].filter((x) => x.id === n || x.getAttribute("name") === n); return l.length > 1 ? $.fixed(RadioNodeList.prototype, l) : l[0] ?? null; }
}
def(NodeList.prototype, listy); def(HTMLCollection.prototype, listy);
for (const C of [NodeList, HTMLCollection]) def(C.prototype, { get [Symbol.toStringTag]() { return this.constructor.name; } });

class DOMTokenList {
  #n; #a;
  constructor(n, a) { this.#n = n; this.#a = a; }
  get value() { return this.#n.getAttribute(this.#a) ?? ""; }
  set value(v) { this.#n.setAttribute(this.#a, v); }
  #all() { return [...new Set(this.value.split(/[ \t\n\f\r]+/).filter(Boolean))]; }
  #ok(t) {
    t = str(t);
    if (!t) throw new DOMException("The token provided must not be empty.", "SyntaxError");
    if (/[ \t\n\f\r]/.test(t)) throw new DOMException(`The token provided ('${t}') contains HTML space characters, which are not valid in tokens.`, "InvalidCharacterError");
    return t;
  }
  get length() { return this.#all().length; }
  item(i) { return this.#all()[i] ?? null; }
  contains(t) { return this.#a === "class" ? $.hasClass(this.#n, str(t)) : this.#all().includes(str(t)); }
  add(...l) { const a = this.#all(), n = a.length; for (const t of l) if (!a.includes(this.#ok(t))) a.push(t); if (a.length > n) this.value = a.join(" "); }
  remove(...l) { const a = this.#all(), b = a.filter((x) => !l.map((t) => this.#ok(t)).includes(x)); if (b.length < a.length) this.value = b.join(" "); }
  toggle(t, on) {
    const has = this.contains(this.#ok(t));
    if (on === undefined) on = !has;
    if (on && !has) this.add(t); else if (!on && has) this.remove(t);
    return !!on;
  }
  replace(a, b) { const l = this.#all(), i = l.indexOf(a); if (i < 0) return false; l[i] = this.#ok(b); this.value = [...new Set(l)].join(" "); return true; }
  supports() { return true; }
  forEach(f, t) { this.#all().forEach((x, i) => f.call(t, x, i, this)); }
  entries() { return this.#all().entries(); } keys() { return this.#all().keys(); } values() { return this.#all().values(); }
  [Symbol.iterator]() { return this.#all().values(); }
  toString() { return this.value; }
  get [Symbol.toStringTag]() { return "DOMTokenList"; }
}

// ── Places ──
class DOMRectReadOnly {
  constructor(x = 0, y = 0, width = 0, height = 0) { this.x = x; this.y = y; this.width = width; this.height = height; }
  get left() { return Math.min(this.x, this.x + this.width); } get right() { return Math.max(this.x, this.x + this.width); }
  get top() { return Math.min(this.y, this.y + this.height); } get bottom() { return Math.max(this.y, this.y + this.height); }
  toJSON() { const { x, y, width, height, top, right, bottom, left } = this; return { x, y, width, height, top, right, bottom, left }; }
  static fromRect(r = {}) { return new this(r.x, r.y, r.width, r.height); }
}
class DOMRect extends DOMRectReadOnly {}
class DOMPointReadOnly {
  constructor(x = 0, y = 0, z = 0, w = 1) { this.x = x; this.y = y; this.z = z; this.w = w; }
  matrixTransform(m) { return new DOMPoint(m.a * this.x + m.c * this.y + m.e, m.b * this.x + m.d * this.y + m.f); }
  static fromPoint(p = {}) { return new this(p.x, p.y, p.z, p.w); }
}
class DOMPoint extends DOMPointReadOnly {}
class DOMMatrixReadOnly {
  constructor(m) {
    if (typeof m === "string") { const k = /matrix\(([^)]*)\)/.exec(m); m = k ? k[1].split(",").map(Number) : undefined; }
    [this.a, this.b, this.c, this.d, this.e, this.f] = m?.length === 16 ? [m[0], m[1], m[4], m[5], m[12], m[13]] : m ?? [1, 0, 0, 1, 0, 0];
  }
  get is2D() { return true; }
  get isIdentity() { return this.a === 1 && !this.b && !this.c && this.d === 1 && !this.e && !this.f; }
  get m11() { return this.a; } get m12() { return this.b; } get m21() { return this.c; } get m22() { return this.d; } get m41() { return this.e; } get m42() { return this.f; }
  multiply(o) { const m = this; return new DOMMatrix([m.a * o.a + m.c * o.b, m.b * o.a + m.d * o.b, m.a * o.c + m.c * o.d, m.b * o.c + m.d * o.d, m.a * o.e + m.c * o.f + m.e, m.b * o.e + m.d * o.f + m.f]); }
  translate(x = 0, y = 0) { return this.multiply({ a: 1, b: 0, c: 0, d: 1, e: x, f: y }); }
  scale(x = 1, y = x) { return this.multiply({ a: x, b: 0, c: 0, d: y, e: 0, f: 0 }); }
  rotate(deg = 0) { const r = deg * Math.PI / 180, c = Math.cos(r), s = Math.sin(r); return this.multiply({ a: c, b: s, c: -s, d: c, e: 0, f: 0 }); }
  inverse() { const { a, b, c, d, e, f } = this, k = a * d - b * c; return new DOMMatrix([d / k, -b / k, -c / k, a / k, (c * f - d * e) / k, (b * e - a * f) / k]); }
  transformPoint(p) { return DOMPoint.fromPoint(p).matrixTransform(this); }
  toString() { return `matrix(${this.a}, ${this.b}, ${this.c}, ${this.d}, ${this.e}, ${this.f})`; }
}
class DOMMatrix extends DOMMatrixReadOnly {
  #set(m) { Object.assign(this, { a: m.a, b: m.b, c: m.c, d: m.d, e: m.e, f: m.f }); return this; }
  multiplySelf(o) { return this.#set(this.multiply(o)); } translateSelf(x, y) { return this.#set(this.translate(x, y)); }
  scaleSelf(x, y) { return this.#set(this.scale(x, y)); } rotateSelf(d) { return this.#set(this.rotate(d)); } invertSelf() { return this.#set(this.inverse()); }
}

// ── Elements ──
class Attr {
  #n; #k; #v = "";
  constructor(n, k) { this.#n = n; this.#k = k; }
  static give(a, n) { const v = a.value; a.#n = n; n.setAttribute(a.#k, v); }
  get name() { return this.#k; } get localName() { return this.#k; } get nodeName() { return this.#k; } get specified() { return true; }
  get value() { return this.#n ? this.#n.getAttribute(this.#k) ?? "" : this.#v; } set value(v) { if (this.#n) this.#n.setAttribute(this.#k, v); else this.#v = str(v); }
  get nodeValue() { return this.value; } get textContent() { return this.value; } get namespaceURI() { return null; } get prefix() { return null; } get ownerElement() { return this.#n; } get nodeType() { return 2; }
}
class Element extends Node {
  get namespaceURI() { return ["http://www.w3.org/1999/xhtml", "http://www.w3.org/2000/svg", "http://www.w3.org/1998/Math/MathML"][$.ns(this)]; }
  get prefix() { return null; }
  get classList() { return new DOMTokenList(this, "class"); }
  set classList(v) { this.className = v; }
  get attributes() { const l = this.getAttributeNames().map((k) => new Attr(this, k)); for (const a of l) if (!(a.name in l)) l[a.name] = a; l.getNamedItem = (k) => l.find((a) => a.name === k) ?? null; l.item = (i) => l[i] ?? null; return l; }
  getAttributeNode(k) { return this.hasAttribute(k) ? new Attr(this, k) : null; }
  setAttributeNode(a) { const was = this.getAttributeNode(a.name); if (a.ownerElement !== this) Attr.give(a, this); return was; }
  removeAttributeNode(a) { this.removeAttribute(a.name); return a; }
  getElementsByTagNameNS(_, t) { return this.getElementsByTagName(t); }
  webkitMatchesSelector(s) { return this.matches(s); }
  scrollIntoViewIfNeeded(mid = true) { const r = this.getBoundingClientRect(); if (r.top < 0 || r.bottom > innerHeight) this.scrollIntoView({ block: mid ? "center" : "nearest" }); }
  hasAttributes() { return this.getAttributeNames().length > 0; }
  getAttributeNS(_, k) { return this.getAttribute(k); }
  setAttributeNS(_, k, v) { this.setAttribute(k === "xlink:href" ? "href" : k, v); }
  removeAttributeNS(_, k) { this.removeAttribute(k); }
  hasAttributeNS(_, k) { return this.hasAttribute(k); }
  toggleAttribute(k, on) {
    const has = this.hasAttribute(k);
    if (on === undefined) on = !has;
    if (on && !has) this.setAttribute(k, ""); else if (!on && has) this.removeAttribute(k);
    return !!on;
  }
  get outerHTML() { return $.outer(this); }
  set outerHTML(v) { const p = this.parentNode; if (p) this.replaceWith($.parse(p, str(v))); }
  insertAdjacentHTML(where, html) { this.insertAdjacentElement(where, $.parse(/begin|after(?!end)|beforeend/i.test(where) && !/^(beforebegin|afterend)$/i.test(where) ? this : this.parentNode ?? this, str(html))); }
  insertAdjacentText(where, t) { this.insertAdjacentElement(where, $.text(str(t))); }
  insertAdjacentElement(where, n) {
    switch (str(where).toLowerCase()) {
      case "beforebegin": this.parentNode?.insertBefore(n, this); break;
      case "afterbegin": this.insertBefore(n, this.firstChild); break;
      case "beforeend": this.appendChild(n); break;
      case "afterend": this.parentNode?.insertBefore(n, this.nextSibling); break;
      default: throw new DOMException(`The value provided ('${where}') is not one of 'beforebegin', 'afterbegin', 'beforeend', or 'afterend'.`, "SyntaxError");
    }
    return n;
  }
  getElementsByTagName(t) { return $.list(HTMLCollection.prototype, this, 2, str(t)); }
  getElementsByClassName(c) { return $.list(HTMLCollection.prototype, this, 3, str(c)); }
  getBoundingClientRect() { return new DOMRect(...$.rect(this)); }
  getClientRects() { const l = []; const r = $.rects(this); for (let i = 0; i < r.length; i += 4) l.push(new DOMRect(r[i], r[i + 1], r[i + 2], r[i + 3])); l.item = (i) => l[i] ?? null; return l; }
  get scrollTop() { return $.geo(this, 8); } set scrollTop(v) { $.scrollTo(this, undefined, +v || 0, false); }
  get scrollLeft() { return $.geo(this, 9); } set scrollLeft(v) { $.scrollTo(this, +v || 0, undefined, false); }
  scrollTo(x, y) { if (typeof x === "object") $.scrollTo(this, x.left, x.top, x.behavior === "smooth"); else $.scrollTo(this, +x, +y, false); }
  scroll(x, y) { this.scrollTo(x, y); }
  scrollBy(x, y) { const o = typeof x === "object" ? x : { left: x, top: y }; this.scrollTo({ left: this.scrollLeft + (o.left ?? 0), top: this.scrollTop + (o.top ?? 0), behavior: o.behavior }); }
  scrollIntoView(o) { const p = o === false ? { block: "end" } : typeof o === "object" && o ? o : {}; $.into(this, p.block ?? "start", p.inline ?? "nearest", p.behavior === "smooth"); }
  get slot() { return this.getAttribute("slot") ?? ""; } set slot(v) { this.setAttribute("slot", v); }
  get shadowRoot() { const r = $.shadow(this, false); return r && !shut.has(r) ? r : null; }
  attachShadow(o) {
    if (o?.mode !== "open" && o?.mode !== "closed") throw new TypeError("Failed to execute 'attachShadow' on 'Element': the mode is 'open' or 'closed'.");
    const had = $.shadow(this, false);
    if (had && given.has(had)) throw new DOMException("Failed to execute 'attachShadow' on 'Element': Shadow root cannot be created on a host which already hosts a shadow tree.", "NotSupportedError");
    had?.replaceChildren();
    const r = had ?? $.shadow(this, true);
    given.add(r);
    if (o.mode === "closed") shut.add(r);
    $.custom(true);
    return r;
  }
  get assignedSlot() { const s = $.slotOf(this); return s && !shut.has(treeOf(s)) ? s : null; }
  setPointerCapture() { $.capture(this); }
  releasePointerCapture() { $.capture(null); }
  hasPointerCapture() { return $.captured() === this; }
  requestFullscreen() { missing("Full screen"); return Promise.reject(new TypeError("Full screen is not allowed here.")); }
  requestPointerLock() { missing("Pointer lock"); }
  checkVisibility() { return this.isConnected && $.rects(this).length > 0; }
  animate(frames, o) { return new Animation(this, frames, o); }
  getAnimations() { return []; }
}
def(Element.prototype, childish); def(Element.prototype, parental);
const geo = ["offsetLeft", "offsetTop", "offsetWidth", "offsetHeight", "clientTop", "clientLeft", "clientWidth", "clientHeight", , , "scrollWidth", "scrollHeight"];
geo.forEach((k, i) => Object.defineProperty((i < 4 ? HTMLElementOf() : Element).prototype, k, { get() { return $.geo(this, i); }, configurable: true, enumerable: true }));
function HTMLElementOf() { return HTMLElementOf.c ??= HTMLElementClass(); }
function HTMLElementClass() {
  class HTMLElement extends Element {
    constructor() {
      const d = names.get(new.target);
      if (!d) illegal();
      const el = upgrading.pop() ?? $.element(d, 0);
      Object.setPrototypeOf(el, new.target.prototype);
      return el;
    }
    get offsetParent() { return $.offsetParent(this); }
    get style() { return $.style(this); } set style(v) { this.setAttribute("style", v); }
    get dataset() { return $.dataset(this); }
    get innerText() { return $.innerText(this); }
    set innerText(v) {
      const l = str(v).split(/\r\n|\n|\r/);
      if (l.length === 1) { this.textContent = l[0]; return; }
      const f = $.fragment();
      l.forEach((t, i) => { if (i) f.appendChild($.element("br", 0)); if (t) f.appendChild($.text(t)); });
      this.replaceChildren(f);
    }
    get outerText() { return this.innerText; }
    get tabIndex() { const t = parseInt(this.getAttribute("tabindex")); return isNaN(t) ? ($.canFocus(this) ? 0 : -1) : t; }
    set tabIndex(v) { this.setAttribute("tabindex", v); }
    focus(o) { $.focus(this, !o?.preventScroll); }
    blur() { if (document.activeElement === this) $.focus(null, false); }
    click() { if (!this.disabled) dispatch(this, new PointerEvent("click", { bubbles: true, cancelable: true, composed: true, detail: 1, view: window })); }
    get isContentEditable() { return $.editable(this); }
    get contentEditable() { return this.getAttribute("contenteditable") ?? "inherit"; } set contentEditable(v) { this.setAttribute("contenteditable", v); }
    get draggable() { const v = this.getAttribute("draggable"); return v === null ? ["img", "a"].includes($.tag(this)) : v === "true"; } set draggable(v) { this.setAttribute("draggable", !!v); }
    get hidden() { return this.hasAttribute("hidden"); } set hidden(v) { this.toggleAttribute("hidden", !!v); }
    get innert() { return this.hasAttribute("inert"); }
    get popover() { return this.getAttribute("popover"); } set popover(v) { v === null ? this.removeAttribute("popover") : this.setAttribute("popover", v); }
    showPopover() { if (!this.isConnected || pop.has(this)) return; if (this.popover !== "manual") for (const p of [...pop]) if (p.popover !== "manual" && !p.contains(this)) p.hidePopover(); pop.add(this); this.setAttribute("data-popover-open", ""); fire(this, events.ToggleEvent, "toggle", { oldState: "closed", newState: "open" }); }
    hidePopover() { if (!pop.delete(this)) return; this.removeAttribute("data-popover-open"); fire(this, events.ToggleEvent, "toggle", { oldState: "open", newState: "closed" }); }
    togglePopover(on) { const open = on ?? !pop.has(this); open ? this.showPopover() : this.hidePopover(); return open; }
    attachInternals() { return { setFormValue() {}, setValidity() {}, states: new Set() }; }
  }
  return HTMLElement;
}
const pop = new Set();
const HTMLElement = HTMLElementOf();
const names = new Map(), upgrading = [];
/** Attributes that are properties too: text, yes/no, a number, an address. */
const plain = (C, list) => { for (const k of list.split(" ")) { const [p, a = p.toLowerCase()] = k.split(":"); Object.defineProperty(C.prototype, p, { get() { return this.getAttribute(a) ?? ""; }, set(v) { this.setAttribute(a, v); }, configurable: true, enumerable: true }); } };
const yesno = (C, list) => { for (const k of list.split(" ")) { const [p, a = p.toLowerCase()] = k.split(":"); Object.defineProperty(C.prototype, p, { get() { return this.hasAttribute(a); }, set(v) { this.toggleAttribute(a, !!v); }, configurable: true, enumerable: true }); } };
const whole = (C, list) => { for (const k of list.split(" ")) { const [p, d = "0"] = k.split(":"); Object.defineProperty(C.prototype, p, { get() { const n = parseInt(this.getAttribute(p.toLowerCase())); return isNaN(n) ? +d : n; }, set(v) { this.setAttribute(p.toLowerCase(), Math.trunc(v)); }, configurable: true, enumerable: true }); } };
const address = (C, list) => { for (const p of list.split(" ")) Object.defineProperty(C.prototype, p, { get() { const v = this.getAttribute(p); return v === null ? "" : $.join(v) ?? v; }, set(v) { this.setAttribute(p, v); }, configurable: true, enumerable: true }); };
plain(HTMLElement, "title lang dir accessKey role enterKeyHint inputMode nonce autocapitalize");
yesno(HTMLElement, "autofocus inert");
for (const k of ["role", "ariaLabel", "ariaHidden", "ariaExpanded", "ariaPressed", "ariaChecked", "ariaSelected", "ariaCurrent", "ariaDisabled", "ariaLive", "ariaValueNow", "ariaValueText"]) { const a = k === "role" ? k : "aria-" + k.slice(4).toLowerCase(); Object.defineProperty(Element.prototype, k, { get() { return this.getAttribute(a); }, set(v) { v === null ? this.removeAttribute(a) : this.setAttribute(a, v); }, configurable: true }); }

const classes = {};
const el = (name, tags, more = {}, base = HTMLElement) => {
  const C = { [name]: class extends base {} }[name];
  def(C.prototype, more);
  for (const t of tags.split(" ")) if (t) classes[t] = C;
  show({ [name]: C });
  return C;
};
const links = {
  get text() { return this.textContent; }, toString() { return this.href; }, get relList() { return new DOMTokenList(this, "rel"); },
};
for (const k of ["protocol", "host", "hostname", "port", "pathname", "search", "hash", "origin"]) Object.defineProperty(links, k, { get() { return $.cut(this.href)?.[k] ?? ""; }, enumerable: true });
const fields = {
  get form() { return $.form(this); },
  get labels() { return $.fixed(NodeList.prototype, [...document.querySelectorAll("label")].filter((l) => l.control === this)); },
  get validity() { const p = $.problem(this), v = (k) => p === k; return { valid: !p, valueMissing: v("missing"), typeMismatch: v("email") || v("url"), badInput: v("number"), tooShort: v("short"), tooLong: v("long"), rangeUnderflow: v("low"), rangeOverflow: v("high"), stepMismatch: v("step"), patternMismatch: v("pattern"), customError: v("custom") }; },
  get validationMessage() { return $.problem(this) === "custom" ? this[M] : $.message(this); },
  get willValidate() { return !this.disabled; },
  checkValidity() { check(this); if (!$.problem(this)) return true; simple(this, "invalid", { cancelable: true }); return false; },
  reportValidity() { check(this); if (!$.problem(this)) return true; if (simple(this, "invalid", { cancelable: true })) { $.focus(this, true); $.bubble(this, this.validationMessage); } return false; },
  setCustomValidity(m) { def(this, { [M]: str(m) }); $.refuse(this, !!this[M]); },
  get type() { return $.type(this); }, set type(v) { this.setAttribute("type", v); },
  get value() { return $.value(this); }, set value(v) { $.setValue(this, v === null ? "" : str(v)); },
  get defaultValue() { return this.getAttribute("value") ?? ""; }, set defaultValue(v) { this.setAttribute("value", v); },
};
const M = Symbol("message");
const check = (n) => { const p = n.getAttribute("pattern"); if (p === null) return; let bad = false; try { bad = n.value !== "" && !new RegExp(`^(?:${p})$`, "v").test(n.value); } catch { try { bad = !new RegExp(`^(?:${p})$`, "u").test(n.value); } catch {} } $.mismatch(n, bad); };
const texty = {
  get selectionStart() { return $.sel(this, 0); }, set selectionStart(v) { $.setSel(this, v, Math.max(v, $.sel(this, 1))); },
  get selectionEnd() { return $.sel(this, 1); }, set selectionEnd(v) { $.setSel(this, Math.min(v, $.sel(this, 0)), v); },
  get selectionDirection() { return "none"; },
  setSelectionRange(a, b) { $.setSel(this, a, b); },
  select() { $.setSel(this, 0, this.value.length); $.focus(this, false); },
  setRangeText(t, a = $.sel(this, 0), b = $.sel(this, 1)) { const v = this.value; this.value = v.slice(0, a) + t + v.slice(b); $.setSel(this, a, a + t.length); },
};
const all = (o, ...l) => { for (const m of l) def(o, m); return o; };

const Unknown = el("HTMLUnknownElement", "");
for (const [n, t] of Object.entries({ HTMLHtmlElement: "html", HTMLHeadElement: "head", HTMLBodyElement: "body", HTMLTitleElement: "title", HTMLDivElement: "div", HTMLSpanElement: "span", HTMLParagraphElement: "p", HTMLHeadingElement: "h1 h2 h3 h4 h5 h6", HTMLUListElement: "ul", HTMLOListElement: "ol", HTMLLIElement: "li", HTMLPreElement: "pre", HTMLQuoteElement: "blockquote q", HTMLBRElement: "br", HTMLHRElement: "hr", HTMLMetaElement: "meta", HTMLBaseElement: "base", HTMLModElement: "ins del", HTMLTimeElement: "time", HTMLDataElement: "data", HTMLPictureElement: "picture", HTMLSourceElement: "source", HTMLTrackElement: "track", HTMLDListElement: "dl", HTMLMenuElement: "menu", HTMLMapElement: "map", HTMLTableCaptionElement: "caption", HTMLTableColElement: "col colgroup", HTMLLegendElement: "legend", HTMLOptGroupElement: "optgroup", HTMLSlotElement: "slot", HTMLObjectElement: "object", HTMLEmbedElement: "embed" })) el(n, t);
yesno(HTMLOptGroupElement, "disabled"); plain(HTMLOptGroupElement, "label"); plain(HTMLMetaElement, "name content httpEquiv:http-equiv"); whole(HTMLLIElement, "value"); whole(HTMLOListElement, "start:1"); yesno(HTMLOListElement, "reversed"); plain(HTMLTimeElement, "dateTime"); plain(HTMLSourceElement, "type srcset media"); address(HTMLSourceElement, "src"); address(HTMLBaseElement, "href"); whole(HTMLTableColElement, "span:1");
def(HTMLTitleElement.prototype, { get text() { return this.textContent; }, set text(v) { this.textContent = v; } });
def(HTMLSlotElement.prototype, {
  assignedNodes(o) { const h = $.host(treeOf(this)), l = h ? [...h.childNodes].filter((n) => (n instanceof Element || n instanceof Text) && $.slotOf(n) === this) : []; return !l.length && o?.flatten && h ? [...this.childNodes] : l; },
  assignedElements(o) { return this.assignedNodes(o).filter((n) => n instanceof Element); },
});
const A = el("HTMLAnchorElement", "a", links); plain(A, "target download rel hreflang type"); address(A, "href");
const Area = el("HTMLAreaElement", "area", links); plain(Area, "target alt coords shape"); address(Area, "href");
const LinkEl = el("HTMLLinkElement", "link", { get relList() { return new DOMTokenList(this, "rel"); }, get sheet() { return sheetOf(this); } }); plain(LinkEl, "rel type media as crossOrigin"); address(LinkEl, "href"); yesno(LinkEl, "disabled");
const StyleEl = el("HTMLStyleElement", "style", { get sheet() { return sheetOf(this); } }); plain(StyleEl, "media type");
const ScriptEl = el("HTMLScriptElement", "script", { get text() { return this.textContent; }, set text(v) { this.textContent = v; } }); plain(ScriptEl, "type crossOrigin charset integrity"); yesno(ScriptEl, "defer noModule async"); address(ScriptEl, "src");
def(ScriptEl, { supports(t) { return ["classic", "module", "importmap"].includes(t); } });
const Img = el("HTMLImageElement", "img", {
  get width() { return this.isConnected ? $.geo(this, 6) : parseInt(this.getAttribute("width")) || $.media(this, 0); }, set width(v) { this.setAttribute("width", v); },
  get height() { return this.isConnected ? $.geo(this, 7) : parseInt(this.getAttribute("height")) || $.media(this, 1); }, set height(v) { this.setAttribute("height", v); },
  get naturalWidth() { return $.media(this, 0); }, get naturalHeight() { return $.media(this, 1); },
  get complete() { return $.media(this, 2) !== 1; }, get currentSrc() { return this.src; },
  decode() { return new Promise((ok, no) => { if (this.complete) return $.media(this, 2) === 2 ? ok() : no(new DOMException("The source image cannot be decoded.", "EncodingError")); this.addEventListener("load", () => ok(), { once: true }); this.addEventListener("error", () => no(new DOMException("The source image cannot be decoded.", "EncodingError")), { once: true }); }); },
}); plain(Img, "alt srcset sizes crossOrigin loading decoding useMap referrerPolicy"); address(Img, "src");
el("HTMLMediaElement", ""); yesno(HTMLMediaElement, "autoplay controls defaultMuted:muted playsInline"); address(HTMLMediaElement, "src"); plain(HTMLMediaElement, "preload crossOrigin");
el("HTMLAudioElement", "audio", {}, HTMLMediaElement); whole(el("HTMLVideoElement", "video", { get videoWidth() { return $.media(this, 0); }, get videoHeight() { return $.media(this, 1); } }, HTMLMediaElement), "width height"); address(HTMLVideoElement, "poster");
/** Another page as its neighbour sees it: it takes messages and goes elsewhere, no more. */
const stranger = (post, to, closed, up) => {
  const no = () => { throw new DOMException(`Blocked a frame with origin "${$.origin()}" from accessing another page: in this viewer each has a script world of its own; use postMessage.`, "SecurityError"); };
  const place = { get href() { return no(); }, set href(u) { to($.join(str(u)) ?? ""); }, replace(u) { this.href = u; }, assign(u) { this.href = u; }, reload() { no(); }, toString() { return no(); } };
  for (const k of ["origin", "host", "hostname", "pathname", "search", "hash", "protocol"]) Object.defineProperty(place, k, { get: no });
  const w = {
    postMessage(d, o, l) {
      let t = typeof o === "object" && o !== null ? o.targetOrigin ?? "/" : o === undefined ? "/" : str(o);
      if (t !== "*" && t !== "/") { const u = $.cut(t); if (!u) throw new DOMException(`Failed to execute 'postMessage' on 'Window': Invalid target origin '${t}' in a call to 'postMessage'.`, "SyntaxError"); t = u.origin; }
      const m = pack(d, l ? [...l] : typeof o === "object" ? moved(o) : [], post);
      $.post(post, 0, m.words, m.bins, t);
      m.done();
    },
    focus() {}, blur() {}, close() {}, length: 0, opener: null, get closed() { return closed(); }, get document() { return no(); }, get location() { return place; }, set location(u) { place.href = u; },
  };
  w.window = w.self = w.frames = w;
  if (!up) { w.parent = window; Object.defineProperty(w, "top", { get: () => window.top }); }
  return w;
};
const insides = new Map();
const windowOf = (id) => {
  if (!insides.has(id)) { for (const k of [...insides.keys()]) if (!$.frameIs(k)) insides.delete(k); insides.set(id, stranger(id, (u) => $.steer(id, u, null), () => !$.frameIs(id), false)); }
  return insides.get(id);
};
const Frame = el("HTMLIFrameElement", "iframe", {
  get contentWindow() { const id = $.frameNumber(this); return id ? windowOf(id) : null; },
  get contentDocument() { if ($.frameNumber(this)) missing("contentDocument of an iframe"); return null; },
}); plain(Frame, "srcdoc name width height allow sandbox loading referrerPolicy"); yesno(Frame, "allowFullscreen"); address(Frame, "src");
const Canvas = el("HTMLCanvasElement", "canvas", {
  get width() { const n = parseInt(this.getAttribute("width")); return n >= 0 ? n : 300; }, set width(v) { this.setAttribute("width", Math.max(0, v | 0)); },
  get height() { const n = parseInt(this.getAttribute("height")); return n >= 0 ? n : 150; }, set height(v) { this.setAttribute("height", Math.max(0, v | 0)); },
  getContext(k, o) { if (k === "2d") return $.context(this, CanvasRenderingContext2D.prototype, o?.alpha === false); if (k === "bitmaprenderer") { missing("The bitmap renderer"); return null; }
    if (!/^(experimental-)?webgl2?$|^webgpu$/.test(k)) return null;
    const why = `${k === "webgpu" ? "WebGPU" : "WebGL"} is not there: this viewer draws pages with the processor, without 3D hardware. getContext("${k}") gives null.`;
    if (!told.has(why)) { told.add(why); $.say(3, why); }
    if (k !== "webgpu") { const e = new Event("webglcontextcreationerror", { cancelable: true }); e.statusMessage = why; this.dispatchEvent(e); }
    return null; },
  toDataURL() { return "data:image/png;base64," + $.base64($.png(this)); },
  toBlob(f) { const b = new Blob([$.png(this)], { type: "image/png" }); setTimeout(() => f(b), 0); },
  captureStream() { missing("Recording a canvas"); return null; }, transferControlToOffscreen() { missing("OffscreenCanvas"); return this; },
});
const Button = el("HTMLButtonElement", "button", all({}, fields, { get value() { return this.getAttribute("value") ?? ""; }, set value(v) { this.setAttribute("value", v); } })); plain(Button, "name formAction formMethod"); yesno(Button, "disabled formNoValidate");
const Input = el("HTMLInputElement", "input", all({}, fields, texty, {
  get checked() { return $.checked(this); }, set checked(v) { $.setChecked(this, !!v); },
  get indeterminate() { return $.mixed(this); }, set indeterminate(v) { $.setMixed(this, !!v); },
  get defaultChecked() { return this.hasAttribute("checked"); }, set defaultChecked(v) { this.toggleAttribute("checked", !!v); },
  get valueAsNumber() { return /^(date|time|month|week|datetime)/.test(this.type) ? Date.parse(this.type === "time" ? `1970-01-01T${this.value}Z` : this.value) : this.value === "" ? NaN : +this.value; },
  set valueAsNumber(v) { this.value = this.type === "date" ? new Date(v).toISOString().slice(0, 10) : isNaN(v) ? "" : v; },
  get valueAsDate() { const d = new Date(this.valueAsNumber); return isNaN(d) ? null : d; }, set valueAsDate(d) { this.value = d ? d.toISOString().slice(...(this.type === "time" ? [11, 16] : [0, 10])) : ""; },
  get files() { return $.type(this) === "file" ? this[F] ?? $.fixed(FileList.prototype, []) : null; }, set files(v) { def(this, { [F]: v }); },
  get list() { const l = this.getAttribute("list"); return l ? document.getElementById(l) : null; },
  stepUp(n = 1) { step(this, n); }, stepDown(n = 1) { step(this, -n); }, showPicker() { $.open(this); },
  get width() { return $.geo(this, 2); }, get height() { return $.geo(this, 3); },
})); plain(Input, "name placeholder min max step pattern accept autocomplete alt"); yesno(Input, "disabled required readOnly multiple"); whole(Input, "maxLength:-1 minLength:-1 size:20"); address(Input, "src");
const F = Symbol("files");
const step = (n, by) => { const s = parseFloat(n.step) || 1, d = (str(s).split(".")[1] || "").length; let v = (parseFloat(n.value) || 0) + by * s; if (n.min !== "" && v < +n.min) v = +n.min; if (n.max !== "" && v > +n.max) v = +n.max; n.value = v.toFixed(Math.max(d, (str(n.min).split(".")[1] || "").length)); };
class FileList { item(i) { return this[i] ?? null; } }
def(FileList.prototype, { [Symbol.iterator]: listy[Symbol.iterator] });
const Area2 = el("HTMLTextAreaElement", "textarea", all({}, fields, texty, { get type() { return "textarea"; }, get defaultValue() { return this.textContent; }, set defaultValue(v) { this.textContent = v; }, get textLength() { return this.value.length; } })); plain(Area2, "name placeholder wrap autocomplete"); yesno(Area2, "disabled required readOnly"); whole(Area2, "rows:2 cols:20 maxLength:-1 minLength:-1");
const Select = el("HTMLSelectElement", "select", all({}, fields, {
  get type() { return this.multiple ? "select-multiple" : "select-one"; },
  get options() { return def($.list(HTMLOptionsCollection.prototype, this, 4, ""), { [S]: this }); },
  get selectedOptions() { return $.fixed(HTMLCollection.prototype, [...this.options].filter((o) => o.selected)); },
  get selectedIndex() { return $.chosen(this); }, set selectedIndex(i) { $.choose(this, i | 0); },
  get length() { return this.options.length; }, set length(n) { const o = this.options; while (o.length > n) o[o.length - 1].remove(); },
  add(o, b = null) { if (typeof b === "number") b = this.options[b] ?? null; (b?.parentNode ?? this).insertBefore(o, b); },
  item(i) { return this.options[i] ?? null; }, namedItem(n) { return this.options.namedItem(n); },
  remove(i) { if (i === undefined) childish.remove.call(this); else this.options[i]?.remove(); }, showPicker() { $.open(this); },
  *[Symbol.iterator]() { yield* this.options; },
})); plain(Select, "name autocomplete"); yesno(Select, "disabled required multiple"); whole(Select, "size");
const Opt = el("HTMLOptionElement", "option", {
  get value() { return this.getAttribute("value") ?? this.text; }, set value(v) { this.setAttribute("value", v); },
  get text() { return this.textContent.trim().replace(/\s+/g, " "); }, set text(v) { this.textContent = v; },
  get label() { return this.getAttribute("label") ?? this.text; }, set label(v) { this.setAttribute("label", v); },
  get selected() { const s = this.closest("select"); return s && !s.multiple ? s.options[s.selectedIndex] === this : $.selected(this); },
  set selected(v) { $.select(this, !!v); },
  get index() { const s = this.closest("select"); return s ? [...s.options].indexOf(this) : 0; }, get form() { return this.closest("select")?.form ?? null; },
}); yesno(Opt, "disabled defaultSelected:selected");
const Label = el("HTMLLabelElement", "label", { get control() { const f = this.getAttribute("for"); return f !== null ? document.getElementById(f) : this.querySelector("input:not([type=hidden]),select,textarea,button,output,meter,progress"); }, get form() { return this.control?.form ?? null; } }); plain(Label, "htmlFor:for");
const FieldSet = el("HTMLFieldSetElement", "fieldset", { get elements() { return $.fixed(HTMLCollection.prototype, [...this.querySelectorAll("input,select,textarea,button,output,fieldset")]); }, get form() { return $.form(this); }, checkValidity() { return [...this.elements].every((x) => !x.checkValidity || x.checkValidity()); } }); plain(FieldSet, "name"); yesno(FieldSet, "disabled");
const Output = el("HTMLOutputElement", "output", { get value() { return this.textContent; }, set value(v) { this.textContent = v; }, get form() { return $.form(this); } }); plain(Output, "name htmlFor:for");
const real = (C, l) => { for (const [k, d] of Object.entries(l)) Object.defineProperty(C.prototype, k, { get() { const x = parseFloat(this.getAttribute(k)); return isNaN(x) ? d : x; }, set(v) { this.setAttribute(k, v); }, configurable: true }); };
real(el("HTMLProgressElement", "progress", { get position() { return this.hasAttribute("value") ? this.value / this.max : -1; } }), { value: 0, max: 1 });
real(el("HTMLMeterElement", "meter"), { value: 0, min: 0, max: 1, low: 0, high: 1, optimum: 0.5 });
el("HTMLDataListElement", "datalist", { get options() { return $.list(HTMLCollection.prototype, this, 4, ""); } });
const Form = el("HTMLFormElement", "form", {
  get elements() { return $.list(HTMLFormControlsCollection.prototype, this, 5, ""); },
  get length() { return this.elements.length; },
  submit() { send(this, null); },
  requestSubmit(by = null) {
    if (!this.noValidate && !by?.hasAttribute("formnovalidate")) { let first = null; for (const x of this.elements) if (x.checkValidity && !x.checkValidity()) first ??= x; if (first) { $.focus(first, true); $.bubble(first, first.validationMessage); return; } }
    if (fire(this, events.SubmitEvent, "submit", { bubbles: true, cancelable: true, submitter: by })) send(this, by);
  },
  reset() { if (!simple(this, "reset", { bubbles: true, cancelable: true })) return; for (const x of this.elements) { if ($.tag(x) === "output") x.textContent = x.defaultValue; else $.reset(x); } },
  checkValidity() { let ok = true; for (const x of this.elements) if (x.checkValidity && !x.checkValidity()) ok = false; return ok; },
  reportValidity() { for (const x of this.elements) if (x.reportValidity && !x.reportValidity()) return false; return true; },
  *[Symbol.iterator]() { yield* this.elements; },
}); plain(Form, "name target enctype autocomplete acceptCharset:accept-charset"); yesno(Form, "noValidate"); address(Form, "action"); Object.defineProperty(Form.prototype, "method", { get() { const m = (this.getAttribute("method") ?? "get").toLowerCase(); return m === "post" || m === "dialog" ? m : "get"; }, set(v) { this.setAttribute("method", v); }, configurable: true });
const send = (f, by) => {
  const how = (by?.getAttribute("formmethod") ?? f.method).toLowerCase();
  if (how === "dialog") { f.closest("dialog")?.close(by?.value ?? ""); return; }
  const url = by?.getAttribute("formaction") ?? f.getAttribute("action") ?? "";
  const q = new URLSearchParams(new FormData(f, by));
  if ($.noForms()) return $.say(4, "The sandbox of this page allows it to send no forms.");
  const to = $.join(url || $.url()) ?? "", name = by?.getAttribute("formtarget") ?? f.getAttribute("target");
  if (how === "post") aim(name, to, q.toString()); else aim(name, noHash(to).split("?")[0] + "?" + q);
};
const Dialog = el("HTMLDialogElement", "dialog", {
  get returnValue() { return this[M] ?? ""; }, set returnValue(v) { def(this, { [M]: str(v) }); },
  show() { this.open = true; $.modal(this, false); auto(this); },
  showModal() { if (this.open) { if ($.isModal(this)) return; throw new DOMException("Failed to execute 'showModal' on 'HTMLDialogElement': The element already has an 'open' attribute, and therefore cannot be opened modally.", "InvalidStateError"); } def(this, { back: document.activeElement }); this.open = true; $.modal(this, true); auto(this); },
  close(v) { if (!this.open) return; this.open = false; $.modal(this, false); if (v !== undefined) this.returnValue = v; this.back?.focus?.(); setTimeout(() => simple(this, "close"), 0); },
}); yesno(Dialog, "open");
const auto = (d) => { const n = d.querySelector("[autofocus]") ?? [...d.querySelectorAll("button,input,select,textarea,a[href],[tabindex]")].find((x) => !x.disabled && x.checkVisibility()); $.focus(n ?? d, false); };
const Details = el("HTMLDetailsElement", "details"); Object.defineProperty(Details.prototype, "open", { get() { return this.hasAttribute("open"); }, set(v) { if (!!v === this.open) return; if (v && this.name) for (const d of document.querySelectorAll("details[open]")) if (d !== this && d.name === this.name) d.open = false; this.toggleAttribute("open", !!v); setTimeout(() => fire(this, events.ToggleEvent, "toggle", { oldState: v ? "closed" : "open", newState: v ? "open" : "closed" }), 0); }, configurable: true }); plain(Details, "name");
def(HTMLTemplateElement_(), {});
function HTMLTemplateElement_() { return el("HTMLTemplateElement", "template", { get content() { return $.content(this); } }).prototype; }
const rowsIn = (n) => [...n.children].filter((x) => $.tag(x) === "tr");
const newRow = (n, i) => { const r = $.element("tr", 0), l = rowsIn(n); n.insertBefore(r, i < 0 || i >= l.length ? null : l[i]); return r; };
el("HTMLTableSectionElement", "tbody thead tfoot", { get rows() { return $.fixed(HTMLCollection.prototype, rowsIn(this)); }, insertRow(i = -1) { return newRow(this, i); }, deleteRow(i) { rowsIn(this).at(i)?.remove(); } });
el("HTMLTableRowElement", "tr", { get cells() { return $.fixed(HTMLCollection.prototype, [...this.children].filter((x) => /^t[dh]$/.test($.tag(x)))); }, insertCell(i = -1) { const c = $.element("td", 0), l = this.cells; this.insertBefore(c, i < 0 || i >= l.length ? null : l[i]); return c; }, deleteCell(i) { [...this.cells].at(i)?.remove(); }, get rowIndex() { const t = this.closest("table"); return t ? [...t.rows].indexOf(this) : -1; }, get sectionRowIndex() { return this.parentNode ? rowsIn(this.parentNode).indexOf(this) : -1; } });
whole(el("HTMLTableCellElement", "td th", { get cellIndex() { return this.parentNode ? [...this.parentNode.children].indexOf(this) : -1; } }), "colSpan:1 rowSpan:1");
const part = (t) => ({ get() { return [...this.children].find((x) => $.tag(x) === t) ?? null; }, configurable: true });
el("HTMLTableElement", "table", {
  get tBodies() { return $.fixed(HTMLCollection.prototype, [...this.children].filter((x) => $.tag(x) === "tbody")); },
  get rows() { const l = [...this.children], of = (t) => l.filter((x) => $.tag(x) === t).flatMap(rowsIn); return $.fixed(HTMLCollection.prototype, [...of("thead"), ...l.flatMap((x) => ($.tag(x) === "tr" ? [x] : $.tag(x) === "tbody" ? rowsIn(x) : [])), ...of("tfoot")]); },
  insertRow(i = -1) { const b = this.tBodies; if (i < 0 || i >= this.rows.length) return newRow(b[b.length - 1] ?? this.appendChild($.element("tbody", 0)), -1); const r = $.element("tr", 0), at = this.rows[i]; at.parentNode.insertBefore(r, at); return r; },
  deleteRow(i) { [...this.rows].at(i)?.remove(); },
  createTHead() { return this.tHead ?? this.insertBefore($.element("thead", 0), this.firstChild); }, createTFoot() { return this.tFoot ?? this.appendChild($.element("tfoot", 0)); }, createTBody() { return this.appendChild($.element("tbody", 0)); }, createCaption() { return this.caption ?? this.insertBefore($.element("caption", 0), this.firstChild); },
});
Object.defineProperties(HTMLTableElement.prototype, { tHead: part("thead"), tFoot: part("tfoot"), caption: part("caption") });

class SVGElement extends Element {
  get style() { return $.style(this); } set style(v) { this.setAttribute("style", v); }
  get dataset() { return $.dataset(this); }
  get ownerSVGElement() { return this.parentNode?.closest?.("svg") ?? null; }
  get tabIndex() { return parseInt(this.getAttribute("tabindex") ?? -1); } focus() { $.focus(this, true); } blur() { $.focus(null, false); }
  get className() { const n = this; return { get baseVal() { return n.getAttribute("class") ?? ""; }, set baseVal(v) { n.setAttribute("class", v); }, get animVal() { return this.baseVal; }, toString() { return this.baseVal; } }; }
  set className(v) { this.setAttribute("class", v); }
}
class SVGGraphicsElement extends SVGElement {
  getBBox() { return new DOMRect(...$.bbox(this)); }
  getCTM() { return new DOMMatrix($.ctm(this)); } getScreenCTM() { return this.getCTM(); }
}
class SVGGeometryElement extends SVGGraphicsElement {
  getTotalLength() { return $.pathLen(this, -1)[0]; }
  getPointAtLength(d) { const p = $.pathLen(this, Math.max(0, +d)); return new DOMPoint(p[1], p[2]); }
}
class SVGSVGElement extends SVGGraphicsElement { createSVGPoint() { return new DOMPoint(); } createSVGRect() { return new DOMRect(); } get viewBox() { const b = (this.getAttribute("viewBox") ?? "0 0 0 0").split(/[\s,]+/).map(Number); return { baseVal: new DOMRect(...b) }; } }
const len = (C, l) => { for (const k of l.split(" ")) Object.defineProperty(C.prototype, k, { get() { const n = this; return { get baseVal() { return { get value() { return parseFloat(n.getAttribute(k)) || 0; }, set value(v) { n.setAttribute(k, v); } }; } }; }, configurable: true }); };
const svgs = { svg: SVGSVGElement };
for (const [t, n, a] of [["path", "SVGPathElement"], ["rect", "SVGRectElement", "x y width height rx ry"], ["circle", "SVGCircleElement", "cx cy r"], ["ellipse", "SVGEllipseElement", "cx cy rx ry"], ["line", "SVGLineElement", "x1 y1 x2 y2"], ["polyline", "SVGPolylineElement"], ["polygon", "SVGPolygonElement"]]) { const C = { [n]: class extends SVGGeometryElement {} }[n]; if (a) len(C, a); svgs[t] = C; show({ [n]: C }); }
for (const [t, n] of [["g", "SVGGElement"], ["text", "SVGTextElement"], ["tspan", "SVGTSpanElement"], ["use", "SVGUseElement"], ["image", "SVGImageElement"], ["defs", "SVGDefsElement"], ["a", "SVGAElement"]]) { const C = { [n]: class extends SVGGraphicsElement {} }[n]; svgs[t] = C; show({ [n]: C }); }
len(SVGSVGElement, "x y width height");
def(SVGGraphicsElement.prototype, { getComputedTextLength() { return $.bbox(this)[2]; } });
class MathMLElement extends Element { get style() { return $.style(this); } }

// ── on… ──
const on = "abort animationcancel animationend animationiteration animationstart auxclick beforeinput blur cancel canplay canplaythrough change click close contextmenu copy cut dblclick drag dragend dragenter dragleave dragover dragstart drop durationchange emptied ended error focus formdata input invalid keydown keypress keyup load loadeddata loadedmetadata loadstart mousedown mouseenter mouseleave mousemove mouseout mouseover mouseup paste pause play playing pointercancel pointerdown pointerenter pointerleave pointermove pointerout pointerover pointerup progress ratechange reset resize scroll scrollend seeked seeking select selectionchange stalled submit suspend timeupdate toggle touchcancel touchend touchmove touchstart transitionend transitionrun transitionstart volumechange waiting wheel".split(" ");
const handlers = (o, l) => { for (const t of l) Object.defineProperty(o, "on" + t, { get() { return handler(this ?? window, t); }, set(f) { setHandler(this ?? window, t, f); }, configurable: true, enumerable: true }); };
handlers(Element.prototype, on);
handlers(ShadowRoot.prototype, on);

// ── Styles ──
class CSSStyleDeclaration {
  get length() { return $.styleNames(this).length; }
  item(i) { return $.styleNames(this)[i] ?? ""; }
  *[Symbol.iterator]() { yield* $.styleNames(this); }
  get parentRule() { return null; }
  get [Symbol.toStringTag]() { return "CSSStyleDeclaration"; }
}
const sheetText = (n) => $.tag(n) === "style" ? n.textContent : "";
class CSSRule { constructor(t, s) { this.cssText = t; this.parentStyleSheet = s; const i = t.indexOf("{"); this.selectorText = t.slice(0, i).trim(); this.type = t[0] === "@" ? 7 : 1; } get style() { const d = $.element("div", 0); d.setAttribute("style", this.cssText.slice(this.cssText.indexOf("{") + 1, this.cssText.lastIndexOf("}"))); return $.style(d); } }
class CSSStyleSheet {
  #n; #t = "";
  constructor(n) { this.#n = n instanceof Node ? n : null; def(this, { on_: new Set() }); }
  get ownerNode() { return this.#n; } get href() { return this.#n?.getAttribute("href") ?? null; }
  get cssRules() { return $.rules(this.#n ? sheetText(this.#n) : this.#t).map((t) => new CSSRule(t, this)); } get rules() { return this.cssRules; }
  #put(l) { const t = l.join("\n"); if (this.#n) this.#n.textContent = t; else { this.#t = t; if (adopted.includes(this)) adopt(); for (const r of this.on_) if (worn.get(r).includes(this)) wear(r); } }
  insertRule(r, i = 0) { const l = this.cssRules.map((x) => x.cssText); l.splice(i, 0, str(r)); this.#put(l); return i; }
  deleteRule(i) { const l = this.cssRules.map((x) => x.cssText); l.splice(i, 1); this.#put(l); }
  addRule(s, b) { this.insertRule(`${s}{${b}}`, this.cssRules.length); return -1; }
  replaceSync(t) { this.#put([str(t)]); } replace(t) { this.replaceSync(t); return Promise.resolve(this); }
  get text_() { return this.#t; }
}
const sheets = new WeakMap(), sheetOf = (n) => { if (!n.isConnected) return null; if (!sheets.has(n)) sheets.set(n, new CSSStyleSheet(n)); return sheets.get(n); };
let adopted = [], adoptNode = null;
const adopt = () => { if (!adoptNode) { adoptNode = $.element("style", 0); document.head.appendChild(adoptNode); } adoptNode.textContent = adopted.map((s) => s.text_).join("\n"); };
const CSS = { escape: (s) => str(s).replace(/^(-?)(\d)/, (_, a, d) => `${a}\\3${d} `).replace(/^-$/, "\\-").replace(/[^\w\-\u0080-\uffff\\ ]/g, "\\$&"), supports: (p, v) => $.supports(v === undefined ? str(p) : `(${p}: ${v})`), px: (v) => `${v}px`, percent: (v) => `${v}%` };
class MediaQueryList extends EventTarget {
  #q; #was;
  constructor(q) { super(); this.#q = q; this.#was = this.matches; }
  get media() { return this.#q; } get matches() { return $.query(this.#q); }
  addListener(f) { this.addEventListener("change", f); } removeListener(f) { this.removeEventListener("change", f); }
  again() { const m = this.matches; if (m !== this.#was) { this.#was = m; fire(this, events.MediaQueryListEvent, "change", { media: this.#q, matches: m }); } }
}
handlers(MediaQueryList.prototype, ["change"]);
const queries = [];

// ── element.animate ──
const kebab = (k) => k === "cssFloat" ? "float" : k.replace(/[A-Z]/g, (c) => "-" + c.toLowerCase());
let moves = 0;
class Animation extends EventTarget {
  #el; #css; #was; #t0 = performance.now(); #left; #timer = 0; #ok;
  constructor(node, frames, o) {
    super();
    const t = typeof o === "number" ? { duration: o } : o ?? {};
    if (!Array.isArray(frames)) { const l = []; for (const k in frames) [].concat(frames[k]).forEach((v, i, a) => { (l[i] ??= { offset: a.length > 1 ? i / (a.length - 1) : 1 })[k] = v; }); frames = l; }
    const name = `-animate-${++moves}`, n = frames.length;
    this.#css = $.element("style", 0);
    this.#css.textContent = `@keyframes ${name}{${frames.map((f, i) => `${(f.offset ?? (n > 1 ? i / (n - 1) : 1)) * 100}%{${Object.entries(f).filter(([k]) => !/^(offset|easing|composite)$/.test(k)).map(([k, v]) => `${kebab(k)}:${v}`).join(";")}${f.easing ? `;animation-timing-function:${f.easing}` : ""}}`).join("")}}`;
    document.head.appendChild(this.#css);
    this.#el = node; this.#was = node.style.animation;
    const dur = +t.duration || 0, times = t.iterations ?? 1;
    node.style.animation = `${this.#was ? this.#was + "," : ""}${name} ${dur}ms ${t.easing ?? "linear"} ${t.delay ?? 0}ms ${times === Infinity ? "infinite" : times} ${t.direction ?? "normal"} ${t.fill === "auto" || !t.fill ? "none" : t.fill}`;
    this.id = t.id ?? ""; this.playState = "running"; this.effect = { target: node, getTiming: () => t };
    this.#left = times === Infinity ? Infinity : dur * times + (t.delay ?? 0);
    this.finished = new Promise((ok) => { this.#ok = ok; });
    this.keep = t.fill === "forwards" || t.fill === "both";
    this.#wait();
  }
  get currentTime() { return performance.now() - this.#t0; } set currentTime(v) { this.#t0 = performance.now() - v; }
  #wait() { if (this.#left < Infinity) this.#timer = setTimeout(() => this.finish(), this.#left); }
  #end() { clearTimeout(this.#timer); if (!this.keep) { this.#el.style.animation = this.#was; this.#css.remove(); } }
  finish() { if (this.playState === "finished") return; this.playState = "finished"; this.#end(); simple(this, "finish"); this.#ok(this); }
  cancel() { this.keep = false; this.playState = "idle"; this.#end(); simple(this, "cancel"); }
  pause() { clearTimeout(this.#timer); this.#left -= this.currentTime; this.playState = "paused"; this.#el.style.animationPlayState = "paused"; }
  play() { if (this.playState !== "paused") return; this.playState = "running"; this.#t0 = performance.now(); this.#el.style.animationPlayState = "running"; this.#wait(); }
  reverse() { missing("Animation.reverse"); } commitStyles() {} persist() {}
}
handlers(Animation.prototype, ["finish", "cancel"]);

// ── The document ──
// The app has the jar; this is what scripts may see of it.
const cookies = new Map();
const readCookies = (s) => { cookies.clear(); for (const p of s.split(";")) { const t = p.trim(), i = t.indexOf("="); if (t) cookies.set(i < 0 ? "" : t.slice(0, i), t.slice(i + 1)); } };
readCookies($.cookies());
class Document extends Node {
  constructor() { return new DOMParser().parseFromString("", "text/html"); }
  get documentElement() { return this.firstElementChild; } get scrollingElement() { return this.documentElement; }
  get firstElementChild() { let n = this.firstChild; while (n && n.nodeType !== 1) n = n.nextSibling; return n; } get childElementCount() { return this.documentElement ? 1 : 0; }
  get head() { return $.first(this, "head"); } get body() { return $.first(this, "body"); }
  set body(b) { const o = this.body; o ? o.replaceWith(b) : this.documentElement.appendChild(b); }
  get title() { return $.first(this, "title")?.textContent.trim().replace(/\s+/g, " ") ?? ""; }
  set title(v) { const t = $.first(this, "title") ?? this.head?.appendChild($.element("title", 0)); if (t) t.textContent = v; }
  getElementById(id) { return $.byId(this, str(id)); }
  getElementsByName(n) { return this.querySelectorAll(`[name="${CSS.escape(n)}"]`); }
  createElement(t, o) { t = str(t).toLowerCase(); if (!/^[a-z_:][^\s>\/]*$/i.test(t)) throw new DOMException(`Failed to execute 'createElement' on 'Document': The tag name provided ('${t}') is not a valid name.`, "InvalidCharacterError"); const C = made.get(o?.is ?? t); return C ? new C() : $.element(t, 0); }
  createElementNS(ns, t) { return $.element(str(t), /svg/.test(ns) ? 1 : /Math/.test(ns) ? 2 : 0); }
  createTextNode(s) { return $.text(str(s)); } createComment(s) { return $.comment(str(s)); } createDocumentFragment() { return $.fragment(); }
  createEvent(k) { return new ({ customevent: CustomEvent, mouseevents: MouseEvent, mouseevent: MouseEvent, uievent: UIEvent, keyboardevent: KeyboardEvent }[str(k).toLowerCase()] ?? Event)(""); }
  createRange() { return new Range(); }
  createAttribute(k) { return new Attr(null, str(k).toLowerCase()); } createAttributeNS(_, k) { return new Attr(null, str(k)); } getElementsByTagNameNS(_, t) { return this.getElementsByTagName(t); }
  createTreeWalker(r, w = 0xffffffff, f = null) { return new TreeWalker(r, w, f); } createNodeIterator(r, w, f) { return new TreeWalker(r, w, f, true); }
  importNode(n, d) { return n.cloneNode(d); } adoptNode(n) { n.remove?.(); return n; }
  get activeElement() { const n = $.focused(); return n ? seenFrom(n, this) : this.body; } hasFocus() { return $.hasFocus(); }
  get readyState() { return ["loading", "interactive", "complete"][$.ready()]; }
  get compatMode() { return $.quirks() ? "BackCompat" : "CSS1Compat"; } get characterSet() { return "UTF-8"; } get charset() { return "UTF-8"; } get contentType() { return "text/html"; }
  get URL() { return $.url(); } get documentURI() { return $.url(); } get referrer() { return ""; } get domain() { return location.hostname; }
  get location() { return location; } set location(v) { location.href = v; }
  get defaultView() { return this === document ? window : null; } get doctype() { const n = this.firstChild; return n?.nodeType === 10 ? n : null; } get implementation() { return implementation; }
  get hidden() { return false; } get visibilityState() { return "visible"; } get fullscreenElement() { return null; } get fullscreenEnabled() { return false; } get pointerLockElement() { return null; }
  get cookie() { return [...cookies].map(([k, v]) => (k ? `${k}=${v}` : v)).join("; "); }
  set cookie(s) { s = str(s); if (/;\s*httponly\s*(;|$)/i.test(s)) return; $.cookie(s); const [p, ...o] = s.split(";"), i = p.indexOf("="), k = i < 0 ? "" : p.slice(0, i).trim(), v = p.slice(i + 1).trim(); const gone = o.some((x) => { const [a, b] = x.split("="); return /^\s*max-age$/i.test(a) ? +b <= 0 : /^\s*expires$/i.test(a) && Date.parse(b) <= Date.now(); }); gone ? cookies.delete(k) : cookies.set(k, v); }
  get forms() { return $.list(HTMLCollection.prototype, this, 2, "form"); } get images() { return $.list(HTMLCollection.prototype, this, 2, "img"); } get scripts() { return $.list(HTMLCollection.prototype, this, 2, "script"); }
  get links() { return $.fixed(HTMLCollection.prototype, $.all(this, "a[href],area[href]")); } get all() { return $.list(HTMLCollection.prototype, this, 2, "*"); }
  get currentScript() { return $.script(); }
  get styleSheets() { const l = $.all(this, "style,link[rel~=stylesheet]").map(sheetOf); l.item = (i) => l[i] ?? null; return l; }
  get adoptedStyleSheets() { return adopted; } set adoptedStyleSheets(l) { adopted = [...l]; adopt(); }
  get fonts() { return fonts; } get timeline() { return { currentTime: performance.now() }; } get designMode() { return "off"; }
  write(...l) { $.write(l.join("")); } writeln(...l) { $.write(l.join("") + "\n"); } open() { $.clear(); return this; } close() {}
  elementFromPoint(x, y) { const n = $.at(+x, +y); return n && seenFrom(n, this); } elementsFromPoint(x, y) { const l = []; for (let n = this.elementFromPoint(x, y); n instanceof Element; n = n.parentNode) l.push(n); return l; }
  caretRangeFromPoint() { return null; }
  getSelection() { return selection; } execCommand(c, _, v) { return $.command(str(c).toLowerCase(), v === undefined ? "" : str(v)); } queryCommandSupported() { return true; } queryCommandState() { return false; }
  exitFullscreen() { return Promise.resolve(); } exitPointerLock() {} getAnimations() { return []; }
  startViewTransition(f) { const done = Promise.resolve(f?.()); return { ready: done, finished: done, updateCallbackDone: done, skipTransition() {} }; }
}
class HTMLDocument extends Document {}
def(Document.prototype, parental);
def(Document.prototype, { getElementsByTagName: Element.prototype.getElementsByTagName, getElementsByClassName: Element.prototype.getElementsByClassName });
handlers(Document.prototype, [...on, "readystatechange", "visibilitychange", "fullscreenchange"]);
class DOMParser {
  parseFromString(s, type) {
    const d = $.document();
    Object.setPrototypeOf(d, HTMLDocument.prototype);
    if (/xml/.test(type)) { const f = $.parse($.element("svg", 1), str(s).replace(/^\s*<\?[^>]*\?>/, "").replace(/<!DOCTYPE[^>]*>/i, "")); d.replaceChildren(f); } else $.whole(d, str(s));
    return d;
  }
}
class XMLSerializer { serializeToString(n) { return n instanceof Document ? n.documentElement.outerHTML : n.outerHTML ?? n.nodeValue; } }
class TreeWalker {
  #it; #end = false;
  constructor(root, whatToShow, filter, it) { this.root = root; this.whatToShow = whatToShow; this.filter = filter; this.currentNode = root; this.#it = it; }
  #ok(n) { if (!((this.whatToShow >>> (n.nodeType - 1)) & 1)) return 3; const f = this.filter; return f ? (typeof f === "function" ? f(n) : f.acceptNode(n)) : 1; }
  nextNode() {
    let n = this.currentNode, skip = false;
    if (this.#it && !this.#end) { this.#end = true; if (this.#ok(n) === 1) return n; }
    for (;;) {
      if (!skip && n.firstChild) n = n.firstChild; else { while (n !== this.root && !n.nextSibling) n = n.parentNode; if (n === this.root) return null; n = n.nextSibling; }
      const r = this.#ok(n);
      if (r === 1) return (this.currentNode = n);
      skip = r === 2;
    }
  }
  previousNode() { let n = this.currentNode; while (n !== this.root) { if (n.previousSibling) { n = n.previousSibling; while (n.lastChild) n = n.lastChild; } else n = n.parentNode; if (this.#ok(n) === 1) return (this.currentNode = n); } return null; }
  parentNode() { let n = this.currentNode; while (n && n !== this.root) { n = n.parentNode; if (n && this.#ok(n) === 1) return (this.currentNode = n); } return null; }
  #child(a, b) { for (let n = this.currentNode[a]; n; n = n[b]) if (this.#ok(n) === 1) return (this.currentNode = n); return null; }
  firstChild() { return this.#child("firstChild", "nextSibling"); } lastChild() { return this.#child("lastChild", "previousSibling"); } nextSibling() { return this.#child("nextSibling", "nextSibling"); } previousSibling() { return this.#child("previousSibling", "previousSibling"); }
}
const NodeFilter = { FILTER_ACCEPT: 1, FILTER_REJECT: 2, FILTER_SKIP: 3, SHOW_ALL: 0xffffffff, SHOW_ELEMENT: 1, SHOW_TEXT: 4, SHOW_COMMENT: 128 };

// ── Ranges and the marked text ──
const sizeOf = (n) => n.nodeType === 3 || n.nodeType === 8 ? n.length : n.childNodes.length;
const indexOf = (n) => { let i = 0; while ((n = n.previousSibling)) i++; return i; };
const cmp = (a, ao, b, bo) => {
  if (a === b) return Math.sign(ao - bo);
  if (a.contains(b)) { let c = b; while (c.parentNode !== a) c = c.parentNode; return indexOf(c) < ao ? 1 : -1; }
  if (b.contains(a)) return -cmp(b, bo, a, ao);
  return $.order(a, b);
};
class Range {
  constructor() { this.startContainer = this.endContainer = document; this.startOffset = this.endOffset = 0; }
  get collapsed() { return this.startContainer === this.endContainer && this.startOffset === this.endOffset; }
  get commonAncestorContainer() { let n = this.startContainer; while (!n.contains(this.endContainer)) n = n.parentNode; return n; }
  setStart(n, i) { this.startContainer = n; this.startOffset = i; if (cmp(n, i, this.endContainer, this.endOffset) > 0) this.collapse(true); }
  setEnd(n, i) { this.endContainer = n; this.endOffset = i; if (cmp(this.startContainer, this.startOffset, n, i) > 0) this.collapse(false); }
  setStartBefore(n) { this.setStart(n.parentNode, indexOf(n)); } setStartAfter(n) { this.setStart(n.parentNode, indexOf(n) + 1); }
  setEndBefore(n) { this.setEnd(n.parentNode, indexOf(n)); } setEndAfter(n) { this.setEnd(n.parentNode, indexOf(n) + 1); }
  collapse(s) { if (s) { this.endContainer = this.startContainer; this.endOffset = this.startOffset; } else { this.startContainer = this.endContainer; this.startOffset = this.endOffset; } }
  selectNode(n) { this.startContainer = this.endContainer = n.parentNode; this.startOffset = indexOf(n); this.endOffset = this.startOffset + 1; }
  selectNodeContents(n) { this.startContainer = this.endContainer = n; this.startOffset = 0; this.endOffset = sizeOf(n); }
  cloneRange() { return Object.assign(new Range(), { startContainer: this.startContainer, startOffset: this.startOffset, endContainer: this.endContainer, endOffset: this.endOffset }); }
  compareBoundaryPoints(h, r) { const [a, ao] = h === 0 || h === 3 ? [this.startContainer, this.startOffset] : [this.endContainer, this.endOffset], [b, bo] = h === 0 || h === 1 ? [r.startContainer, r.startOffset] : [r.endContainer, r.endOffset]; return cmp(a, ao, b, bo); }
  #take(cut, copy) {
    const f = $.fragment(), { startContainer: a, startOffset: ao, endContainer: z, endOffset: zo } = this;
    const go = (n, into) => {
      for (const c of [...n.childNodes]) {
        const from = cmp(c.nodeType === 3 ? c : n, c.nodeType === 3 ? 0 : indexOf(c), a, ao), i = indexOf(c);
        if (c.nodeType === 3) {
          const s = c === a ? ao : from < 0 && cmp(c, c.length, a, ao) <= 0 ? c.length : 0, e = c === z ? zo : cmp(c, 0, z, zo) >= 0 ? 0 : c.length;
          if (s < e) { if (copy) into.appendChild($.text(c.data.slice(s, e))); if (cut) c.data = c.data.slice(0, s) + c.data.slice(e); }
        } else if (from >= 0 && cmp(n, i + 1, z, zo) <= 0) { if (copy) into.appendChild(cut ? c : c.cloneNode(true)); else if (cut) c.remove(); }
        else if (cmp(n, i + 1, a, ao) > 0 && cmp(n, i, z, zo) < 0) { const k = c.cloneNode(false); go(c, k); if (copy) into.appendChild(k); }
      }
    };
    const top = this.commonAncestorContainer;
    if (top.nodeType === 3) { if (copy) f.appendChild($.text(top.data.slice(ao, zo))); if (cut) top.data = top.data.slice(0, ao) + top.data.slice(zo); } else go(top, f);
    if (cut) this.collapse(true);
    return f;
  }
  cloneContents() { return this.#take(false, true); } extractContents() { return this.#take(true, true); } deleteContents() { this.#take(true, false); }
  insertNode(n) { const { startContainer: c, startOffset: o } = this; if (c.nodeType === 3) { const r = o < c.length ? c.splitText(o) : c.nextSibling; c.parentNode.insertBefore(n, r); } else c.insertBefore(n, c.childNodes[o] ?? null); }
  surroundContents(n) { n.appendChild(this.extractContents()); this.insertNode(n); this.selectNode(n); }
  createContextualFragment(s) { const c = this.startContainer; return $.parse(c instanceof Element ? c : document.body, str(s)); }
  getBoundingClientRect() { const r = $.rangeRects(this.startContainer, this.startOffset, this.endContainer, this.endOffset); let a = 1e9, b = 1e9, c = -1e9, d = -1e9; for (let i = 0; i < r.length; i += 4) { a = Math.min(a, r[i]); b = Math.min(b, r[i + 1]); c = Math.max(c, r[i] + r[i + 2]); d = Math.max(d, r[i + 1] + r[i + 3]); } return r.length ? new DOMRect(a, b, c - a, d - b) : new DOMRect(); }
  getClientRects() { const r = $.rangeRects(this.startContainer, this.startOffset, this.endContainer, this.endOffset), l = []; for (let i = 0; i < r.length; i += 4) l.push(new DOMRect(r[i], r[i + 1], r[i + 2], r[i + 3])); return l; }
  toString() { return this.cloneContents().textContent; } detach() {}
}
class Selection {
  get anchorNode() { return $.selected2(0); } get anchorOffset() { return $.selected2(1) ?? 0; } get focusNode() { return $.selected2(2); } get focusOffset() { return $.selected2(3) ?? 0; }
  get isCollapsed() { return this.anchorNode === this.focusNode && this.anchorOffset === this.focusOffset; }
  get rangeCount() { return this.anchorNode ? 1 : 0; } get type() { return !this.rangeCount ? "None" : this.isCollapsed ? "Caret" : "Range"; }
  getRangeAt() { const r = new Range(); const { anchorNode: a, anchorOffset: ao, focusNode: f, focusOffset: fo } = this; if (!a) throw new DOMException("0 is not a valid index.", "IndexSizeError"); const back = cmp(a, ao, f, fo) > 0; Object.assign(r, back ? { startContainer: f, startOffset: fo, endContainer: a, endOffset: ao } : { startContainer: a, startOffset: ao, endContainer: f, endOffset: fo }); return r; }
  addRange(r) { $.setSelected(r.startContainer, r.startOffset, r.endContainer, r.endOffset); } removeAllRanges() { $.setSelected(null, 0, null, 0); } empty() { this.removeAllRanges(); } removeRange() { this.removeAllRanges(); }
  collapse(n, o = 0) { $.setSelected(n, o, n, o); } collapseToEnd() { const r = this.getRangeAt(); this.collapse(r.endContainer, r.endOffset); } collapseToStart() { const r = this.getRangeAt(); this.collapse(r.startContainer, r.startOffset); }
  extend(n, o = 0) { $.setSelected(this.anchorNode, this.anchorOffset, n, o); } setBaseAndExtent(a, ao, f, fo) { $.setSelected(a, ao, f, fo); }
  selectAllChildren(n) { $.setSelected(n, 0, n, sizeOf(n)); } containsNode(n) { return this.rangeCount > 0 && this.getRangeAt().cloneContents().textContent.includes(n.textContent); }
  deleteFromDocument() { this.getRangeAt().deleteContents(); } toString() { return $.selectedText(); }
}
const selection = new Selection();

// ── Watchers ──
const watchers = new Set();
let queued = false;
const implementation = {
  createHTMLDocument(t) {
    const d = new DOMParser().parseFromString("<!DOCTYPE html><html><head></head><body></body></html>", "text/html");
    if (t !== undefined) { const e = $.element("title", 0); e.textContent = str(t); d.head.appendChild(e); }
    return d;
  },
  hasFeature() { return true; },
};
class MutationObserver {
  #f; #on = new Map(); #q = [];
  constructor(f) { this.#f = f; }
  observe(n, o = {}) { if (o.attributes === undefined && (o.attributeFilter || o.attributeOldValue)) o = { ...o, attributes: true }; if (o.characterData === undefined && o.characterDataOldValue) o = { ...o, characterData: true }; this.#on.set(n, o); watchers.add(this); $.watch(true); }
  disconnect() { this.#on.clear(); this.#q = []; watchers.delete(this); $.watch(watchers.size > 0); }
  takeRecords() { const q = this.#q; this.#q = []; return q; }
  note(type, target, more) {
    for (let n = target; n; n = n.parentNode) {
      const o = this.#on.get(n);
      if (!o || (n !== target && !o.subtree) || !o[type]) continue;
      if (type === "attributes" && o.attributeFilter && !o.attributeFilter.includes(more.attributeName)) continue;
      const r = { type, target, addedNodes: [], removedNodes: [], previousSibling: null, nextSibling: null, attributeName: null, oldValue: null, ...more };
      if (!(type === "attributes" ? o.attributeOldValue : o.characterDataOldValue)) r.oldValue = null;
      this.#q.push(r);
      if (!queued) { queued = true; queueMicrotask(() => { queued = false; for (const w of [...watchers]) w.tell(); }); }
      return;
    }
  }
  tell() { const q = this.takeRecords(); if (q.length) try { this.#f(q, this); } catch (e) { report(e); } }
}
const sized = new Set(), seen = new Set();
class ResizeObserver {
  #f; #on = new Map();
  constructor(f) { this.#f = f; }
  observe(n) { this.#on.set(n, null); sized.add(this); $.frame(); } unobserve(n) { this.#on.delete(n); } disconnect() { this.#on.clear(); sized.delete(this); }
  look() {
    const l = [];
    for (const [n, was] of this.#on) {
      const w = $.geo(n, 12), h = $.geo(n, 13);
      if (was && was[0] === w && was[1] === h) continue;
      this.#on.set(n, [w, h]);
      const b = $.rect(n);
      l.push({ target: n, contentRect: new DOMRect($.geo(n, 14), $.geo(n, 15), w, h), contentBoxSize: [{ inlineSize: w, blockSize: h }], borderBoxSize: [{ inlineSize: b[2], blockSize: b[3] }], devicePixelContentBoxSize: [{ inlineSize: w * devicePixelRatio, blockSize: h * devicePixelRatio }] });
    }
    if (l.length) try { this.#f(l, this); } catch (e) { report(e); }
    return l.length > 0;
  }
}
class IntersectionObserver {
  #f; #on = new Map(); #q = [];
  constructor(f, o = {}) { this.#f = f; this.root = o.root ?? null; this.rootMargin = o.rootMargin ?? "0px"; this.thresholds = [].concat(o.threshold ?? 0).sort((a, b) => a - b); }
  observe(n) { if (!this.#on.has(n)) this.#on.set(n, -1); seen.add(this); $.frame(); } unobserve(n) { this.#on.delete(n); } disconnect() { this.#on.clear(); seen.delete(this); } takeRecords() { return []; }
  look() {
    const m = this.rootMargin.split(/\s+/), R = this.root && this.root !== document ? this.root.getBoundingClientRect() : new DOMRect(0, 0, innerWidth, innerHeight);
    const px = (s, of) => (s.endsWith("%") ? parseFloat(s) * of / 100 : parseFloat(s)) || 0;
    const [t, r = t, b = t, l = r] = m, top = R.top - px(t, R.height), bottom = R.bottom + px(b, R.height), left = R.left - px(l, R.width), right = R.right + px(r, R.width), out = [];
    for (const [n, was] of this.#on) {
      const q = n.getBoundingClientRect(), x0 = Math.max(q.left, left), x1 = Math.min(q.right, right), y0 = Math.max(q.top, top), y1 = Math.min(q.bottom, bottom);
      const hit = x1 >= x0 && y1 >= y0 && $.rects(n).length > 0, area = q.width * q.height, ratio = hit ? (area > 0 ? ((x1 - x0) * (y1 - y0)) / area : 1) : 0;
      const now = hit ? 1 + this.thresholds.filter((k) => ratio >= k).length : 0;
      if (now === was) continue;
      this.#on.set(n, now);
      out.push({ target: n, isIntersecting: hit && (ratio >= this.thresholds[0] || (ratio > 0 && this.thresholds[0] === 0)), intersectionRatio: ratio, boundingClientRect: q, intersectionRect: hit ? new DOMRect(x0, y0, x1 - x0, y1 - y0) : new DOMRect(), rootBounds: new DOMRect(left, top, right - left, bottom - top), time: performance.now() });
    }
    if (out.length) try { this.#f(out, this); } catch (e) { report(e); }
  }
}

// ── Elements of the page's own ──
const made = new Map(), waits = new Map();
const upgrade = (n) => {
  const C = made.get($.tag(n));
  if (!C || n instanceof C) return;
  upgrading.push(n);
  try { new C(); } catch (e) { report(e); }
  for (const k of C.observedAttributes ?? []) if (n.hasAttribute(k)) call(n, "attributeChangedCallback", k, null, n.getAttribute(k));
};
const call = (n, k, ...a) => { if (typeof n[k] === "function") try { n[k](...a); } catch (e) { report(e); } };
const each = (n, f) => { for (const x of [n, ...($.all(n, "*"))]) { if (made.has($.tag(x))) f(x); const r = x instanceof Element && $.shadow(x, false); if (r) each(r, f); } };
const customElements = {
  define(name, C) {
    if (!/^[a-z][^A-Z]*-/.test(name)) throw new DOMException(`"${name}" is not a valid custom element name`, "SyntaxError");
    if (made.has(name)) throw new DOMException(`the name "${name}" has already been used with this registry`, "NotSupportedError");
    made.set(name, C); names.set(C, name); $.custom(true);
    const todo = [];
    each(document, (n) => { if ($.tag(n) === name) todo.push(n); });
    for (const n of todo) { upgrade(n); if (n.isConnected) call(n, "connectedCallback"); }
    waits.get(name)?.(C);
  },
  get(n) { return made.get(n); }, getName(C) { return names.get(C) ?? null; }, upgrade(n) { each(n, upgrade); },
  whenDefined(n) { return made.has(n) ? Promise.resolve(made.get(n)) : new Promise((ok) => waits.set(n, ok)); },
};
/** Told by the engine of every change while somebody watches. */
const stirred = new Set();
const change = (what, n, parent, name, was) => {
  if (made.size) {
    if (what === 0 && n.isConnected) each(n, (x) => { upgrade(x); call(x, "connectedCallback"); });
    if (what === 1 && !n.isConnected && parent?.isConnected) each(n, (x) => call(x, "disconnectedCallback"));
    if (what === 2) { const C = made.get($.tag(n)); if (C?.observedAttributes?.includes(name) && n instanceof C) call(n, "attributeChangedCallback", name, was, n.getAttribute(name)); }
  }
  if (what < 2) {
    const l = parent && $.shadow(parent, false) ? [what ? null : $.slotOf(n)] : [];
    if (what && l.length) l[0] = [...$.all($.shadow(parent, false), "slot")].find((s) => s.name === (n.slot ?? "")) ?? null;
    if (what === 0 && n instanceof Element) for (const s of $.tag(n) === "slot" ? [n] : $.all(n, "slot")) l.push(s);
    for (const s of l) if (s && !stirred.has(s) && (what || s.assignedNodes().length)) { stirred.add(s); queueMicrotask(() => { stirred.delete(s); simple(s, "slotchange", { bubbles: true }); }); }
  }
  for (const w of watchers) {
    if (what === 0) w.note("childList", parent, { addedNodes: [n], previousSibling: n.previousSibling, nextSibling: n.nextSibling });
    else if (what === 1) w.note("childList", parent, { removedNodes: [n] });
    else if (what === 2) w.note("attributes", n, { attributeName: name, oldValue: was });
    else w.note("characterData", n, { oldValue: was });
  }
};

// ── Addresses ──
class URLSearchParams {
  #l = []; #u;
  constructor(q = "", u) {
    this.#u = u;
    if (typeof q === "string") { for (const p of q.replace(/^\?/, "").split("&")) if (p) { const i = p.indexOf("="); this.#l.push([un(i < 0 ? p : p.slice(0, i)), i < 0 ? "" : un(p.slice(i + 1))]); } }
    else if (q && typeof q[Symbol.iterator] === "function") for (const [k, v] of q) this.#l.push([str(k), str(v)]);
    else for (const k in q) this.#l.push([k, str(q[k])]);
  }
  #tell() { this.#u?.(this.toString()); }
  append(k, v) { this.#l.push([str(k), str(v)]); this.#tell(); } delete(k) { this.#l = this.#l.filter((x) => x[0] !== str(k)); this.#tell(); }
  get(k) { return this.#l.find((x) => x[0] === str(k))?.[1] ?? null; } getAll(k) { return this.#l.filter((x) => x[0] === str(k)).map((x) => x[1]); } has(k) { return this.#l.some((x) => x[0] === str(k)); }
  set(k, v) { const i = this.#l.findIndex((x) => x[0] === str(k)); if (i < 0) this.#l.push([str(k), str(v)]); else { this.#l[i][1] = str(v); this.#l = this.#l.filter((x, j) => j <= i || x[0] !== str(k)); } this.#tell(); }
  sort() { this.#l.sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)); this.#tell(); } forEach(f, t) { for (const [k, v] of this.#l) f.call(t, v, k, this); }
  *entries() { for (const x of this.#l) yield [...x]; } *keys() { for (const x of this.#l) yield x[0]; } *values() { for (const x of this.#l) yield x[1]; } [Symbol.iterator]() { return this.entries(); }
  get size() { return this.#l.length; } toString() { return this.#l.map(([k, v]) => `${en(k)}=${en(v)}`).join("&"); } get [Symbol.toStringTag]() { return "URLSearchParams"; }
}
const un = (s) => { s = s.replace(/\+/g, " "); try { return decodeURIComponent(s); } catch { return s; } };
const en = (s) => encodeURIComponent(s).replace(/%20/g, "+").replace(/[!'()~]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
class URL {
  #h; #p; #q = null;
  constructor(u, base) { const h = $.join(str(u), base === undefined ? "" : str(base)); if (h === null || (base === undefined && !/^\s*[a-z][a-z0-9+.\-]*:/i.test(u))) throw new TypeError(`Failed to construct 'URL': Invalid URL`); this.#set(h); }
  #set(h) { this.#h = h; this.#p = $.cut(h); }
  get href() { return this.#h; } set href(v) { this.#set(new URL(v).href); this.#q = null; }
  get searchParams() { return (this.#q ??= new URLSearchParams(this.search, (s) => { const p = this.#p; this.#set($.join(this.#h.split(/[?#]/)[0] + (s ? "?" + s : "") + p.hash)); })); }
  toString() { return this.#h; } toJSON() { return this.#h; }
  static canParse(u, b) { try { new URL(u, b); return true; } catch { return false; } } static parse(u, b) { try { return new URL(u, b); } catch { return null; } }
  static createObjectURL(b) { const u = `blob:${location.origin}/${crypto.randomUUID()}`; blobs.set(u, b); return u; } static revokeObjectURL(u) { setTimeout(() => blobs.delete(u), 10000); }
  static part(u, k) { return u.#p[k]; }
  static swap(u, k, v) {
    const p = { ...u.#p, [k]: v }, dash = u.#h.startsWith(p.protocol + "//") || k === "protocol";
    if (k === "host") { const [a, b = ""] = v.split(":"); p.hostname = a; p.port = b; }
    const lead = (s, c) => (s && !s.startsWith(c) ? c + s : s);
    u.#set($.join(`${p.protocol.replace(/:?$/, ":")}${dash ? "//" : ""}${p.username ? p.username + (p.password ? ":" + p.password : "") + "@" : ""}${p.hostname}${p.port !== "" ? ":" + p.port : ""}${lead(p.pathname, dash ? "/" : "")}${lead(p.search, "?") === "?" ? "" : lead(p.search, "?")}${lead(p.hash, "#") === "#" ? "" : lead(p.hash, "#")}`));
    if (k === "search") u.#q = null;
  }
  get [Symbol.toStringTag]() { return "URL"; }
}
for (const k of ["protocol", "username", "password", "host", "hostname", "port", "pathname", "search", "hash", "origin"]) Object.defineProperty(URL.prototype, k, { get() { return URL.part(this, k); }, set: k === "origin" ? undefined : function (v) { URL.swap(this, k, str(v)); }, configurable: true, enumerable: true });
const swap = Object.getOwnPropertyDescriptors(URL.prototype);
const location = {
  get href() { return $.url(); }, set href(v) { go($.join(str(v)) ?? "", 0); },
  assign(u) { this.href = u; }, replace(u) { this.href = u; }, reload() { $.go($.url(), 4); }, toString() { return $.url(); }, get ancestorOrigins() { return []; },
};
for (const k of ["protocol", "host", "hostname", "port", "pathname", "search", "hash", "origin"]) Object.defineProperty(location, k, { get() { return $.cut($.url())?.[k] ?? ""; }, set(v) { const u = new URL($.url()); u[k] = v; go(u.href, 0); }, enumerable: true });
const entries = [{ url: $.url(), state: null }];
let at = 0;
const jump = (n) => { const to = at + n; if (!n) return $.go($.url(), 4); if (to < 0 || to >= entries.length) return; const from = $.url(); at = to; setTimeout(() => { $.setUrl(entries[to].url); fire(window, events.PopStateEvent, "popstate", { state: entries[to].state }); if (noHash(from) === noHash(entries[to].url) && from !== entries[to].url) fire(window, events.HashChangeEvent, "hashchange", { oldURL: from, newURL: entries[to].url }); }, 0); };
const history = {
  get length() { return entries.length; }, get state() { return entries[at].state; }, scrollRestoration: "auto",
  pushState(state, _, u) { const url = u === undefined || u === null ? $.url() : $.join(str(u)); entries.splice(++at, entries.length, { url, state: structuredClone(state) }); $.setUrl(url); },
  replaceState(state, _, u) { const url = u === undefined || u === null ? $.url() : $.join(str(u)); entries[at] = { url, state: structuredClone(state) }; $.setUrl(url); },
  back() { jump(-1); }, forward() { jump(1); }, go(n = 0) { jump(n); },
};

// ── Bytes ──
const B = Symbol("bytes"), blobs = new Map();
const bytes = (x) => x instanceof Blob ? x[B] : typeof x === "string" ? $.encode(x) : x instanceof ArrayBuffer ? new Uint8Array(x) : ArrayBuffer.isView(x) ? new Uint8Array(x.buffer, x.byteOffset, x.byteLength) : $.encode(str(x));
class Blob {
  constructor(l = [], o = {}) {
    const p = [...l].map(bytes), n = p.reduce((a, b) => a + b.length, 0), all = new Uint8Array(n);
    let i = 0;
    for (const b of p) { all.set(b, i); i += b.length; }
    def(this, { [B]: all }); Object.defineProperty(this, "type", { value: str(o.type ?? "").toLowerCase(), enumerable: true });
  }
  get size() { return this[B].length; }
  slice(a = 0, b = this.size, type = "") { return new Blob([this[B].slice(a, b)], { type }); }
  text() { return Promise.resolve($.decode(this[B])); } arrayBuffer() { return Promise.resolve(this[B].slice().buffer); } bytes() { return Promise.resolve(this[B].slice()); } stream() { return new ReadableStream({ start: (c) => { c.enqueue(this[B].slice()); c.close(); } }); }
  get [Symbol.toStringTag]() { return this.constructor.name; }
}
class File extends Blob { constructor(l, name, o = {}) { super(l, o); this.name = str(name); this.lastModified = o.lastModified ?? Date.now(); this.webkitRelativePath = ""; } }
class FileReader extends EventTarget {
  constructor() { super(); this.readyState = 0; this.result = null; this.error = null; }
  #read(b, f) { this.readyState = 1; setTimeout(() => { if (this.readyState !== 1) return; this.result = f(b[B]); this.readyState = 2; for (const t of ["load", "loadend"]) fire(this, events.ProgressEvent, t, { loaded: b.size, total: b.size, lengthComputable: true }); }, 0); }
  readAsText(b) { this.#read(b, (x) => $.decode(x)); } readAsDataURL(b) { this.#read(b, (x) => `data:${b.type || "application/octet-stream"};base64,${$.base64(x)}`); } readAsArrayBuffer(b) { this.#read(b, (x) => x.slice().buffer); } readAsBinaryString(b) { this.#read(b, (x) => Array.from(x, (c) => String.fromCharCode(c)).join("")); }
  abort() { this.readyState = 2; simple(this, "abort"); }
}
handlers(FileReader.prototype, ["load", "loadend", "loadstart", "error", "progress", "abort"]);
class TextEncoder { get encoding() { return "utf-8"; } encode(s = "") { return $.encode(str(s)); } encodeInto(s, to) { const b = this.encode(s); to.set(b.subarray(0, to.length)); return { read: s.length, written: Math.min(b.length, to.length) }; } }
class TextDecoder { #rest = new Uint8Array(0); get encoding() { return "utf-8"; } decode(b, o) {
  let x = b === undefined ? new Uint8Array(0) : bytes(b);
  if (this.#rest.length) { const y = new Uint8Array(this.#rest.length + x.length); y.set(this.#rest); y.set(x, this.#rest.length); x = y; }
  let n = x.length;
  if (o?.stream) { let k = 0; while (k < 4 && k < n && (x[n - 1 - k] & 0xc0) === 0x80) k++; const c = x[n - 1 - k]; if (c >= 0xc0 && k + 1 < (c >= 0xf0 ? 4 : c >= 0xe0 ? 3 : 2)) n -= k + 1; }
  this.#rest = x.slice(n);
  const s = $.decode(x.subarray(0, n));
  return s.charCodeAt(0) === 0xfeff ? s.slice(1) : s;
} }
const btoa = (s) => { s = str(s); const b = new Uint8Array(s.length); for (let i = 0; i < s.length; i++) { const c = s.charCodeAt(i); if (c > 255) throw new DOMException("Failed to execute 'btoa' on 'Window': The string to be encoded contains characters outside of the Latin1 range.", "InvalidCharacterError"); b[i] = c; } return $.base64(b); };
const atob = (s) => { const b = $.unbase64(str(s)); if (!b) throw new DOMException("Failed to execute 'atob' on 'Window': The string to be decoded is not correctly encoded.", "InvalidCharacterError"); let r = ""; for (let i = 0; i < b.length; i += 4096) r += String.fromCharCode(...b.subarray(i, i + 4096)); return r; };
const crypto = {
  getRandomValues(a) { const b = bytes(a); for (let i = 0; i < b.length; i++) b[i] = $.random() & 255; return a; },
  randomUUID() { const b = this.getRandomValues(new Uint8Array(16)); b[6] = (b[6] & 15) | 64; b[8] = (b[8] & 63) | 128; const h = Array.from(b, (x) => x.toString(16).padStart(2, "0")).join(""); return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`; },
  get subtle() { missing("crypto.subtle"); return undefined; },
};
const structuredClone = (v, o) => {
  const m = new Map();
  const go = (x) => {
    if (typeof x === "function" || typeof x === "symbol") throw new DOMException(`${str(x.name ?? "symbol")} could not be cloned.`, "DataCloneError");
    if (typeof x !== "object" || x === null) return x;
    if (m.has(x)) return m.get(x);
    const put = (y) => (m.set(x, y), y);
    if (x instanceof Date) return put(new Date(+x));
    if (x instanceof RegExp) return put(new RegExp(x.source, x.flags));
    if (x instanceof Map) { const y = put(new Map()); for (const [k, z] of x) y.set(go(k), go(z)); return y; }
    if (x instanceof Set) { const y = put(new Set()); for (const z of x) y.add(go(z)); return y; }
    if (x instanceof ArrayBuffer) return put(x.slice(0));
    if (ArrayBuffer.isView(x)) return put(x instanceof DataView ? new DataView(go(x.buffer), x.byteOffset, x.byteLength) : new x.constructor(x));
    if (x instanceof Blob || x instanceof MessagePort || x instanceof Canvas) return x;
    if (x instanceof ImageData) return put(new ImageData(x.data.slice(), x.width, x.height));
    if (x instanceof Node) throw new DOMException("A node could not be cloned.", "DataCloneError");
    if (x instanceof Error) { const y = put(new (window[x.name] ?? Error)(x.message)); y.stack = x.stack; return y; }
    if (Array.isArray(x)) { const y = put(new Array(x.length)); for (const k in x) y[k] = go(x[k]); return y; }
    const y = put({});
    for (const k of Object.keys(x)) y[k] = go(x[k]);
    return y;
  };
  const r = go(v);
  for (const x of o?.transfer ?? []) if (x instanceof ArrayBuffer) x.transfer();
  return r;
};
const moved = (o) => (Array.isArray(o) ? o : o?.transfer ? [...o.transfer] : []);
/** A value as words and bytes that go to another thread; `peer` is who gets it. */
const pack = (v, move, peer) => {
  const l = [], bins = [], seen = new Map();
  const bin = (b) => bins.push(b) - 1;
  const no = (what) => { throw new DOMException(`${what} could not be cloned.`, "DataCloneError"); };
  const of = (x) => {
    if (x instanceof Date) return ["D", go(+x)];
    if (x instanceof RegExp) return ["R", x.source, x.flags];
    if (x instanceof Map) return ["M", ...[...x].map(([k, y]) => [go(k), go(y)])];
    if (x instanceof Set) return ["S", ...[...x].map(go)];
    if (x instanceof ArrayBuffer) return ["B", bin(new Uint8Array(x))];
    if (ArrayBuffer.isView(x)) return ["V", x[Symbol.toStringTag], go(x.buffer), x.byteOffset, x instanceof DataView ? x.byteLength : x.length];
    if (x instanceof Blob) return ["F", bin(x[B]), x.type, x instanceof File ? x.name : null, x.lastModified ?? 0];
    if (x instanceof ImageData) return ["I", bin(bytes(x.data)), x.width, x.height];
    if (x instanceof Canvas) return ["C", x.width && x.height ? bin(bytes($.pixels($.context(x, CanvasRenderingContext2D.prototype, false), 0, 0, x.width, x.height))) : -1, x.width, x.height];
    if (x instanceof MessagePort) return move.includes(x) ? ["P", MessagePort.send(x, peer)] : no("A MessagePort that is not transferred");
    if (x instanceof Node || x === window) no("A node");
    if (x instanceof Error) return ["E", str(x.name), str(x.message), str(x.stack ?? "")];
    if (Array.isArray(x)) return ["A", x.length, ...Object.keys(x).map((k) => [k, go(x[k])])];
    return ["O", ...Object.keys(x).map((k) => [k, go(x[k])])];
  };
  // A number is itself, a text begins with what it is, [i] is an object.
  const go = (x) => {
    if (x === null) return "n";
    switch (typeof x) {
      case "undefined": return "u";
      case "boolean": return x ? "t" : "f";
      case "number": return isFinite(x) && !Object.is(x, -0) ? x : "d" + (Object.is(x, -0) ? "-0" : x);
      case "string": return "s" + x;
      case "bigint": return "b" + x;
      case "object": break;
      default: no(str(x.name ?? x.description ?? "symbol"));
    }
    if (!seen.has(x)) { const i = l.length; seen.set(x, i); l.push(null); l[i] = of(x); }
    return [seen.get(x)];
  };
  const data = go(v), ports = move.filter((x) => x instanceof MessagePort).map(go);
  return { words: JSON.stringify([data, ports, l]), bins, done() { for (const x of move) if (x instanceof ArrayBuffer) x.transfer(); } };
};
const unpack = (words, bins, peer) => {
  const [data, ports, l] = JSON.parse(words), made = new Array(l.length);
  const go = (x) => {
    if (typeof x === "number") return x;
    if (typeof x !== "string") return made[x[0]] ?? make(x[0]);
    const r = x.slice(1);
    switch (x[0]) { case "s": return r; case "n": return null; case "t": return true; case "f": return false; case "d": return +r; case "b": return BigInt(r); }
  };
  const make = (i) => {
    const [k, ...a] = l[i], put = (y) => (made[i] = y);
    switch (k) {
      case "D": return put(new Date(go(a[0])));
      case "R": return put(new RegExp(a[0], a[1]));
      case "M": { const m = put(new Map()); for (const [x, y] of a) m.set(go(x), go(y)); return m; }
      case "S": { const m = put(new Set()); for (const x of a) m.add(go(x)); return m; }
      case "B": return put(bins[a[0]].buffer);
      case "V": return put(new globalThis[a[0]](go(a[1]), a[2], a[3]));
      case "F": return put(a[2] === null ? new Blob([bins[a[0]]], { type: a[1] }) : new File([bins[a[0]]], a[2], { type: a[1], lastModified: a[3] }));
      case "I": return put(new ImageData(new Uint8ClampedArray(bins[a[0]].buffer), a[1], a[2]));
      case "C": { const c = put($.element("canvas", 0)); c.width = a[1]; c.height = a[2]; if (a[0] >= 0) c.getContext("2d").putImageData(new ImageData(new Uint8ClampedArray(bins[a[0]].buffer), a[1], a[2]), 0, 0); return c; }
      case "P": return put(MessagePort.come(peer, a[0]));
      case "E": { const e = put(new (/^(Eval|Range|Reference|Syntax|Type|URI)Error$/.test(a[0]) ? globalThis[a[0]] : Error)(a[1])); e.stack = a[2]; return e; }
      case "A": { const m = put(new Array(a[0])); for (const [x, y] of a.slice(1)) m[x] = go(y); return m; }
    }
    const m = put({});
    for (const [x, y] of a) Object.defineProperty(m, x, { value: go(y), writable: true, enumerable: true, configurable: true });
    return m;
  };
  return { data: go(data), ports: ports.map(go) };
};

// ── The network, by way of the app ──
class AbortSignal extends EventTarget {
  constructor() { super(); this.aborted = false; this.reason = undefined; }
  throwIfAborted() { if (this.aborted) throw this.reason; }
  static abort(r) { const c = new AbortController(); c.abort(r); return c.signal; } static timeout(ms) { const c = new AbortController(); setTimeout(() => c.abort(new DOMException("The operation timed out.", "TimeoutError")), ms); return c.signal; }
  static any(l) { const c = new AbortController(); for (const s of l) { if (s.aborted) c.abort(s.reason); else s.addEventListener("abort", () => c.abort(s.reason)); } return c.signal; }
}
handlers(AbortSignal.prototype, ["abort"]);
class AbortController { constructor() { this.signal = new AbortSignal(); } abort(r = new DOMException("signal is aborted without reason", "AbortError")) { const s = this.signal; if (s.aborted) return; s.aborted = true; s.reason = r; simple(s, "abort"); } }
class Headers {
  #m = new Map();
  constructor(h) { if (h) for (const [k, v] of typeof h[Symbol.iterator] === "function" ? h : Object.entries(h)) this.append(k, v); }
  append(k, v) { k = str(k).toLowerCase(); const o = this.#m.get(k); this.#m.set(k, o === undefined ? str(v).trim() : `${o}, ${str(v).trim()}`); } set(k, v) { this.#m.set(str(k).toLowerCase(), str(v).trim()); }
  get(k) { return this.#m.get(str(k).toLowerCase()) ?? null; } has(k) { return this.#m.has(str(k).toLowerCase()); } delete(k) { this.#m.delete(str(k).toLowerCase()); } forEach(f, t) { for (const [k, v] of this) f.call(t, v, k, this); }
  *entries() { yield* [...this.#m].sort((a, b) => (a[0] < b[0] ? -1 : 1)); } *keys() { for (const [k] of this) yield k; } *values() { for (const [, v] of this) yield v; } [Symbol.iterator]() { return this.entries(); }
}
const touched = new WeakSet();
class ReadableStream {
  #q = []; #wait = []; #state = 0; #err; #src; #c; #high; #busy = true; #again = false; #lock = null; #end = null;
  constructor(src = {}, o = {}) {
    const s = this;
    this.#src = src; this.#high = +(o?.highWaterMark ?? 1);
    this.#c = {
      enqueue(v) { if (s.#state) throw new TypeError("The stream is closed"); const w = s.#wait.shift(); w ? w.ok({ value: v, done: false }) : s.#q.push(v); s.#pull(); },
      close() { if (s.#state) throw new TypeError("The stream is closed"); s.#state = 1; if (!s.#q.length) s.#over(); },
      error(e) { if (s.#state === 2 || (s.#state === 1 && !s.#q.length)) return; s.#state = 2; s.#err = e; s.#q = []; s.#over(); },
      get desiredSize() { return s.#state === 2 ? null : s.#state ? 0 : s.#high - s.#q.length; },
    };
    Promise.resolve(src.start?.(this.#c)).then(() => { this.#busy = this.#again = false; this.#pull(); }, (e) => this.#c.error(e));
  }
  get locked() { return this.#lock !== null; }
  #over() {
    const bad = this.#state === 2;
    for (const w of this.#wait.splice(0)) bad ? w.no(this.#err) : w.ok({ value: undefined, done: true });
    if (this.#end) bad ? this.#end.no(this.#err) : this.#end.ok();
  }
  #pull() {
    if (this.#state || !this.#src.pull || !(this.#wait.length || this.#q.length < this.#high)) return;
    if (this.#busy) { this.#again = true; return; }
    this.#busy = true;
    let r;
    try { r = this.#src.pull(this.#c); } catch (e) { return this.#c.error(e); }
    Promise.resolve(r).then(() => { this.#busy = false; if (this.#again) { this.#again = false; this.#pull(); } }, (e) => this.#c.error(e));
  }
  #read() {
    touched.add(this);
    if (this.#q.length) { const value = this.#q.shift(); if (this.#state === 1 && !this.#q.length) this.#over(); this.#pull(); return Promise.resolve({ value, done: false }); }
    if (this.#state === 2) return Promise.reject(this.#err);
    if (this.#state) return Promise.resolve({ value: undefined, done: true });
    return new Promise((ok, no) => { this.#wait.push({ ok, no }); this.#pull(); });
  }
  #cancel(why) {
    touched.add(this);
    if (this.#state === 2) return Promise.reject(this.#err);
    if (this.#state && !this.#q.length) return Promise.resolve();
    this.#state = 1; this.#q = []; this.#over();
    return new Promise((ok) => ok(this.#src.cancel?.(why))).then(() => {});
  }
  getReader() {
    if (this.#lock) throw new TypeError("ReadableStream is locked");
    const s = this, gone = () => Promise.reject(new TypeError("This reader was released"));
    const r = { read: () => (s.#lock === r ? s.#read() : gone()), cancel: (w) => (s.#lock === r ? s.#cancel(w) : gone()), releaseLock() { if (s.#lock === r) s.#lock = s.#end = null; }, closed: new Promise((ok, no) => { s.#end = { ok, no }; }) };
    r.closed.catch(() => {});
    this.#lock = r;
    if (this.#state && !this.#q.length) this.#over();
    return r;
  }
  cancel(why) { return this.#lock ? Promise.reject(new TypeError("ReadableStream is locked")) : this.#cancel(why); }
  async *values(o) { const r = this.getReader(); try { for (;;) { const { value, done } = await r.read(); if (done) return; yield value; } } finally { if (!o?.preventCancel) await r.cancel().catch(() => {}); r.releaseLock(); } }
  [Symbol.asyncIterator]() { return this.values(); }
  tee() {
    const r = this.getReader(), c = [], gone = [false, false];
    let going = false;
    const pull = () => {
      if (going) return;
      going = true;
      return r.read().then(({ value, done }) => { going = false; for (const i of [0, 1]) if (!gone[i]) { if (done) c[i].close(); else c[i].enqueue(i && value instanceof Uint8Array ? value.slice() : value); } }, (e) => { for (const x of c) x.error(e); });
    };
    const half = (i) => new ReadableStream({ start(x) { c[i] = x; }, pull, cancel(w) { gone[i] = true; if (gone[1 - i]) return r.cancel(w); } });
    return [half(0), half(1)];
  }
  async pipeTo(to, o = {}) {
    const r = this.getReader(), w = to.getWriter();
    try {
      for (;;) { o.signal?.throwIfAborted(); const { value, done } = await r.read(); if (done) break; await w.write(value); }
      if (!o.preventClose) await w.close();
    } catch (e) {
      if (!o.preventAbort) try { await w.abort?.(e); } catch {}
      if (!o.preventCancel) r.cancel(e).catch(() => {});
      throw e;
    } finally { r.releaseLock(); w.releaseLock?.(); }
  }
  pipeThrough({ readable, writable }, o) { this.pipeTo(writable, o).catch(() => {}); return readable; }
  static from(l) { const i = (l[Symbol.asyncIterator] ?? l[Symbol.iterator]).call(l); return new ReadableStream({ async pull(c) { const { value, done } = await i.next(); if (done) c.close(); else c.enqueue(value); }, cancel(w) { return i.return?.(w); } }, { highWaterMark: 0 }); }
}
class WritableStream {
  #to; #c; #last; #state = 0; #err; #lock = null; #closed; #end;
  constructor(to = {}) {
    this.#to = to;
    this.#closed = new Promise((ok, no) => { this.#end = { ok, no }; }); this.#closed.catch(() => {});
    this.#c = { error: (e) => this.#fail(e), signal: new AbortController().signal };
    this.#last = Promise.resolve(to.start?.(this.#c)); this.#last.catch((e) => this.#fail(e));
  }
  get locked() { return this.#lock !== null; }
  #fail(e) { if (this.#state === 2) return; this.#state = 2; this.#err = e; this.#end.no(e); }
  #do(f) {
    if (this.#state) return Promise.reject(this.#state === 2 ? this.#err : new TypeError("The stream is closed"));
    return (this.#last = this.#last.then(() => { if (this.#state === 2) throw this.#err; return f(); }).then(() => {}, (e) => { this.#fail(e); throw e; }));
  }
  #close() { const p = this.#do(() => this.#to.close?.()); if (!this.#state) this.#state = 1; p.then(() => this.#end.ok(), () => {}); return p; }
  #abort(e) { if (this.#state) return Promise.resolve(); this.#fail(e); return new Promise((ok) => ok(this.#to.abort?.(e))).then(() => {}); }
  getWriter() {
    if (this.#lock) throw new TypeError("WritableStream is locked");
    const s = this;
    return (this.#lock = { write: (v) => s.#do(() => s.#to.write?.(v, s.#c)), close: () => s.#close(), abort: (e) => s.#abort(e), releaseLock() { s.#lock = null; }, get ready() { return s.#state === 2 ? Promise.reject(s.#err) : Promise.resolve(); }, closed: this.#closed, get desiredSize() { return s.#state === 2 ? null : s.#state ? 0 : 1; } });
  }
  close() { return this.#close(); } abort(e) { return this.#abort(e); }
}
class TransformStream {
  constructor(t = {}) {
    let x;
    this.readable = new ReadableStream({ start(c) { x = c; } });
    const c = { enqueue: (v) => x.enqueue(v), error: (e) => x.error(e), terminate: () => x.close(), get desiredSize() { return x.desiredSize; } };
    const begun = Promise.resolve(t.start?.(c));
    this.writable = new WritableStream({ start: () => begun, write: async (v) => { try { await (t.transform ? t.transform(v, c) : c.enqueue(v)); } catch (e) { x.error(e); throw e; } }, close: async () => { try { await t.flush?.(c); } catch (e) { x.error(e); throw e; } try { x.close(); } catch {} }, abort: (e) => x.error(e) });
  }
}
class TextDecoderStream extends TransformStream { constructor() { const d = new TextDecoder(); super({ transform: (v, c) => { const s = d.decode(v, { stream: true }); if (s) c.enqueue(s); }, flush: (c) => { const s = d.decode(); if (s) c.enqueue(s); } }); } }
class TextEncoderStream extends TransformStream { constructor() { super({ transform: (v, c) => { c.enqueue($.encode(str(v))); } }); } }
const joined = (l) => { if (l.length === 1) return l[0]; const o = new Uint8Array(l.reduce((n, x) => n + x.length, 0)); let i = 0; for (const x of l) { o.set(x, i); i += x.length; } return o; };
const gather = async (s) => { const l = []; for await (const x of s) l.push(bytes(x)); return joined(l); };
const bodyOf = (b, h) => {
  if (b === null || b === undefined) return null;
  if (b instanceof URLSearchParams) { h?.has("content-type") || h?.set("content-type", "application/x-www-form-urlencoded;charset=UTF-8"); return $.encode(b.toString()); }
  if (b instanceof FormData) {
    const mark = "----form" + crypto.randomUUID().replace(/-/g, ""), l = [];
    for (const [k, v] of b) l.push(`--${mark}\r\nContent-Disposition: form-data; name="${k}"${v instanceof File ? `; filename="${v.name}"\r\nContent-Type: ${v.type || "application/octet-stream"}` : ""}\r\n\r\n`, v, "\r\n");
    l.push(`--${mark}--\r\n`); h?.set("content-type", `multipart/form-data; boundary=${mark}`);
    return new Blob(l)[B];
  }
  if (typeof b === "string") { h?.has("content-type") || h?.set("content-type", "text/plain;charset=UTF-8"); } else if (b instanceof Blob && b.type) h?.has("content-type") || h?.set("content-type", b.type);
  return bytes(b);
};
/** Its bytes, or a stream they come from: then `#b` is undefined. */
class Body {
  #b = null; #stream = null; #used = false;
  fill(b) { this.#b = b; }
  flow(s) { this.#b = undefined; this.#stream = s; }
  /** What a constructor gets, or the body of another one. */
  hold(b) { if (b instanceof ReadableStream) this.flow(b); else this.fill(bodyOf(b, this.headers)); }
  get bodyUsed() { return this.#used || (this.#stream !== null && touched.has(this.#stream)); }
  get body() { return this.#b === null ? null : (this.#stream ??= new ReadableStream({ start: (c) => { if (this.#b.length) c.enqueue(this.#b); c.close(); } })); }
  async #take() {
    if (this.bodyUsed || this.#stream?.locked) throw new TypeError("body stream already read");
    this.#used = this.#b !== null;
    return this.#b === undefined ? gather(this.#stream) : this.#b ?? new Uint8Array(0);
  }
  /** For a copy; both can be read then. */
  twin(from) {
    if (from.bodyUsed || from.#stream?.locked) throw new TypeError("body stream already read");
    if (from.#b === undefined) { const [x, y] = from.#stream.tee(); from.#stream = x; this.flow(y); } else this.fill(from.#b?.slice() ?? null);
    return this;
  }
  text() { return this.#take().then((b) => $.decode(b)); } json() { return this.text().then(JSON.parse); } arrayBuffer() { return this.#take().then((b) => b.slice().buffer); } bytes() { return this.#take(); } blob() { return this.#take().then((b) => new Blob([b], { type: this.headers.get("content-type") ?? "" })); }
  formData() { return this.text().then((t) => { const f = new FormData(); for (const [k, v] of new URLSearchParams(t)) f.append(k, v); return f; }); }
  raw() { return this.#b; }
}
class Response extends Body {
  constructor(b = null, o = {}) { super(); this.headers = new Headers(o.headers); this.hold(b); this.status = o.status ?? 200; this.statusText = o.statusText ?? ""; this.url = o.url ?? ""; this.type = "basic"; this.redirected = false; }
  get ok() { return this.status >= 200 && this.status < 300; } clone() { return new Response(null, this).twin(this); }
  static json(v, o = {}) { return new Response(JSON.stringify(v), { ...o, headers: { "content-type": "application/json", ...o.headers } }); } static error() { const r = new Response(); r.status = 0; r.type = "error"; return r; }
}
class Request extends Body { constructor(u, o = {}) { super(); const f = u instanceof Request ? u : null; this.url = f ? f.url : $.join(str(u)); this.method = str(o.method ?? f?.method ?? "GET").toUpperCase(); this.headers = new Headers(o.headers ?? f?.headers); this.signal = o.signal ?? f?.signal ?? null; if (o.body !== undefined || !f) this.hold(o.body); else this.twin(f); this.mode = o.mode ?? "cors"; this.credentials = o.credentials ?? "same-origin"; } clone() { return new Request(this); } }
const headersOf = (s) => s.split(/\r?\n/).filter((x) => x.includes(":")).map((x) => [x.slice(0, x.indexOf(":")), x.slice(x.indexOf(":") + 1)]);
const fetch = (u, o = {}) => new Promise((ok, no) => {
  const r = new Request(u, o), s = r.signal;
  if (s?.aborted) return no(s.reason);
  if (r.url === null) return no(new TypeError("Failed to parse URL from " + str(u)));
  if (r.url.startsWith("blob:")) { const b = blobs.get(r.url); if (b || W === null) return b ? ok(new Response(b, { url: r.url, headers: { "content-type": b.type } })) : no(new TypeError("Failed to fetch")); }
  if (r.url.startsWith("data:")) { const d = $.data(r.url); return d ? ok(new Response(d[1], { url: r.url, headers: { "content-type": d[0] } })) : no(new TypeError("Failed to fetch")); }
  const go = (sent) => {
    let c = null, over = false;
    const id = $.fetch(r.url, r.method, [...r.headers].map(([k, v]) => `${k}: ${v}\r\n`).join(""), sent, (status, head, body, why) => {
      if (over) return;
      if (status === -1) return c.enqueue(body);
      over = status === -2 || !status || body !== null;
      if (status === -2) return why ? c.error(new TypeError(`network error: ${why}`)) : c.close();
      if (!status) return no(new TypeError(why ? `Failed to fetch: ${why}` : "Failed to fetch"));
      body ??= new ReadableStream({ start(x) { c = x; }, cancel() { over = true; $.unfetch(id); } });
      ok(new Response(body, { status, statusText: why, headers: headersOf(head), url: r.url }));
    });
    s?.addEventListener("abort", () => { if (over) return; over = true; $.unfetch(id); no(s.reason); c?.error(s.reason); });
  };
  if (r.raw() === undefined) r.bytes().then((b) => { if (!s?.aborted) go(b); }).catch(no); else go(r.raw());
});
class XMLHttpRequest extends EventTarget {
  #o = {}; #h = new Headers(); #r = null; #c = null;
  constructor() { super(); this.readyState = 0; this.status = 0; this.statusText = ""; this.responseType = ""; this.response = ""; this.responseText = ""; this.responseURL = ""; this.timeout = 0; this.withCredentials = false; this.upload = new EventTarget(); }
  open(method, url, sync = true) { if (sync === false) missing("Synchronous XMLHttpRequest"); this.#o = { method, url: $.join(str(url)) }; this.#state(1); }
  #state(n) { this.readyState = n; simple(this, "readystatechange"); }
  setRequestHeader(k, v) { this.#h.append(k, v); } getResponseHeader(k) { return this.#r?.headers.get(k) ?? null; } getAllResponseHeaders() { return this.#r ? [...this.#r.headers].map(([k, v]) => `${k}: ${v}\r\n`).join("") : ""; } overrideMimeType() {}
  send(body) {
    this.#c = new AbortController(); let late = 0; if (this.timeout) late = setTimeout(() => { this.#c.abort(); this.#c.late = true; }, this.timeout);
    fetch(this.#o.url, { method: this.#o.method, headers: this.#h, body: /^(GET|HEAD)$/i.test(this.#o.method) ? undefined : body, signal: this.#c.signal }).then(async (r) => {
      this.#r = r; this.status = r.status; this.statusText = r.statusText; this.responseURL = r.url; this.#state(2);
      const t = this.responseType, plain_ = t === "" || t === "text", total = +r.headers.get("content-length") || 0;
      let b = r.raw();
      if (b === undefined) {
        const l = [], d = new TextDecoder();
        let loaded = 0;
        for await (const x of r.body) { l.push(x); loaded += x.length; if (plain_) this.response = this.responseText += d.decode(x, { stream: true }); this.#state(3); fire(this, events.ProgressEvent, "progress", { loaded, total, lengthComputable: total > 0 }); }
        b = joined(l);
      } else { b ??= new Uint8Array(0); this.#state(3); }
      clearTimeout(late);
      if (t === "arraybuffer") this.response = b.slice().buffer; else if (t === "blob") this.response = new Blob([b], { type: r.headers.get("content-type") ?? "" }); else { const s = $.decode(b); if (t === "json") try { this.response = JSON.parse(s); } catch { this.response = null; } else { this.response = this.responseText = s; } }
      this.#state(4); for (const k of ["load", "loadend"]) fire(this, events.ProgressEvent, k, { loaded: b.length, total: b.length });
    }).catch(() => { clearTimeout(late); this.#state(4); for (const k of [this.#c.late ? "timeout" : this.#c.signal.aborted ? "abort" : "error", "loadend"]) fire(this, events.ProgressEvent, k); });
  }
  abort() { this.#c?.abort(); }
}
def(XMLHttpRequest, { UNSENT: 0, OPENED: 1, HEADERS_RECEIVED: 2, LOADING: 3, DONE: 4 }); handlers(XMLHttpRequest.prototype, ["load", "loadend", "loadstart", "error", "progress", "abort", "timeout", "readystatechange"]);
class FormData {
  #l = [];
  constructor(f, by) {
    if (!f) return;
    for (const x of f.elements) {
      const n = x.getAttribute("name"), t = $.tag(x);
      if (!n || x.disabled || x.closest("fieldset:disabled") || x.closest("datalist")) continue;
      if (t === "select") { for (const o of x.options) if (o.selected && !o.disabled) this.append(n, o.value); }
      else if (t === "button" || /^(submit|button|reset|image)$/.test(x.type)) { if (x === by) this.append(n, x.value); }
      else if (x.type === "checkbox" || x.type === "radio") { if (x.checked) this.append(n, x.value); }
      else if (x.type === "file") { if (x.files.length) for (const y of x.files) this.append(n, y); else this.append(n, new File([], "")); }
      else if (t === "input" || t === "textarea") this.append(n, x.value);
    }
  }
  append(k, v, name) { this.#l.push([str(k), v instanceof Blob ? (v instanceof File && name === undefined ? v : new File([v], name ?? "blob", { type: v.type })) : str(v)]); } delete(k) { this.#l = this.#l.filter((x) => x[0] !== k); } get(k) { const x = this.#l.find((x) => x[0] === k); return x ? x[1] : null; } getAll(k) { return this.#l.filter((x) => x[0] === k).map((x) => x[1]); } has(k) { return this.#l.some((x) => x[0] === k); }
  set(k, v, n) { const i = this.#l.findIndex((x) => x[0] === k); if (i < 0) return this.append(k, v, n); this.#l[i][1] = v instanceof Blob ? v : str(v); this.#l = this.#l.filter((x, j) => j <= i || x[0] !== k); }
  forEach(f, t) { for (const [k, v] of this.#l) f.call(t, v, k, this); } *entries() { for (const x of this.#l) yield [...x]; } *keys() { for (const x of this.#l) yield x[0]; } *values() { for (const x of this.#l) yield x[1]; } [Symbol.iterator]() { return this.entries(); }
}

// ── Storage; the app keeps it ──
const stores = [];
const storage = (which) => {
  const m = new Map();
  let used = 0;
  // An entry: length of the name, length of the value, both.
  for (let s = $.given(which), i = 0; i < s.length;) {
    const a = s.indexOf(":", i), b = s.indexOf(":", a + 1);
    if (a < 0 || b < 0) break;
    const k = b + 1 + +s.slice(i, a), v = k + +s.slice(a + 1, b);
    if (!(k > b && v >= k && v <= s.length)) break;
    m.set(s.slice(b + 1, k), s.slice(k, v));
    used += v - b - 1; i = v;
  }
  stores[which] = () => { let s = ""; for (const [k, v] of m) s += `${k.length}:${v.length}:${k}${v}`; return s; };
  const api = {
    getItem(k) { return m.get(str(k)) ?? null; }, key(i) { return [...m.keys()][i] ?? null; },
    removeItem(k) { k = str(k); const v = m.get(k); if (v === undefined) return; m.delete(k); used -= k.length + v.length; $.keep(which); },
    clear() { if (m.size) { m.clear(); used = 0; $.keep(which); } },
    setItem(k, v) {
      k = str(k); v = str(v);
      const was = m.get(k);
      if (was === v) return;
      const n = used + v.length + (was === undefined ? k.length : -was.length);
      if (n > 5e6) throw new DOMException(`Failed to execute 'setItem' on 'Storage': Setting the value of '${k}' exceeded the quota.`, "QuotaExceededError");
      m.set(k, v); used = n; $.keep(which);
    },
  };
  Object.setPrototypeOf(api, Storage.prototype);
  return new Proxy(api, {
    get: (t, k) => (k === "length" ? m.size : typeof k === "symbol" || k in t ? t[k] : m.get(k)), set: (t, k, v) => (api.setItem(k, v), true), deleteProperty: (t, k) => (api.removeItem(k), true), has: (t, k) => k in t || m.has(k),
    ownKeys: () => [...m.keys()], getOwnPropertyDescriptor: (t, k) => (m.has(k) ? { value: m.get(k), writable: true, enumerable: true, configurable: true } : undefined),
  });
};
class Storage {}

// ── Canvas ──
class CanvasRenderingContext2D {
  getImageData(x, y, w, h) { const b = $.pixels(this, x, y, w, h); return new ImageData(b, Math.abs(w), Math.abs(h)); }
  createImageData(w, h) { return w instanceof ImageData ? new ImageData(w.width, w.height) : new ImageData(Math.abs(w), Math.abs(h)); }
  putImageData(d, x, y, dx = 0, dy = 0, dw = d.width, dh = d.height) { $.putPixels(this, d.data, d.width, d.height, x, y, dx, dy, dw, dh); }
  measureText(s) { const [w, a, d, l, r, fa, fd] = $.measure(this, str(s)); return { width: w, actualBoundingBoxAscent: a, actualBoundingBoxDescent: d, actualBoundingBoxLeft: l, actualBoundingBoxRight: r, fontBoundingBoxAscent: fa, fontBoundingBoxDescent: fd, emHeightAscent: fa, emHeightDescent: fd, alphabeticBaseline: 0 }; }
  createLinearGradient(...a) { return new CanvasGradient(0, a); } createRadialGradient(...a) { return new CanvasGradient(1, a); } createConicGradient(...a) { return new CanvasGradient(2, a); }
  createPattern(i, r) { return i ? new CanvasPattern(i, r || "repeat") : null; }
  getTransform() { return new DOMMatrix($.matrix(this)); }
  getContextAttributes() { return { alpha: true }; } isContextLost() { return false; } drawFocusIfNeeded() {}
}
class CanvasGradient { constructor(k, a) { if (a.some((x) => !isFinite(x))) throw new TypeError("The provided double value is non-finite."); def(this, { g: [k, ...a], s: [] }); } addColorStop(o, c) { if (!(o >= 0 && o <= 1)) throw new DOMException(`The provided value (${o}) is outside the range (0.0, 1.0).`, "IndexSizeError"); if (!$.supports(`(color: ${c})`)) throw new DOMException(`The value provided ('${c}') could not be parsed as a color.`, "SyntaxError"); this.s.push(+o, str(c)); } }
class CanvasPattern { constructor(i, r) { def(this, { i, r, m: null }); } setTransform(m) { this.m = m ? [m.a, m.b, m.c, m.d, m.e, m.f] : null; } }
class ImageData { constructor(a, b, c) { if (typeof a === "object") { this.data = a; this.width = b; this.height = c ?? a.length / 4 / b; } else { this.width = a; this.height = b; this.data = new Uint8ClampedArray(a * b * 4); } this.colorSpace = "srgb"; } }
class Path2D {
  constructor(p) { def(this, { l: p instanceof Path2D ? p.l.slice() : typeof p === "string" ? [["d", p]] : [] }); }
  addPath(p, m) { this.l.push(["p", p, m ? [m.a, m.b, m.c, m.d, m.e, m.f] : null]); }
}
for (const k of ["moveTo", "lineTo", "quadraticCurveTo", "bezierCurveTo", "arc", "arcTo", "ellipse", "rect", "roundRect", "closePath"]) def(Path2D.prototype, { [k](...a) { this.l.push([k, ...a]); } });
class OffscreenCanvas { constructor(w, h) { const c = document.createElement("canvas"); c.width = w; c.height = h; c.convertToBlob = () => new Promise((ok) => c.toBlob(ok)); c.transferToImageBitmap = () => c; return c; } }
const createImageBitmap = async (s) => { if (s instanceof Blob) { const i = $.element("img", 0); i.src = URL.createObjectURL(s); await i.decode(); return i; } if (s instanceof ImageData) { const c = document.createElement("canvas"); c.width = s.width; c.height = s.height; c.getContext("2d").putImageData(s, 0, 0); return c; } return s; };

// ── Sound, the microphone, the camera: sound.js ──
const noise = $.soundPart()($, { def, missing, str, DOMException, kind, Event, EventTarget, handlers, fire, simple, Blob, bytes, blobs });
def(HTMLMediaElement.prototype, noise.media); def(HTMLMediaElement.prototype, noise.states); def(HTMLMediaElement, noise.states);

// ── Console ──
/** A value as a person reads it. */
const inspect = (v, deep = 0, seen = []) => {
  if (typeof v === "string") return deep ? JSON.stringify(v) : v;
  if (typeof v === "function") return `${/^class\b/.test(Function.prototype.toString.call(v)) ? "class" : "ƒ"} ${v.name || "(anonymous)"}`;
  if (typeof v === "bigint") return `${v}n`;
  if (Object.is(v, -0)) return "-0";
  if (typeof v !== "object" || v === null) return String(v);
  if (v instanceof Error) return deep ? `[${v.name}: ${v.message}]` : v.stack || `${v.name}: ${v.message}`;
  if (v instanceof Node) return v instanceof Element ? (deep ? `<${$.tag(v)}${v.id ? "#" + v.id : ""}${v.className && typeof v.className === "string" ? "." + v.className.trim().replace(/\s+/g, ".") : ""}>` : v.outerHTML.slice(0, 500)) : `${v.nodeName}${v.nodeValue ? ` "${v.nodeValue.slice(0, 80)}"` : ""}`;
  if (v instanceof Date) return isNaN(v) ? "Invalid Date" : v.toISOString();
  if (v instanceof RegExp) return String(v);
  if (v === window) return "Window";
  if (seen.includes(v)) return "[Circular]";
  const name = Object.getPrototypeOf(v)?.constructor?.name ?? "Object", more = [...seen, v], many = (l, n, f) => { const o = l.slice(0, 100).map(f); if (n > 100) o.push(`… ${n - 100} more`); return o.join(", "); };
  if (Array.isArray(v) || ArrayBuffer.isView(v) && v.length !== undefined || v instanceof NodeList || v instanceof HTMLCollection) return deep > 2 ? `${name}(${v.length})` : `${name === "Array" ? (deep ? "" : `(${v.length}) `) : `${name}(${v.length}) `}[${many(Array.from(v), v.length, (x) => inspect(x, deep + 1, more))}]`;
  if (deep > 2) return `${name} {…}`;
  if (v instanceof Map) return `Map(${v.size}) {${many([...v], v.size, ([k, x]) => `${inspect(k, deep + 1, more)} => ${inspect(x, deep + 1, more)}`)}}`;
  if (v instanceof Set) return `Set(${v.size}) {${many([...v], v.size, (x) => inspect(x, deep + 1, more))}}`;
  if (v instanceof Promise) return "Promise {}";
  const keys = Object.keys(v), body = many(keys, keys.length, (k) => { let x; try { const d = Object.getOwnPropertyDescriptor(v, k); x = d?.get ? "[Getter]" : inspect(v[k], deep + 1, more); } catch { x = "?"; } return `${/^[\w$]+$/.test(k) ? k : JSON.stringify(k)}: ${x}`; });
  return `${name === "Object" ? "" : name + " "}{${body}}`;
};
const words = (l) => {
  let i = 0, s = "";
  if (typeof l[0] === "string" && l.length > 1 && /%[sdifoOc]/.test(l[0])) s = l[i++].replace(/%([sdifoOc%])/g, (m, k) => {
    if (k === "%") return "%"; if (i >= l.length) return m; const v = l[i++];
    return k === "c" ? "" : k === "s" ? String(v) : k === "d" || k === "i" ? String(parseInt(v)) : k === "f" ? String(parseFloat(v)) : inspect(v, 1);
  });
  for (; i < l.length; i++) s += (s ? " " : "") + inspect(l[i]);
  return "  ".repeat(inside) + s;
};
let inside = 0;
const counts = new Map(), clocks = new Map();
const console = {
  debug: (...l) => $.say(0, words(l)), log: (...l) => $.say(1, words(l)), info: (...l) => $.say(2, words(l)), warn: (...l) => $.say(3, words(l)), error: (...l) => $.say(4, words(l)),
  dir: (v) => $.say(1, words([v])), dirxml: (v) => $.say(1, words([v])), trace: (...l) => $.say(1, words(["Trace:", ...l]) + "\n" + new Error().stack.split("\n").slice(2).join("\n")),
  assert: (ok, ...l) => { if (!ok) $.say(4, words(["Assertion failed:", ...l])); }, clear() {},
  group: (...l) => { if (l.length) $.say(1, words(l)); inside++; }, groupCollapsed: (...l) => console.group(...l), groupEnd() { if (inside) inside--; },
  count: (k = "default") => { counts.set(k, (counts.get(k) ?? 0) + 1); $.say(1, `${k}: ${counts.get(k)}`); }, countReset: (k = "default") => { counts.delete(k); },
  time: (k = "default") => { clocks.set(k, $.now()); }, timeLog: (k = "default", ...l) => { $.say(1, `${k}: ${($.now() - clocks.get(k)).toFixed(1)} ms ${words(l)}`); }, timeEnd: (k = "default") => { $.say(1, `${k}: ${($.now() - clocks.get(k)).toFixed(1)} ms`); clocks.delete(k); }, timeStamp() {},
  table(v) {
    if (typeof v !== "object" || !v) return console.log(v);
    const rows = Object.entries(v), cols = [...new Set(rows.flatMap(([, r]) => (typeof r === "object" && r ? Object.keys(r) : [])))], plain_ = rows.some(([, r]) => typeof r !== "object" || !r);
    const t = [["(index)", ...cols, ...(plain_ ? ["Value"] : [])], ...rows.map(([k, r]) => [k, ...cols.map((c) => (r && typeof r === "object" && c in r ? inspect(r[c], 1) : "")), ...(plain_ ? [typeof r === "object" && r ? "" : inspect(r, 1)] : [])])];
    const w = t[0].map((_, i) => Math.max(...t.map((r) => r[i].length)));
    $.say(1, t.map((r) => r.map((c, i) => c.padEnd(w[i])).join(" | ")).join("\n"));
  },
};

$.base(Node.prototype, Element.prototype, CSSStyleDeclaration.prototype, CanvasRenderingContext2D.prototype);
Object.defineProperty(ShadowRoot.prototype, "innerHTML", Object.getOwnPropertyDescriptor(Element.prototype, "innerHTML"));

// ── The window ──
class Window extends EventTarget {}
if (W === null) Object.setPrototypeOf(window, Window.prototype);
if (W === null) handlers(window, [...on, "beforeprint", "afterprint", "hashchange", "popstate", "message", "storage", "online", "offline", "beforeunload", "unload", "pagehide", "pageshow", "unhandledrejection", "rejectionhandled"]);
const start = $.now();
/** Marks, measures and how the page arrived. */
const perf = [], sights = new Set(), born = Date.now();
class PerformanceEntry { constructor(v) { Object.assign(this, v); } toJSON() { return { ...this }; } }
class PerformanceMark extends PerformanceEntry { constructor(name, o) { super({ name: str(name), entryType: "mark", startTime: o?.startTime ?? $.now() - start, duration: 0, detail: o?.detail === undefined ? null : structuredClone(o.detail) }); } }
class PerformanceMeasure extends PerformanceEntry {}
class PerformanceNavigationTiming extends PerformanceEntry {}
const noted = (x) => { perf.push(x); for (const s of sights) s.note(x); return x; };
const steps = ["unloadEventStart", "unloadEventEnd", "redirectStart", "redirectEnd", "fetchStart", "domainLookupStart", "domainLookupEnd", "connectStart", "connectEnd", "secureConnectionStart", "requestStart", "responseStart", "responseEnd", "domInteractive", "domContentLoadedEventStart", "domContentLoadedEventEnd", "domComplete", "loadEventStart", "loadEventEnd"];
const arrival = new PerformanceNavigationTiming({ name: $.url(), entryType: "navigation", startTime: 0, duration: 0, initiatorType: "navigation", type: "navigate", redirectCount: 0, activationStart: 0, nextHopProtocol: "", transferSize: 0, encodedBodySize: 0, decodedBodySize: 0, serverTiming: [], ...Object.fromEntries(steps.map((k) => [k, 0])) });
const timing = { navigationStart: born, domLoading: born, toJSON() { return { ...this }; } };
for (const k of steps) Object.defineProperty(timing, k, { get: () => (arrival[k] ? born + arrival[k] : 0), enumerable: true });
const performance = {
  now: () => $.now() - start, timeOrigin: born, timing, navigation: { type: 0, redirectCount: 0 }, memory: { usedJSHeapSize: 0, totalJSHeapSize: 0, jsHeapSizeLimit: 0 },
  mark: (name, o) => noted(new PerformanceMark(name, o)),
  measure(name, a, b) {
    const at = (k) => {
      if (typeof k === "number") return k;
      const m = perf.findLast((x) => x.entryType === "mark" && x.name === str(k));
      if (m) return m.startTime;
      if (typeof timing[k] === "number") return timing[k] ? timing[k] - born : 0;
      throw new DOMException(`Failed to execute 'measure' on 'Performance': The mark '${str(k)}' does not exist.`, "SyntaxError");
    };
    const o = typeof a === "object" && a ? a : { start: a, end: b };
    const end = o.end !== undefined ? at(o.end) : o.start !== undefined && o.duration !== undefined ? at(o.start) + o.duration : performance.now();
    const from = o.start !== undefined ? at(o.start) : o.duration !== undefined ? end - o.duration : 0;
    return noted(new PerformanceMeasure({ name: str(name), entryType: "measure", startTime: from, duration: end - from, detail: o.detail === undefined ? null : structuredClone(o.detail) }));
  },
  getEntries: () => perf.slice().sort((a, b) => a.startTime - b.startTime), getEntriesByName: (n, t) => performance.getEntries().filter((x) => x.name === n && (t === undefined || x.entryType === t)), getEntriesByType: (t) => performance.getEntries().filter((x) => x.entryType === t),
  clearMarks(n) { forget("mark", n); }, clearMeasures(n) { forget("measure", n); }, clearResourceTimings() {}, setResourceTimingBufferSize() {}, toJSON() { return { timeOrigin: born, timing: timing.toJSON() }; },
};
const forget = (t, n) => { for (let i = perf.length; i--;) if (perf[i].entryType === t && (n === undefined || perf[i].name === n)) perf.splice(i, 1); };
class PerformanceObserver {
  #f; #types = new Set(); #q = [];
  constructor(f) { if (typeof f !== "function") throw new TypeError("Failed to construct 'PerformanceObserver': parameter 1 is not of type 'Function'."); this.#f = f; }
  static get supportedEntryTypes() { return ["mark", "measure", "navigation"]; }
  observe(o = {}) {
    if (!o.entryTypes && !o.type) throw new TypeError("Failed to execute 'observe' on 'PerformanceObserver': An observe() call must include either entryTypes or type arguments.");
    for (const t of o.entryTypes ?? [o.type]) this.#types.add(t);
    sights.add(this);
    if (o.type && o.buffered) for (const x of perf) if (x.entryType === o.type) this.note(x);
  }
  note(x) { if (this.#types.has(x.entryType) && this.#q.push(x) === 1) setTimeout(() => this.#tell(), 0); }
  #tell() { const q = this.takeRecords(); if (q.length) this.#f({ getEntries: () => q.slice(), getEntriesByType: (t) => q.filter((x) => x.entryType === t), getEntriesByName: (n, t) => q.filter((x) => x.name === n && (t === undefined || x.entryType === t)) }, this); }
  takeRecords() { const q = this.#q; this.#q = []; return q; }
  disconnect() { sights.delete(this); this.#types.clear(); this.#q = []; }
}
if (W === null) {
  perf.push(arrival);
  const now = () => performance.now();
  // (the document gets its prototype when this script is done)
  EventTarget.prototype.addEventListener.call(document, "DOMContentLoaded", () => { arrival.domInteractive = arrival.domContentLoadedEventStart = arrival.domContentLoadedEventEnd = now(); });
  window.addEventListener("load", () => { arrival.domComplete = arrival.loadEventStart = now(); setTimeout(() => { arrival.loadEventEnd = arrival.duration = now(); }, 0); });
}
const timer = (f, ms, args, every) => $.timer(typeof f === "function" ? (args.length ? () => f.apply(window, args) : f) : () => $.eval(str(f)), Math.max(0, +ms || 0), every);
// The app says whether it took the words.
const clips = new Map(), clip = (s) => new Promise((ok, no) => { clips.set($.copy(s, true), (yes) => (yes ? ok() : no(new DOMException("Write permission denied.", "NotAllowedError")))); });
const navigator = {
  userAgent: "Mozilla/5.0 (" + (MAC ? "Macintosh; Intel Mac OS X 10_15_7" : "Windows NT 10.0; Win64; x64") + ") AppleWebKit/537.36 (KHTML, like Gecko) sig-web/1.0 Safari/537.36", appName: "Netscape", appVersion: "5.0", platform: MAC ? "MacIntel" : "Win32", vendor: "", product: "Gecko", language: "en-US", languages: ["en-US", "en"], onLine: true, cookieEnabled: true, hardwareConcurrency: 4, deviceMemory: 8, maxTouchPoints: 0, doNotTrack: null, webdriver: false, pdfViewerEnabled: false, plugins: [], mimeTypes: [],
  clipboard: { writeText: (s) => clip(str(s)), write: async (l) => { for (const i of l) for (const t of i.types) if (t === "text/plain") await clip(await (await i.getType(t)).text()); else missing(`Copying ${t}`); }, readText: () => Promise.reject(new DOMException("Read permission denied.", "NotAllowedError")), read: () => Promise.reject(new DOMException("Read permission denied.", "NotAllowedError")) },
  permissions: { query: (o) => Promise.resolve(Object.assign(new EventTarget(), { name: o.name, state: noise.secure && (o.name === "microphone" || o.name === "camera") ? noise.permission(o.name) : "denied", onchange: null })) }, vibrate: () => false, sendBeacon: (u, d) => { fetch(u, { method: "POST", body: d }).catch(() => {}); return true; }, geolocation: { getCurrentPosition(_, no) { missing("Geolocation"); setTimeout(() => no?.({ code: 1, message: "User denied Geolocation" }), 0); }, watchPosition(_, no) { this.getCurrentPosition(_, no); return 0; }, clearWatch() {} }, getGamepads: () => [], userActivation: { isActive: true, hasBeenActive: true },
};
if (noise.devices) navigator.mediaDevices = noise.devices;
class ClipboardItem { #m; constructor(m) { this.#m = m; this.types = Object.keys(m); } async getType(t) { const v = await this.#m[t]; return v instanceof Blob ? v : new Blob([v], { type: t }); } }
const placed = (u, name, schemes) => { const a = $.join(str(u)), h = a?.replace(schemes === "ws" ? /^http/i : /^$/, "ws"); if (!h || (schemes === "ws" && (!/^wss?:/.test(h) || h.includes("#")))) throw new DOMException(`Failed to construct '${name}': The URL '${str(u)}' is invalid.`, "SyntaxError"); return h; };
class WebSocket extends EventTarget {
  #id = 0; #state = 0; #type = "blob"; #left = 0;
  constructor(u, l = []) {
    super();
    this.url = placed(u, "WebSocket", "ws"); this.protocol = ""; this.extensions = "";
    l = typeof l === "string" ? [l] : [...l].map(str);
    if (l.some((x, i) => !/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(x) || l.indexOf(x) !== i)) throw new DOMException(`Failed to construct 'WebSocket': The subprotocol '${l.join(", ")}' is invalid.`, "SyntaxError");
    this.#id = $.socket(this.url, l.join(", "), (...a) => this.#news(...a));
    if (!this.#id) setTimeout(() => this.#news(3, 1006, "", false, ""), 0);
  }
  #news(what, a, b, clean, why) {
    if (what === 0 && this.#state === 0) { this.#state = 1; this.protocol = a; this.extensions = b; simple(this, "open"); }
    else if (what === 1 && this.#state === 1) fire(this, events.MessageEvent, "message", { data: typeof a === "string" ? a : this.#type === "blob" ? new Blob([a]) : a.buffer, origin: new URL(this.url).origin });
    else if (what === 2) this.#left = Math.max(0, this.#left - a);
    else if (what === 3) {
      if (why) $.say(4, `WebSocket connection to '${this.url}' failed: ${why}`);
      this.#state = 3;
      if (!clean) simple(this, "error");
      fire(this, events.CloseEvent, "close", { code: a || 1006, reason: b, wasClean: clean });
    }
  }
  get readyState() { return this.#state; } get bufferedAmount() { return this.#left; }
  get binaryType() { return this.#type; } set binaryType(v) { if (v === "blob" || v === "arraybuffer") this.#type = v; }
  send(d) {
    if (this.#state === 0) throw new DOMException("Failed to execute 'send' on 'WebSocket': Still in CONNECTING state.", "InvalidStateError");
    const b = typeof d === "string" || d instanceof Blob || d instanceof ArrayBuffer || ArrayBuffer.isView(d) ? d : str(d), n = bytes(b);
    this.#left += n.length;
    if (this.#state === 1) $.socketSend(this.#id, typeof b === "string" ? b : n);
  }
  close(code, reason = "") {
    if (code !== undefined && code !== 1000 && !(code >= 3000 && code <= 4999)) throw new DOMException(`Failed to execute 'close' on 'WebSocket': The close code must be either 1000, or between 3000 and 4999. ${code} is neither.`, "InvalidAccessError");
    reason = str(reason);
    if ($.encode(reason).length > 123) throw new DOMException("Failed to execute 'close' on 'WebSocket': The close reason must not be greater than 123 UTF-8 bytes.", "SyntaxError");
    if (this.#state > 1) return;
    this.#state = 2;
    $.socketClose(this.#id, code ?? 0, reason);
  }
}
class EventSource extends EventTarget {
  #id = 0; #last = ""; #wait = 3000; #tries = 0; #timer = 0; #ever = false;
  constructor(u, o = {}) { super(); this.url = placed(u, "EventSource", ""); this.withCredentials = !!o.withCredentials; this.readyState = 0; this.#go(); }
  #end(why) { $.say(4, `EventSource ${this.url}: ${why}`); this.close(); simple(this, "error"); }
  #go() {
    const d = new TextDecoder(), origin = new URL(this.url).origin;
    let text = "", data = "", type = "", id = this.#last, cr = false;
    const line = (l) => {
      if (!l) {
        this.#last = id;
        if (data) fire(this, events.MessageEvent, type || "message", { data: data.slice(0, -1), origin, lastEventId: id });
        data = type = "";
        return;
      }
      const k = l.indexOf(":"), n = k < 0 ? l : l.slice(0, k), v = k < 0 ? "" : l.slice(k + 1).replace(/^ /, "");
      if (n === "data") data += v + "\n"; else if (n === "event") type = v; else if (n === "id") { if (!v.includes("\0")) id = v; } else if (n === "retry" && /^\d+$/.test(v)) this.#wait = +v;
    };
    const feed = (b) => {
      let s = d.decode(b, { stream: true });
      if (!s) return;
      if (cr && s[0] === "\n") s = s.slice(1);
      cr = s.endsWith("\r");
      const l = (text + s).split(/\r\n|\r|\n/);
      text = l.pop();
      for (const x of l) { if (this.readyState === 2) return; line(x); }
    };
    const again = () => {
      if (this.readyState === 2) return;
      if (++this.#tries >= 5 && !this.#ever) return this.#end("it can't be reached");
      this.readyState = 0;
      this.#timer = setTimeout(() => this.#go(), Math.min(60000, this.#wait * 2 ** Math.min(this.#tries - 1, 5)));
      simple(this, "error");
    };
    this.#id = $.events(this.url, `accept: text/event-stream\r\ncache-control: no-cache\r\n${this.#last ? `last-event-id: ${this.#last}\r\n` : ""}`, (status, head, body, why) => {
      if (this.readyState === 2) return;
      if (status === -1) return feed(body);
      if (status === -2 || !status) return again();
      const kind_ = (new Headers(headersOf(head)).get("content-type") ?? "").split(";")[0].trim().toLowerCase();
      if (status !== 200 || kind_ !== "text/event-stream") return this.#end(status !== 200 ? `the server answered with ${status}` : `the answer is of the type "${kind_}", not "text/event-stream"`);
      this.#ever = true; this.#tries = 0; this.readyState = 1;
      simple(this, "open");
      if (body) { feed(body); again(); }
    });
  }
  close() { this.readyState = 2; clearTimeout(this.#timer); $.unfetch(this.#id); }
}
const workers = new Map();
class Worker extends EventTarget {
  #id = 0;
  constructor(u, o = {}) {
    super();
    const a = placed(u, "Worker", "");
    if (!/^(blob|data):/.test(a) && new URL(a).origin !== location.origin) throw new DOMException(`Failed to construct 'Worker': Script at '${a}' cannot be accessed from origin '${location.origin}'.`, "SecurityError");
    this.#id = $.hire(a, o?.type === "module", str(o?.name ?? ""));
    if (this.#id) workers.set(this.#id, this); else setTimeout(() => simple(this, "error"), 0);
  }
  postMessage(d, o) { const m = pack(d, moved(o), this.#id); if (this.#id) $.post(this.#id, 0, m.words, m.bins); m.done(); }
  terminate() { if (this.#id) $.dismiss(this.#id); this.#id = 0; }
}
handlers(WebSocket.prototype, ["open", "message", "error", "close"]); handlers(EventSource.prototype, ["open", "message", "error"]); handlers(Worker.prototype, ["message", "messageerror", "error"]);
for (const [C, m] of [[WebSocket, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3 }], [EventSource, { CONNECTING: 0, OPEN: 1, CLOSED: 2 }]]) { def(C, m); def(C.prototype, m); }
class Notification extends EventTarget { constructor() { super(); missing("Notifications"); } static get permission() { return "denied"; } static requestPermission(f) { f?.("denied"); return Promise.resolve("denied"); } close() {} }
const came = (family = "") => new Promise((ok) => { let n = 0; const f = () => n++ && !$.fonts(family) ? ok() : setTimeout(f, 16); f(); });
class FontFace { constructor(family, src, o = {}) { this.family = family; this.src = src; this.o = o; this.status = "unloaded"; this.loaded = new Promise((ok, no) => { this.ok = ok; this.no = no; }); this.loaded.catch(() => {}); } load() { if (this.status === "unloaded") { this.status = "loading"; const n = $.element("style", 0); n.textContent = `@font-face{font-family:"${this.family}";src:${typeof this.src === "string" ? this.src : `url(data:font/ttf;base64,${$.base64(bytes(this.src))})`};${Object.entries(this.o).map(([k, v]) => `font-${kebab(k)}:${v}`).join(";")}}`; document.head.appendChild(n); came(this.family).then(() => { this.status = "loaded"; this.ok(this); }); } return this.loaded; } }
const fonts = Object.assign(new EventTarget(), { ready: null, status: "loaded", add(f) { f.load(); return this; }, load: (f) => came(str(f).replace(/^.*\d\S*\s+/, "").split(",")[0]).then(() => []), check: () => !$.fonts(""), forEach() {}, delete() {}, clear() {}, size: 0 });
Object.defineProperty(fonts, "ready", { get: () => came().then(() => fonts) });
const bringing = new WeakSet();
class DataTransfer {
  #m = new Map();
  constructor() { this.dropEffect = "none"; this.effectAllowed = "all"; this.files = $.fixed(FileList.prototype, []); }
  setData(t, v) { this.#m.set(this.#t(t), str(v)); } getData(t) { return this.#m.get(this.#t(t)) ?? ""; } clearData(t) { t === undefined ? this.#m.clear() : this.#m.delete(this.#t(t)); } get types() { return [...this.#m.keys(), ...(bringing.has(this) ? ["Files"] : [])]; } get items() { return [...[...this.files].map((f) => ({ kind: "file", type: f.type, getAsString() {}, getAsFile: () => f })), ...[...this.#m].map(([type, v]) => ({ kind: "string", type, getAsString: (f) => f(v), getAsFile: () => null }))]; } setDragImage() {}
  #t(t) { t = str(t).toLowerCase(); return t === "text" ? "text/plain" : t === "url" ? "text/uri-list" : t; }
}
// Ports whose other end is in a worker, or in the page of this worker, by
// "who:number"; messages for them are numbered by the one who gave the end away.
const doors = new Map();
let door = W === null && !OUTER ? 2 : 3;
/** As soon as this script is done; other than a timer it never waits longer. */
const soon = (f) => $.timer(f, -1, false);
class MessagePort extends EventTarget {
  #q = []; #other = null; #away = null; #gone = false;
  static pair(a, b) { a.#other = b; b.#other = a; }
  static give(p, m) { if (p.#q) p.#q.push(m); else fire(p, events.MessageEvent, "message", m); }
  /** Gives an end away to another thread; its number there. */
  static send(p, peer) {
    if (p.#away || p.#gone) throw new DOMException("A MessagePort that came from another thread can't be passed on in this viewer.", "DataCloneError");
    const n = (door += 2), o = p.#other;
    p.#gone = true; p.#other = null;
    if (o) { o.#other = null; o.#away = [peer, n]; doors.set(`${peer}:${n}`, o); }
    return n;
  }
  static come(peer, n) { const p = new MessagePort(); p.#away = [peer, n]; doors.set(`${peer}:${n}`, p); return p; }
  postMessage(d, o) {
    const move = moved(o);
    if (this.#away) { const m = pack(d, move, this.#away[0]); $.post(this.#away[0], this.#away[1], m.words, m.bins); return m.done(); }
    const to = this.#other, m = { data: structuredClone(d, { transfer: move }), ports: move.filter((x) => x instanceof MessagePort) };
    if (to) soon(() => MessagePort.give(to, m));
  }
  start() { const q = this.#q; this.#q = null; for (const m of q ?? []) soon(() => MessagePort.give(this, m)); }
  close() { if (this.#away) doors.delete(this.#away.join(":")); if (this.#other) this.#other.#other = null; this.#other = this.#away = null; }
}
handlers(MessagePort.prototype, ["message", "messageerror"]);
{ const d = Object.getOwnPropertyDescriptor(MessagePort.prototype, "onmessage"); Object.defineProperty(MessagePort.prototype, "onmessage", { ...d, set(f) { d.set.call(this, f); this.start(); } }); }
class MessageChannel { constructor() { this.port1 = new MessagePort(); this.port2 = new MessagePort(); MessagePort.pair(this.port1, this.port2); } }
const channels = new Map();
class BroadcastChannel extends EventTarget { constructor(n) { super(); this.name = n; if (!channels.has(n)) channels.set(n, new Set()); channels.get(n).add(this); } postMessage(d) { for (const c of channels.get(this.name)) if (c !== this) setTimeout(() => fire(c, events.MessageEvent, "message", { data: structuredClone(d) }), 0); } close() { channels.get(this.name).delete(this); } }
handlers(BroadcastChannel.prototype, ["message"]);
const speech = { speak(u) { missing("Speech"); setTimeout(() => simple(u, "end"), 0); }, cancel() {}, pause() {}, resume() {}, getVoices: () => [], speaking: false, pending: false, paused: false, addEventListener() {} };
class SpeechSynthesisUtterance extends EventTarget { constructor(t = "") { super(); this.text = t; this.rate = 1; this.pitch = 1; this.volume = 1; this.lang = ""; this.voice = null; } }
handlers(SpeechSynthesisUtterance.prototype, ["end", "start", "error", "boundary"]);

show({
  Window, Node, CharacterData, Text, Comment, DocumentType, DocumentFragment, ShadowRoot, Element, HTMLElement, SVGElement, SVGGraphicsElement, SVGGeometryElement, SVGSVGElement, MathMLElement, Document, HTMLDocument, DOMParser, XMLSerializer, TreeWalker, NodeFilter, Attr,
  NodeList, RadioNodeList, HTMLCollection, HTMLOptionsCollection, HTMLFormControlsCollection, DOMTokenList, DOMRect, DOMRectReadOnly, DOMPoint, DOMPointReadOnly, DOMMatrix, DOMMatrixReadOnly, SVGMatrix: DOMMatrix, WebKitCSSMatrix: DOMMatrix, CSSStyleDeclaration, CSSStyleSheet, CSSRule, StyleSheet: CSSStyleSheet, CSS, MediaQueryList, Animation, Range, Selection,
  MutationObserver, ResizeObserver, IntersectionObserver, customElements, URL, URLSearchParams, webkitURL: URL, Blob, File, FileList, FileReader, TextEncoder, TextDecoder, TextDecoderStream, TextEncoderStream, ReadableStream, WritableStream, TransformStream, btoa, atob, crypto, structuredClone, AbortController, AbortSignal, Headers, Request, Response, fetch, XMLHttpRequest, FormData, Storage,
  CanvasRenderingContext2D, CanvasGradient, CanvasPattern, ImageData, Path2D, OffscreenCanvas, createImageBitmap, ...noise.classes, performance, PerformanceEntry, PerformanceMark, PerformanceMeasure, PerformanceNavigationTiming, PerformanceObserver, navigator, ClipboardItem, WebSocket, EventSource, Worker, Notification, FontFace, DataTransfer, MessageChannel, MessagePort, BroadcastChannel, speechSynthesis: speech, SpeechSynthesisUtterance, history, console,
  Image: function Image(w, h) { const i = $.element("img", 0); if (w !== undefined) i.width = w; if (h !== undefined) i.height = h; return i; },
  Audio: function Audio(s) { const a = $.element("audio", 0); if (s !== undefined) a.src = s; return a; },
  Option: function Option(t = "", v, d, s) { const o = $.element("option", 0); o.textContent = t; if (v !== undefined) o.value = v; if (d) o.setAttribute("selected", ""); if (s) o.selected = true; return o; },
  setTimeout: (f, ms, ...a) => timer(f, ms, a, false), setInterval: (f, ms, ...a) => timer(f, ms, a, true), clearTimeout: (i) => $.untimer(i), clearInterval: (i) => $.untimer(i),
  requestAnimationFrame: (f) => $.raf(f), cancelAnimationFrame: (i) => $.unraf(i), requestIdleCallback: (f, o) => { const asked = $.now(); return timer(() => { const t = $.now(); f({ didTimeout: o?.timeout > 0 && t - asked >= o.timeout, timeRemaining: () => Math.max(0, 50 - ($.now() - t)) }); }, 1, [], false); }, cancelIdleCallback: (i) => $.untimer(i),
  queueMicrotask: (f) => { Promise.resolve().then(() => { try { f(); } catch (e) { report(e); } }); }, reportError: report,
  alert: (m = "") => { $.dialog(0, str(m), ""); }, confirm: (m = "") => $.dialog(1, str(m), "") !== null, prompt: (m = "", d = "") => $.dialog(2, str(m), str(d)), print: () => { $.print(); },
  getComputedStyle: (n, p) => { if (!(n instanceof Element)) throw new TypeError("Failed to execute 'getComputedStyle' on 'Window': parameter 1 is not of type 'Element'."); return $.computed(n, p ? str(p) : ""); },
  matchMedia: (q) => { const m = new MediaQueryList(str(q)); queries.push(m); return m; }, getSelection: () => selection,
  scrollTo: (x, y) => (typeof x === "object" ? $.scrollTo(null, x.left, x.top, x.behavior === "smooth") : $.scrollTo(null, +x || 0, +y || 0, false)), scroll: (x, y) => window.scrollTo(x, y),
  scrollBy: (x, y) => { const o = typeof x === "object" ? x : { left: x, top: y }; window.scrollTo({ left: $.scroll(0) + (o.left ?? 0), top: $.scroll(1) + (o.top ?? 0), behavior: o.behavior }); },
  open: (u = "", name = "_blank") => { if (u) aim(name || "_blank", $.join(str(u)) ?? ""); return null; }, close() {}, stop() {}, focus() {}, blur() {}, moveTo() {}, resizeTo() {}, find: () => false,
  postMessage: (d, o, l) => { const move = l ? [...l] : moved(o), data = structuredClone(d, { transfer: move }); soon(() => fire(window, events.MessageEvent, "message", { data, origin: $.origin(), source: window, ports: move.filter((x) => x instanceof MessagePort) })); },
  isSecureContext: noise.secure, crossOriginIsolated: false, origin: $.origin(), name: OUTER?.[0] ?? "", status: "", closed: false, length: 0, opener: null, frameElement: null, event: undefined, external: {},
  screen: { get width() { return innerWidth; }, get height() { return innerHeight; }, get availWidth() { return innerWidth; }, get availHeight() { return innerHeight; }, colorDepth: 24, pixelDepth: 24, orientation: { type: "landscape-primary", angle: 0, addEventListener() {} } },
  visualViewport: Object.defineProperties(new EventTarget(), { width: { get: () => innerWidth }, height: { get: () => innerHeight }, scale: { value: 1 }, offsetLeft: { value: 0 }, offsetTop: { value: 0 }, pageLeft: { get: () => scrollX }, pageTop: { get: () => scrollY } }),
});
if (W === null) for (const [i, k] of ["localStorage", "sessionStorage"].entries()) {
  if (OUTER?.[1]) Object.defineProperty(window, k, { get() { throw new DOMException(`Failed to read the '${k}' property from 'Window': The document is sandboxed and lacks the 'allow-same-origin' flag.`, "SecurityError"); }, configurable: true, enumerable: true });
  else show({ [k]: storage(i) });
}
if (W !== null) {
  // (what stands above may need them while it is set up)
  for (const k of shown) if (!forWorker.has(k)) delete window[k];
  class WorkerGlobalScope extends EventTarget {}
  class DedicatedWorkerGlobalScope extends WorkerGlobalScope {}
  Object.setPrototypeOf(window, DedicatedWorkerGlobalScope.prototype);
  handlers(window, ["message", "messageerror", "error", "unhandledrejection", "rejectionhandled", "online", "offline"]);
  for (const k of ["clipboard", "geolocation", "plugins", "mimeTypes", "maxTouchPoints", "vibrate", "mediaDevices", "serviceWorker"]) delete navigator[k];
  const own = {
    WorkerGlobalScope, DedicatedWorkerGlobalScope, self: window, name: W, location,
    postMessage(d, o) { const m = pack(d, moved(o), 0); $.post(0, 0, m.words, m.bins); m.done(); },
    close() { $.leave(); },
    importScripts(...l) { for (const u of l.map((x) => placed(x, "importScripts", ""))) $.bring(u); },
  };
  for (const k in own) Object.defineProperty(window, k, { value: own[k], writable: true, configurable: true, enumerable: true });
}
const live = (k, get) => W === null && Object.defineProperty(window, k, { get, set(v) { Object.defineProperty(window, k, { value: v, writable: true, configurable: true }); }, configurable: true, enumerable: true });
live("innerWidth", () => $.view(0)); live("innerHeight", () => $.view(1)); live("outerWidth", () => $.view(0)); live("outerHeight", () => $.view(1)); live("devicePixelRatio", () => $.view(2));
for (const k of ["scrollX", "pageXOffset"]) live(k, () => $.scroll(0)); for (const k of ["scrollY", "pageYOffset"]) live(k, () => $.scroll(1));
for (const k of ["screenX", "screenY", "screenLeft", "screenTop"]) live(k, () => 0);
if (W === null) for (const k of ["window", "self", "top", "parent", "frames"]) Object.defineProperty(window, k, { value: window, configurable: k !== "window", writable: k !== "window", enumerable: true });
if (OUTER) {
  // The page around this one; the one around all is another only when that one is inside, too.
  const post = (t) => stranger(0, (u) => $.lift(u, null, t), () => false, true);
  window.parent = post(false);
  window.top = OUTER[2] ? post(true) : window.parent;
  if (OUTER[2]) window.top.postMessage = () => missing("A message to the page around the page around this one");
  window.parent.parent = window.parent.top = window.top.top = window.top.parent = window.top;
  delete navigator.clipboard;
}
if (W === null) Object.defineProperty(window, "location", { get: () => location, set: (v) => { location.href = v; }, enumerable: true });
if (W === null) Object.defineProperty(window, "document", { get: () => document, enumerable: true });

/** The class of something there is only one of; what it can do stands on the prototype, where pages look for it and change it. */
const one = (name, o, base = Object, own = false) => {
  const C = { [name]: class extends base { constructor() { super(); illegal(); } get [Symbol.toStringTag]() { return name; } } }[name];
  if (!own) for (const k of Object.keys(o)) { const d = Object.getOwnPropertyDescriptor(o, k); if (d.configurable && (d.get || typeof d.value === "function")) { delete o[k]; Object.defineProperty(C.prototype, k, d); } }
  Object.setPrototypeOf(o, C.prototype);
  Object.defineProperty(window, name, { value: C, writable: true, configurable: true });
};
one("Performance", performance, EventTarget); one("Crypto", crypto); one(W === null ? "Navigator" : "WorkerNavigator", navigator); one(W === null ? "Location" : "WorkerLocation", location, Object, true);
if (W === null) { one("History", history); one("Screen", window.screen, EventTarget); one("CustomElementRegistry", customElements); one("DOMImplementation", implementation); one("PerformanceTiming", timing, Object, true); }

// ── Said by the engine ──
const mouse = { button: 0, buttons: 0 };
let drag = null, down = null, held = null;
const at2 = (x, y, m, o) => ({ bubbles: true, cancelable: true, composed: true, view: window, clientX: x, clientY: y, screenX: x, screenY: y, ctrlKey: !!(m & 1), shiftKey: !!(m & 2), altKey: !!(m & 4), metaKey: !!(m & 8), ...o });
let last = [0, 0], lastOver = null;
const pair = (t, name, o, pointer = "pointer" + name, mouse_ = "mouse" + name) => { const a = fire(t, PointerEvent, pointer, { ...o, pressure: o.buttons ? 0.5 : 0 }); return fire(t, MouseEvent, mouse_, o) && a; };
const over = (n, o) => {
  const was = lastOver?.isConnected ? lastOver : null;
  if (was === n) return;
  lastOver = n;
  const line = (x) => { const l = []; for (; x; x = $.above(x)) if (x instanceof Element) l.push(x); return l; }, a = line(was), b = line(n), same = new Set(a.filter((x) => b.includes(x)));
  if (was) { pair(was, "out", { ...o, relatedTarget: n }); for (const x of a) if (!same.has(x)) pair(x, "leave", { ...o, bubbles: false, cancelable: false, relatedTarget: n }); }
  if (n) { pair(n, "over", { ...o, relatedTarget: was }); for (const x of b.reverse()) if (!same.has(x)) pair(x, "enter", { ...o, bubbles: false, cancelable: false, relatedTarget: was }); }
};
const dragging = (type, t, o, may = true) => fire(t, DragEvent, type, { ...o, cancelable: may, dataTransfer: (drag ?? held).data });
return {
  classes, svgs, HTMLElement, HTMLUnknownElement: Unknown, SVGElement, MathMLElement, Text, Comment, DocumentType, DocumentFragment, ShadowRoot, HTMLDocument, Node, Element, CharacterData, CanvasRenderingContext2D, CSSStyleDeclaration, change,
  /** kind: 0 move, 1 down, 2 up, 3 click, 4 double click, 5 right click, 6 left the window; true: the page did not object. */
  mouse(what, n, x, y, button, buttons, m, detail) {
    const o = at2(x, y, m, { button, buttons, detail, movementX: x - last[0], movementY: y - last[1] });
    if (what === 6) { over(null, o); return true; }
    if (!n) return true;
    if (what === 0) {
      last = [x, y];
      if (drag) {
        dragging("drag", drag.from, o);
        if (drag.over !== n) { if (drag.over?.isConnected) dragging("dragleave", drag.over, { ...o, relatedTarget: n }, false); drag.over = n; dragging("dragenter", n, o); }
        drag.data.dropEffect = drag.data.effectAllowed === "move" ? "move" : drag.data.effectAllowed === "copy" ? "copy" : "none";
        drag.ok = !dragging("dragover", n, o);
        return drag.ok;
      }
      over(n, o);
      if (down && buttons & 1 && Math.hypot(x - down.x, y - down.y) > 4) {
        const from = down.n; down = null;
        drag = { from, data: new DataTransfer(), over: null, ok: false };
        if (!dragging("dragstart", from, o)) drag = null; else { $.dragging(from); return true; }
      }
      return pair(n, "move", o);
    }
    if (what === 1) {
      let d = n;
      while (d instanceof Element && d.getAttribute("draggable") !== "true") d = d.parentNode;
      down = button === 0 && d instanceof Element && !/^(input|textarea|select)$/.test($.tag(n)) ? { n: d, x, y } : null;
      if (pop.size) for (const p of [...pop]) if (p.popover !== "manual" && !p.contains(n) && !n.closest?.("[popovertarget]")) p.hidePopover();
      return pair(n, "down", o);
    }
    if (what === 2) {
      down = null;
      if (drag) { const { from, ok, over } = drag; if (ok && over?.isConnected) dragging("drop", over, o); else drag.data.dropEffect = "none"; if (from.isConnected) dragging("dragend", from, o, false); drag = null; $.dragging(null); return false; }
      return pair(n, "up", o);
    }
    if (what === 3) {
      const ok = fire(n, PointerEvent, button ? "auxclick" : "click", o);
      // The middle button opens a link beside this page.
      if (ok && button === 1) {
        let a = n;
        while (a && !(a instanceof Element && /^(a|area)$/.test($.tag(a)) && a.hasAttribute("href"))) a = $.above(a);
        if (a && !/^\s*(javascript:|#?\s*$)/i.test(a.getAttribute("href"))) $.go($.join(a.getAttribute("href")) ?? "", 1);
      }
      return ok;
    }
    return fire(n, MouseEvent, what === 4 ? "dblclick" : "contextmenu", o);
  },
  wheel(n, x, y, dx, dy, m) { return fire(n, WheelEvent, "wheel", at2(x, y, m, { deltaX: dx, deltaY: dy })); },
  key(what, n, key, code, m, repeat) {
    const o = at2(0, 0, m, { key, code, repeat });
    const go = fire(n, KeyboardEvent, what ? "keyup" : "keydown", o);
    if (!what && go && (key.length === 1 || key === "Enter") && !(m & (MAC ? 9 : 1))) return fire(n, KeyboardEvent, "keypress", o);
    if (!what && go && key === "Escape") { for (const p of [...pop]) if (p.popover !== "manual") p.hidePopover(); const d = $.all(document, "dialog[open]").filter((d) => $.isModal(d)).at(-1); if (d && simple(d, "cancel", { cancelable: true })) d.close(); }
    return go;
  },
  /** Files from outside. what: 0 over the page, 1 gone, 2 let go; true: the page takes them there. */
  drop(what, n, x, y, m, l) {
    const o = at2(x, y, m, {});
    if (drag) return false;
    if (!n) { if (held?.over?.isConnected) dragging("dragleave", held.over, o, false); held = null; return false; }
    if (!held) { held = { data: new DataTransfer(), over: null }; bringing.add(held.data); }
    if (held.over !== n) { if (held.over?.isConnected) dragging("dragleave", held.over, { ...o, relatedTarget: n }, false); held.over = n; dragging("dragenter", n, o); }
    held.data.dropEffect = "copy";
    const ok = !dragging("dragover", n, o);
    if (what === 0) return ok;
    if (ok) { held.data.files = $.fixed(FileList.prototype, l.map(([name, type, b]) => new File([b], name, { type }))); dragging("drop", n, o); } else dragging("dragleave", n, o, false);
    held = null;
    return ok;
  },
  input(n, before, type, data) { return fire(n, InputEvent, before ? "beforeinput" : "input", { bubbles: true, cancelable: before, composed: true, inputType: type, data }); },
  changed: (n) => simple(n, "change", { bubbles: true }), both: changed,
  focus(out, into) { if (out) { fire(out, FocusEvent, "blur", { relatedTarget: into }); fire(out, FocusEvent, "focusout", { bubbles: true, relatedTarget: into }); } if (into) { fire(into, FocusEvent, "focus", { relatedTarget: out }); fire(into, FocusEvent, "focusin", { bubbles: true, relatedTarget: out }); } },
  simple: (t, type, bubbles, cancelable) => simple(t ?? window, type, { bubbles, cancelable }),
  click: (n) => n.click(), submit: (f, by) => (by ? by.click() : f.requestSubmit()),
  moved: (n, type, name, time) => fire(n, type.startsWith("t") ? events.TransitionEvent : events.AnimationEvent, type, { bubbles: true, propertyName: name, animationName: name, elapsedTime: time }),
  error: (message, filename, lineno, colno, error) => fire(window, events.ErrorEvent, "error", { cancelable: true, message, filename, lineno, colno, error }),
  rejected: (promise, reason) => fire(window, events.PromiseRejectionEvent, "unhandledrejection", { cancelable: true, promise, reason }),
  resized() { simple(window, "resize"); simple(window.visualViewport, "resize"); for (const q of queries) q.again(); },
  look() { let any = false; for (const o of [...sized]) any = o.look() || any; for (const o of [...seen]) o.look(); return any; },
  watching: () => sized.size + seen.size > 0,
  blob: (u) => blobs.get(u)?.[B] ?? null, toHash,
  files(n, l) { n.files = $.fixed(FileList.prototype, l.map(([name, type, b]) => new File([b], name, { type }))); changed(n); },
  paste(n, text) { const d = new DataTransfer(); d.setData("text", text); return fire(n, events.ClipboardEvent, "paste", { bubbles: true, cancelable: true, clipboardData: d }); },
  copied(id, yes) { const f = clips.get(id); clips.delete(id); f?.(yes); },
  /** A message from another thread. */
  letter(peer, port, words, bins, origin) {
    const m = unpack(words, bins, peer);
    if (port) { const p = doors.get(`${peer}:${port}`); if (p) MessagePort.give(p, m); return; }
    const t = W === null ? workers.get(peer) : window;
    if (t) fire(t, events.MessageEvent, "message", m); else fire(window, events.MessageEvent, "message", { ...m, origin, source: peer ? windowOf(peer) : window.parent });
  },
  /** Something in a worker went wrong; without words: it is over. */
  worker(id, message, filename, lineno, colno) {
    if (message !== null) { const w = workers.get(id); if (w) fire(w, events.ErrorEvent, "error", { cancelable: true, message, filename, lineno, colno }); return; }
    workers.delete(id);
    for (const k of [...doors.keys()]) if (k.startsWith(id + ":")) doors.delete(k);
  },
  stored: (which) => stores[which](), cookies: readCookies, ...noise.hooks,
  copy(n, cut) { const d = new DataTransfer(); return fire(n, events.ClipboardEvent, cut ? "cut" : "copy", { bubbles: true, cancelable: true, clipboardData: d }) ? null : d.getData("text"); },
};
})

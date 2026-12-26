// The parts of the standard library that need no speed.
(function (g) {
"use strict";
const def = (o, methods) => {
  for (const k of Reflect.ownKeys(methods)) {
    const d = Object.getOwnPropertyDescriptor(methods, k);
    d.enumerable = false;
    Object.defineProperty(o, k, d);
  }
};
const callable = (f) => {
  if (typeof f !== "function") throw new TypeError(`${typeof f === "object" ? "#<Object>" : String(f)} is not a function`);
  return f;
};

// ── Promise ──
const P = Promise;
def(P.prototype, {
  catch(f) { return this.then(undefined, f); },
  finally(f) {
    if (typeof f !== "function") return this.then(f, f);
    return this.then((v) => P.resolve(f()).then(() => v), (e) => P.resolve(f()).then(() => { throw e; }));
  },
});
const gather = (C, list, each) => new C((ok, bad) => {
  let left = 1, i = 0;
  const out = [], done = () => { if (--left === 0) ok(out); };
  for (const p of list) {
    const k = i++;
    left++;
    out[k] = undefined;
    each(C.resolve(p), (v) => { out[k] = v; done(); }, bad);
  }
  done();
});
def(P, {
  all(list) { return gather(this, list, (p, ok, bad) => p.then(ok, bad)); },
  allSettled(list) {
    return gather(this, list, (p, ok) => p.then((value) => ok({ status: "fulfilled", value }), (reason) => ok({ status: "rejected", reason })));
  },
  race(list) { return new this((ok, bad) => { for (const p of list) this.resolve(p).then(ok, bad); }); },
  any(list) {
    return new this((ok, bad) => {
      gather(P, list, (p, fail) => p.then(ok, fail)).then((e) => bad(new AggregateError(e, "All promises were rejected")), bad);
    });
  },
  withResolvers() {
    let resolve, reject;
    const promise = new this((a, b) => { resolve = a; reject = b; });
    return { promise, resolve, reject };
  },
  try(f, ...args) { return new this((ok) => ok(f(...args))); },
  get [Symbol.species]() { return this; },
});

// ── Iterators ──
const IP = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
function Iterator() {
  if (new.target === undefined || new.target === Iterator) throw new TypeError("Abstract class Iterator not directly constructable");
}
Object.defineProperty(Iterator, "prototype", { value: IP, writable: false });
def(IP, { constructor: Iterator });
def(g, { Iterator });
const again = (it) => ({ [Symbol.iterator]: () => it });
def(IP, {
  *map(f) { let i = 0; callable(f); for (const v of again(this)) yield f(v, i++); },
  *filter(f) { let i = 0; callable(f); for (const v of again(this)) if (f(v, i++)) yield v; },
  *take(n) { if (n > 0) for (const v of again(this)) { yield v; if (--n <= 0) break; } },
  *drop(n) { for (const v of again(this)) if (n > 0) n--; else yield v; },
  *flatMap(f) { let i = 0; callable(f); for (const v of again(this)) yield* f(v, i++); },
  reduce(f, ...init) {
    let has = init.length > 0, acc = init[0], i = 0;
    callable(f);
    for (const v of again(this)) { if (has) acc = f(acc, v, i); else { acc = v; has = true; } i++; }
    if (!has) throw new TypeError("Reduce of a done iterator with no initial value");
    return acc;
  },
  toArray() { return [...again(this)]; },
  forEach(f) { let i = 0; callable(f); for (const v of again(this)) f(v, i++); },
  some(f) { let i = 0; callable(f); for (const v of again(this)) if (f(v, i++)) return true; return false; },
  every(f) { let i = 0; callable(f); for (const v of again(this)) if (!f(v, i++)) return false; return true; },
  find(f) { let i = 0; callable(f); for (const v of again(this)) if (f(v, i++)) return v; },
});
def(Iterator, {
  from(x) {
    const it = x[Symbol.iterator] ? x[Symbol.iterator]() : x;
    if (it instanceof Iterator) return it;
    return (function* () { yield* again(it); })();
  },
});

// ── Grouping, sets, arrays ──
def(Object, {
  groupBy(list, f) {
    const o = Object.create(null);
    let i = 0;
    for (const v of list) { const k = f(v, i++); (o[k] ??= []).push(v); }
    return o;
  },
});
def(Map, {
  groupBy(list, f) {
    const m = new Map();
    let i = 0;
    for (const v of list) { const k = f(v, i++); if (m.has(k)) m.get(k).push(v); else m.set(k, [v]); }
    return m;
  },
});
for (const C of [Map, Set, Array, ArrayBuffer]) def(C, { get [Symbol.species]() { return this; } });
def(Set.prototype, {
  union(o) { const r = new Set(this); for (const v of again(o.keys())) r.add(v); return r; },
  intersection(o) { const r = new Set(); for (const v of this) if (o.has(v)) r.add(v); return r; },
  difference(o) { const r = new Set(); for (const v of this) if (!o.has(v)) r.add(v); return r; },
  symmetricDifference(o) { const r = new Set(this); for (const v of again(o.keys())) if (this.has(v)) r.delete(v); else r.add(v); return r; },
  isSubsetOf(o) { for (const v of this) if (!o.has(v)) return false; return true; },
  isSupersetOf(o) { for (const v of again(o.keys())) if (!this.has(v)) return false; return true; },
  isDisjointFrom(o) { for (const v of this) if (o.has(v)) return false; return true; },
});
def(Array, {
  async fromAsync(list, f, self) {
    const out = [];
    let i = 0;
    if (list[Symbol.asyncIterator] || list[Symbol.iterator]) for await (const v of list) out.push(f ? await f.call(self, v, i++) : v);
    else for (; i < list.length; i++) { const v = await list[i]; out.push(f ? await f.call(self, v, i) : v); }
    return out;
  },
});
Object.defineProperty(Array.prototype, Symbol.unscopables, {
  configurable: true,
  value: Object.assign(Object.create(null), { at: true, copyWithin: true, entries: true, fill: true, find: true, findIndex: true, findLast: true, findLastIndex: true, flat: true, flatMap: true, includes: true, keys: true, toReversed: true, toSorted: true, toSpliced: true, values: true }),
});

// ── Typed arrays: what Array does, on their elements ──
const TA = Object.getPrototypeOf(Uint8Array), TP = TA.prototype, AP = Array.prototype;
for (const n of ["at", "every", "some", "forEach", "find", "findIndex", "findLast", "findLastIndex", "includes", "indexOf", "lastIndexOf", "join", "reduce", "reduceRight", "reverse", "copyWithin", "keys", "entries", "values", "toString"])
  def(TP, { [n]: AP[n] });
def(TP, {
  [Symbol.iterator]: AP.values,
  map(f, self) { const r = new this.constructor(this.length); for (let i = 0; i < r.length; i++) r[i] = f.call(self, this[i], i, this); return r; },
  filter(f, self) { return new this.constructor(AP.filter.call(this, f, self)); },
  toReversed() { return new this.constructor(this).reverse(); },
  toSorted(f) { return new this.constructor(this).sort(f); },
  with(i, v) { const r = new this.constructor(this); r[i < 0 ? i + r.length : i] = v; return r; },
  toLocaleString(...a) { return AP.map.call(this, (v) => v.toLocaleString(...a)).join(","); },
});
def(TA, {
  from(list, f, self) { return new this(Array.from(list, f, self)); },
  of(...v) { return new this(v); },
});

// ── References: they hold on, which the standard allows ──
class WeakRef {
  #o;
  constructor(o) { if (Object(o) !== o) throw new TypeError("WeakRef: target must be an object"); this.#o = o; }
  deref() { return this.#o; }
}
class FinalizationRegistry {
  constructor(f) { callable(f); }
  register() {}
  unregister() { return false; }
}
def(g, { WeakRef, FinalizationRegistry });
for (const C of [WeakRef, FinalizationRegistry]) Object.defineProperty(C.prototype, Symbol.toStringTag, { value: C.name, configurable: true });

// ── Intl: English, and the number and date forms of a few more ──
const forms = {
  // group, decimal, currency behind, order of dates, their separator, 24 hours
  en: [",", ".", 0, "mdy", "/", 0], "en-GB": [",", ".", 0, "dmy", "/", 1], "en-IN": [",", ".", 0, "dmy", "/", 0], "en-CA": [",", ".", 0, "ymd", "-", 0],
  de: [".", ",", 1, "dmy", ".", 1], fr: ["\u202f", ",", 1, "dmy", "/", 1], es: [".", ",", 1, "dmy", "/", 1], it: [".", ",", 1, "dmy", "/", 1],
  pt: [".", ",", 0, "dmy", "/", 1], nl: [".", ",", 0, "dmy", "-", 1], ru: ["\u00a0", ",", 1, "dmy", ".", 1], uk: ["\u00a0", ",", 1, "dmy", ".", 1],
  pl: ["\u00a0", ",", 1, "dmy", ".", 1], sv: ["\u00a0", ",", 1, "ymd", "-", 1], he: [",", ".", 1, "dmy", ".", 1], ar: [",", ".", 1, "dmy", "/", 0],
  tr: [".", ",", 0, "dmy", ".", 1], ja: [",", ".", 0, "ymd", "/", 1], zh: [",", ".", 0, "ymd", "/", 1], ko: [",", ".", 0, "ymd", ". ", 0], hi: [",", ".", 0, "dmy", "/", 0],
};
const localeOf = (l) => {
  if (Array.isArray(l)) l = l[0];
  if (l === undefined || l === null || l === "default") return "en-US";
  l = String(l);
  if (!/^[A-Za-z]{2,8}([-_][A-Za-z0-9]{1,8})*$/.test(l)) throw new RangeError("Incorrect locale information provided");
  return l;
};
const formOf = (l) => forms[l] || forms[l.split("-")[0]] || forms.en;
const signs = { USD: "$", EUR: "€", GBP: "£", JPY: "¥", ILS: "₪", INR: "₹", KRW: "₩", CNY: "CN¥", BRL: "R$", CAD: "CA$", AUD: "A$", MXN: "MX$", NZD: "NZ$", HKD: "HK$", TWD: "NT$", VND: "₫", UAH: "₴", PHP: "₱" };
const whole = { JPY: 1, KRW: 1, VND: 1, CLP: 1, ISK: 1 };
const units = { kilobyte: "kB", megabyte: "MB", gigabyte: "GB", byte: "byte", kilometer: "km", meter: "m", centimeter: "cm", mile: "mi", kilogram: "kg", gram: "g", pound: "lb", liter: "L", celsius: "°C", fahrenheit: "°F", percent: "%", second: "sec", minute: "min", hour: "hr", day: "day", "kilometer-per-hour": "km/h", "mile-per-hour": "mph" };
const group = (s, sep, indian, min) => {
  if (s.length < 3 + (min || 1)) return s;
  let out = s.slice(-3), rest = s.slice(0, -3);
  const n = indian ? 2 : 3;
  while (rest) { out = rest.slice(-n) + sep + out; rest = rest.slice(0, -n); }
  return out;
};
class NumberFormat {
  #o; #l; #f;
  constructor(l, o = {}) {
    if (!new.target) return new NumberFormat(l, o);
    this.#l = localeOf(l);
    this.#f = formOf(this.#l);
    o = { style: "decimal", notation: "standard", ...o };
    if (o.style === "currency" && !o.currency) throw new TypeError("Currency code is required with currency style.");
    if (o.currency) o.currency = String(o.currency).toUpperCase();
    const money = o.style === "currency";
    const d = money ? (whole[o.currency] ? 0 : 2) : 0;
    const compact = o.notation === "compact";
    let min = o.minimumFractionDigits, max = o.maximumFractionDigits;
    if (max !== undefined && (max < 0 || max > 100)) throw new RangeError("maximumFractionDigits value is out of range.");
    if (min === undefined) min = Math.min(compact ? 0 : d, max ?? 100);
    if (max === undefined) max = Math.max(min, money ? d : o.style === "percent" ? 0 : 3);
    if (min > max) throw new RangeError("maximumFractionDigits value is out of range.");
    o.minimumFractionDigits = min;
    o.maximumFractionDigits = max;
    this.#o = o;
    this.format = (v) => this.formatToParts(v).map((p) => p.value).join("");
  }
  formatToParts(v) {
    const o = this.#o, [sep, point, behind] = this.#f, parts = [];
    let x = typeof v === "bigint" ? v : Number(v);
    const neg = x < 0 || Object.is(x, -0);
    if (neg) x = -x;
    if (o.style === "percent") x = typeof x === "bigint" ? x * 100n : x * 100;
    let tail = "", min = o.minimumFractionDigits, max = o.maximumFractionDigits, s;
    if (o.notation === "compact" && x >= 1000) {
      const names = o.compactDisplay === "long" ? [" thousand", " million", " billion", " trillion"] : ["K", "M", "B", "T"];
      let i = 0;
      x = Number(x) / 1000;
      while (i < 3 && Number(x.toPrecision(3)) >= 1000) { x /= 1000; i++; }
      tail = names[i];
      if (this.#o.maximumFractionDigits >= 2 || max === 3) { max = x < 100 && Math.round(x * 10) < 1000 && x < 10 ? 1 : 0; min = 0; }
    } else if (o.notation === "compact" && max === 3) max = x < 100 ? 1 : 0;
    if (typeof x === "bigint") s = x.toString() + (min ? "." + "0".repeat(min) : "");
    else if (x !== x) s = "NaN";
    else if (x === Infinity) s = "∞";
    else if (o.maximumSignificantDigits || o.minimumSignificantDigits) {
      s = x === 0 ? "0" : Number(x.toPrecision(o.maximumSignificantDigits || 21)).toString();
      if (s.includes("e")) s = BigInt(Number(s)).toString();
      const want = o.minimumSignificantDigits || 1, have = s.replace(/^0\.0*|\./g, "").length;
      if (have < want) s += (s.includes(".") ? "" : ".") + "0".repeat(want - have);
    } else {
      s = x.toFixed(Math.min(max, 100));
      if (s.includes("e")) s = BigInt(x).toString();
      // Halves go up as people write them: 1.005 is 1.01.
      if (max < 15) {
        const t = x.toString(), i = t.indexOf(".");
        if (i >= 0 && !t.includes("e") && t.length - i - 1 > max && t[i + 1 + max] === "5" && t.length === i + 2 + max && +s < x) s = (+s + 10 ** -max).toFixed(max);
      }
      if (max > min && s.includes(".")) {
        let end = s.length;
        while (end > s.length - (max - min) && s[end - 1] === "0") end--;
        s = s.slice(0, end);
        if (s.endsWith(".")) s = s.slice(0, -1);
      }
    }
    let [i, f] = s.split(".");
    if (o.minimumIntegerDigits) i = i.padStart(o.minimumIntegerDigits, "0");
    const zero = !/[1-9∞N]/.test(s);
    const sign = o.signDisplay || "auto";
    const mark = sign === "never" ? "" : neg && !(zero && (sign === "exceptZero" || sign === "negative")) ? "-" : sign === "always" || (sign === "exceptZero" && !zero) ? "+" : "";
    const acc = mark === "-" && o.currencySign === "accounting";
    if (acc) parts.push({ type: "literal", value: "(" }); else if (mark) parts.push({ type: mark === "-" ? "minusSign" : "plusSign", value: mark });
    let cur;
    if (o.style === "currency") cur = o.currencyDisplay === "code" ? o.currency + "\u00a0" : o.currencyDisplay === "name" ? "" : signs[o.currency] ?? o.currency + "\u00a0";
    if (o.style === "currency" && o.currency === "USD" && o.currencyDisplay === "narrowSymbol") cur = "$";
    if (cur && !behind) parts.push({ type: "currency", value: cur });
    const useGroup = o.useGrouping !== false && o.useGrouping !== "false" && /^\d+$/.test(i) && !(tail && i.length < 5);
    const chunks = (useGroup ? group(i, "\0", this.#l === "en-IN" || this.#l.startsWith("hi"), this.#l.startsWith("es") || this.#l.startsWith("pl") || this.#l.startsWith("pt-PT") ? 2 : 1) : i).split("\0");
    chunks.forEach((c, k) => { if (k) parts.push({ type: "group", value: sep }); parts.push({ type: i === "∞" ? "infinity" : i === "NaN" ? "nan" : "integer", value: c }); });
    if (f !== undefined) parts.push({ type: "decimal", value: point }, { type: "fraction", value: f });
    if (tail) parts.push({ type: "compact", value: tail });
    if (o.style === "percent") parts.push(...(behind && this.#l !== "he" ? [{ type: "literal", value: "\u00a0" }] : []), { type: "percentSign", value: "%" });
    if (cur && behind) parts.push({ type: "literal", value: "\u00a0" }, { type: "currency", value: cur.trim() });
    if (o.currencyDisplay === "name") parts.push({ type: "literal", value: " " }, { type: "currency", value: o.currency });
    if (o.style === "unit") {
      const u = units[o.unit] ?? o.unit;
      if (o.unitDisplay === "long") parts.push({ type: "literal", value: " " }, { type: "unit", value: o.unit + (i === "1" && f === undefined ? "" : "s") });
      else parts.push({ type: "literal", value: /^[°%]/.test(u) ? "" : " " }, { type: "unit", value: u });
    }
    if (acc) parts.push({ type: "literal", value: ")" });
    return parts;
  }
  resolvedOptions() { return { locale: this.#l, numberingSystem: "latn", useGrouping: "auto", ...this.#o }; }
  static supportedLocalesOf(l) { return [].concat(l ?? []); }
}
const months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"];
const days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const hebrewMonths = ["ינואר", "פברואר", "מרץ", "אפריל", "מאי", "יוני", "יולי", "אוגוסט", "ספטמבר", "אוקטובר", "נובמבר", "דצמבר"];
const hebrewDays = ["יום ראשון", "יום שני", "יום שלישי", "יום רביעי", "יום חמישי", "יום שישי", "שבת"];
const two = (n) => String(n).padStart(2, "0");
class DateTimeFormat {
  #o; #l; #f;
  constructor(l, o = {}, need = "date") {
    this.#l = localeOf(l);
    this.#f = formOf(this.#l);
    o = { ...o };
    const has = (...k) => k.some((n) => o[n] !== undefined);
    if (o.dateStyle || o.timeStyle) {
      const d = o.dateStyle, t = o.timeStyle;
      if (d) Object.assign(o, { full: { weekday: "long", year: "numeric", month: "long", day: "numeric" }, long: { year: "numeric", month: "long", day: "numeric" }, medium: { year: "numeric", month: "short", day: "numeric" }, short: { year: "2-digit", month: "numeric", day: "numeric" } }[d]);
      if (t) Object.assign(o, { hour: "numeric", minute: "2-digit" }, t === "short" ? {} : { second: "2-digit" });
    } else {
      const date = has("weekday", "year", "month", "day"), time = has("hour", "minute", "second", "dayPeriod", "fractionalSecondDigits");
      if (need !== "time" && !(date || time) || need === "all" && !(date || time) || need === "date!" && !date) Object.assign(o, { year: "numeric", month: "numeric", day: "numeric" });
      if (need === "all" && !(date || time) || need === "time" && !time) Object.assign(o, { hour: "numeric", minute: "2-digit", second: "2-digit" });
    }
    const z = o.timeZone;
    if (z !== undefined && !/^(utc|gmt|etc\/utc|etc\/gmt)$/i.test(z)) {
      this.zone = zoneOf(z);
    } else if (z) this.zone = () => 0;
    this.#o = o;
    this.format = (d) => this.formatToParts(d).map((p) => p.value).join("");
  }
  formatToParts(v) {
    let d = v === undefined ? new Date() : new Date(v);
    if (isNaN(d)) throw new RangeError("Invalid time value");
    const o = this.#o, off = this.zone ? this.zone(d) : -d.getTimezoneOffset();
    d = new Date(+d + off * 60000);
    const [, , , order, sep, clock24] = this.#f, he = this.#l.startsWith("he");
    const Y = d.getUTCFullYear(), M = d.getUTCMonth(), D = d.getUTCDate(), W = d.getUTCDay(), H = d.getUTCHours();
    const out = [], lit = (value) => { const e = out[out.length - 1]; if (value) if (e && e.type === "literal") e.value += value; else out.push({ type: "literal", value }); };
    const put = (type, value) => out.push({ type, value: String(value) });
    const year = o.year && (o.year === "2-digit" ? two(Y % 100) : Y);
    const day = o.day && (o.day === "2-digit" ? two(D) : D);
    const named = o.month && o.month !== "numeric" && o.month !== "2-digit";
    const names = he ? hebrewMonths : months;
    const month = o.month && (named ? (o.month === "narrow" ? names[M][0] : o.month === "short" && !he ? names[M].slice(0, 3) : names[M]) : o.month === "2-digit" ? two(M + 1) : M + 1);
    const wd = o.weekday && (he ? hebrewDays[W] : o.weekday === "short" ? days[W].slice(0, 3) : o.weekday === "narrow" ? days[W][0] : days[W]);
    if (wd) { put("weekday", wd); if (day || month || year) lit(", "); }
    if (named) {
      if (order === "mdy" && !he) {
        put("month", month);
        if (day) { lit(" "); put("day", day); }
        if (year) { lit(day ? ", " : " "); put("year", year); }
      } else {
        if (day) { put("day", day); lit(he ? " ב" : " "); }
        put("month", month);
        if (year) { lit(" "); put("year", year); }
      }
    } else {
      let first = true;
      for (const c of order) {
        const [t, x] = c === "y" ? ["year", year] : c === "m" ? ["month", month && (order !== "mdy" && sep !== "." && !clock24 === false && o.month === "numeric" && sep === "/" ? two(M + 1) : month)] : ["day", day && (order === "dmy" && sep === "/" && clock24 && o.day === "numeric" && month ? two(D) : day)];
        if (x === undefined) continue;
        if (!first) lit(sep);
        put(t, x);
        first = false;
      }
    }
    if (o.hour || o.minute || o.second) {
      if (out.length) lit(o.dateStyle === "full" || o.dateStyle === "long" ? " at " : ", ");
      const cycle = o.hourCycle, h12 = o.hour12 !== undefined ? o.hour12 : cycle ? cycle === "h12" || cycle === "h11" : !clock24;
      const h = h12 ? H % 12 || 12 : H;
      let first = true;
      if (o.hour) { put("hour", o.hour === "2-digit" || !h12 ? two(h) : h); first = false; }
      if (o.minute) { if (!first) lit(":"); put("minute", first && !o.second ? d.getUTCMinutes() : two(d.getUTCMinutes())); first = false; }
      if (o.second) { if (!first) lit(":"); put("second", first ? d.getUTCSeconds() : two(d.getUTCSeconds())); }
      if (o.fractionalSecondDigits) { lit("."); put("fractionalSecond", String(d.getUTCMilliseconds()).padStart(3, "0").slice(0, o.fractionalSecondDigits)); }
      if (o.hour && h12) { lit(" "); put("dayPeriod", H < 12 ? "AM" : "PM"); }
    }
    if (o.timeZoneName) {
      lit(" ");
      const a = Math.abs(off);
      put("timeZoneName", off === 0 ? "UTC" : `GMT${off < 0 ? "-" : "+"}${Math.floor(a / 60)}${a % 60 ? ":" + two(a % 60) : ""}`);
    }
    return out;
  }
  formatRange(a, b) { return this.format(a) + " – " + this.format(b); }
  resolvedOptions() { return { locale: this.#l, calendar: "gregory", numberingSystem: "latn", timeZone: this.#o.timeZone ?? "UTC", ...this.#o }; }
  static supportedLocalesOf(l) { return [].concat(l ?? []); }
}
// Zones by their offset and the rule of their summer time.
const zones = { "America/New_York": [-300, "us"], "America/Toronto": [-300, "us"], "America/Chicago": [-360, "us"], "America/Denver": [-420, "us"], "America/Los_Angeles": [-480, "us"], "America/Vancouver": [-480, "us"], "America/Phoenix": [-420], "America/Anchorage": [-540, "us"], "Pacific/Honolulu": [-600], "America/Sao_Paulo": [-180], "America/Argentina/Buenos_Aires": [-180], "America/Mexico_City": [-360], "America/Bogota": [-300], "Europe/London": [0, "eu"], "Europe/Dublin": [0, "eu"], "Europe/Lisbon": [0, "eu"], "Europe/Paris": [60, "eu"], "Europe/Berlin": [60, "eu"], "Europe/Madrid": [60, "eu"], "Europe/Rome": [60, "eu"], "Europe/Amsterdam": [60, "eu"], "Europe/Vienna": [60, "eu"], "Europe/Zurich": [60, "eu"], "Europe/Stockholm": [60, "eu"], "Europe/Warsaw": [60, "eu"], "Europe/Prague": [60, "eu"], "Europe/Athens": [120, "eu"], "Europe/Helsinki": [120, "eu"], "Europe/Kiev": [120, "eu"], "Europe/Kyiv": [120, "eu"], "Asia/Jerusalem": [120, "il"], "Asia/Tel_Aviv": [120, "il"], "Europe/Istanbul": [180], "Europe/Moscow": [180], "Africa/Cairo": [120], "Africa/Johannesburg": [120], "Africa/Lagos": [60], "Africa/Nairobi": [180], "Asia/Dubai": [240], "Asia/Riyadh": [180], "Asia/Tehran": [210], "Asia/Karachi": [300], "Asia/Kolkata": [330], "Asia/Calcutta": [330], "Asia/Dhaka": [360], "Asia/Bangkok": [420], "Asia/Jakarta": [420], "Asia/Ho_Chi_Minh": [420], "Asia/Shanghai": [480], "Asia/Hong_Kong": [480], "Asia/Taipei": [480], "Asia/Singapore": [480], "Asia/Manila": [480], "Australia/Perth": [480], "Asia/Tokyo": [540], "Asia/Seoul": [540], "Australia/Brisbane": [600], "Australia/Sydney": [600, "au"], "Australia/Melbourne": [600, "au"], "Pacific/Auckland": [720, "nz"] };
const nth = (y, m, day, n, h) => { // the n-th weekday of a month; n 0: the last one
  const first = Date.UTC(y, m, 1, h), a = (day - new Date(first).getUTCDay() + 7) % 7;
  if (n) return first + (a + 7 * (n - 1)) * 864e5;
  const next = Date.UTC(y, m + 1, 1, h), b = (new Date(next).getUTCDay() - day + 7) % 7 || 7;
  return next - b * 864e5;
};
const zoneOf = (z) => {
  const m = /^([+-])(\d\d):?(\d\d)$/.exec(z);
  if (m) return () => (m[1] === "-" ? -1 : 1) * (m[2] * 60 + +m[3]);
  const k = Object.keys(zones).find((n) => n.toLowerCase() === String(z).toLowerCase());
  if (!k) throw new RangeError("Invalid time zone specified: " + z);
  const [off, rule] = zones[k];
  return (d) => {
    const y = d.getUTCFullYear(), t = +d, h = -off / 60;
    let on = false;
    if (rule === "us") on = t >= nth(y, 2, 0, 2, 2 + h) && t < nth(y, 10, 0, 1, 1 + h);
    if (rule === "eu") on = t >= nth(y, 2, 0, 0, 1) && t < nth(y, 9, 0, 0, 1);
    if (rule === "il") on = t >= nth(y, 2, 0, 0, h + 2) - 2 * 864e5 && t < nth(y, 9, 0, 0, h + 1);
    if (rule === "au") on = !(t >= nth(y, 3, 0, 1, h + 2) && t < nth(y, 9, 0, 1, h + 2));
    if (rule === "nz") on = !(t >= nth(y, 3, 0, 1, h + 2) && t < nth(y, 8, 0, 0, h + 2));
    return off + (on ? 60 : 0);
  };
};
class PluralRules {
  #t;
  constructor(l, o) { this.#t = o?.type; }
  select(n) {
    if (this.#t !== "ordinal") return n === 1 ? "one" : "other";
    const a = n % 10, b = n % 100;
    return a === 1 && b !== 11 ? "one" : a === 2 && b !== 12 ? "two" : a === 3 && b !== 13 ? "few" : "other";
  }
  resolvedOptions() { return { locale: "en-US" }; }
}
class RelativeTimeFormat {
  #auto; #n;
  constructor(l, o) { this.#auto = o?.numeric === "auto"; this.#n = new NumberFormat(l); }
  format(v, unit) {
    unit = String(unit).replace(/s$/, "");
    if (this.#auto) {
      const w = { day: { "-1": "yesterday", 0: "today", 1: "tomorrow" } }[unit]?.[v] ?? (v === 0 ? (unit === "second" ? "now" : "this " + unit) : v === 1 && !/second|minute|hour/.test(unit) ? "next " + unit : v === -1 && !/second|minute|hour/.test(unit) ? "last " + unit : undefined);
      if (w) return w;
    }
    const a = Math.abs(v), t = this.#n.format(a) + " " + unit + (a === 1 ? "" : "s");
    return v < 0 || Object.is(v, -0) ? t + " ago" : "in " + t;
  }
}
class ListFormat {
  #w;
  constructor(l, o) { this.#w = o?.type === "disjunction" ? "or" : "and"; }
  format(list) {
    const a = [...list], w = this.#w;
    return a.length < 2 ? a.join("") : a.length === 2 ? a.join(` ${w} `) : a.slice(0, -1).join(", ") + `, ${w} ` + a[a.length - 1];
  }
}
class Collator {
  constructor(l, o) {
    const numeric = o?.numeric, base = o?.sensitivity === "base" || o?.sensitivity === "accent";
    this.compare = (a, b) => {
      a = String(a); b = String(b);
      if (base) { a = a.toLowerCase(); b = b.toLowerCase(); }
      if (o?.sensitivity === "base") { a = a.normalize("NFD").replace(/\p{M}/gu, ""); b = b.normalize("NFD").replace(/\p{M}/gu, ""); }
      if (!numeric) return compare.call(a, b);
      const p = a.match(/\d+|\D+/g) || [], q = b.match(/\d+|\D+/g) || [];
      for (let i = 0; i < p.length && i < q.length; i++) {
        const n = /^\d/.test(p[i]) && /^\d/.test(q[i]) ? Math.sign(p[i] - q[i]) : compare.call(p[i], q[i]);
        if (n) return n;
      }
      return Math.sign(p.length - q.length);
    };
  }
  resolvedOptions() { return { locale: "en-US" }; }
}
class Segmenter {
  #g;
  constructor(l, o) { this.#g = o?.granularity ?? "grapheme"; }
  segment(s) {
    const re = this.#g === "word" ? /[\p{L}\p{N}\p{M}_']+|\s+|[^]/gu : /(?:\p{Regional_Indicator}{2}|\r\n|(?:[^\p{M}]|^)(?:[\p{M}\u200d\ufe0f\u{1f3fb}-\u{1f3ff}]|(?<=\u200d)\p{Extended_Pictographic})*)/gu;
    return again([...s.matchAll(re)].map((m) => ({ segment: m[0], index: m.index, input: s, isWordLike: /[\p{L}\p{N}]/u.test(m[0]) }))[Symbol.iterator]());
  }
}
const compare = String.prototype.localeCompare;
const Intl = {};
def(Intl, { NumberFormat, DateTimeFormat, PluralRules, RelativeTimeFormat, ListFormat, Collator, Segmenter, getCanonicalLocales(l) { return [].concat(l ?? []).map(localeOf); } });
Object.defineProperty(Intl, Symbol.toStringTag, { value: "Intl", configurable: true });
def(g, { Intl });
const plainNumber = new NumberFormat();
def(Number.prototype, { toLocaleString(l, o) { return (l === undefined && o === undefined ? plainNumber : new NumberFormat(l, o)).format(this.valueOf()); } });
def(BigInt.prototype, { toLocaleString(l, o) { return new NumberFormat(l, o).format(this.valueOf()); } });
def(Array.prototype, { toLocaleString(...a) { return this.map((v) => (v == null ? "" : v.toLocaleString(...a))).join(","); } });
def(String.prototype, {
  localeCompare(b, l, o) { return o ? new Collator(l, o).compare(this, b) : compare.call(this, b); },
});
const dated = (d, l, o, need) => (isNaN(d) ? "Invalid Date" : new DateTimeFormat(l, o, need).format(d));
def(Date.prototype, {
  toLocaleString(l, o) { return dated(this, l, o, "all"); },
  toLocaleDateString(l, o) { return dated(this, l, o, "date!"); },
  toLocaleTimeString(l, o) { return dated(this, l, o, "time"); },
});
for (const [n, t, a] of [["anchor", "a", "name"], ["big", "big"], ["bold", "b"], ["fixed", "tt"], ["italics", "i"], ["link", "a", "href"], ["small", "small"], ["strike", "strike"], ["sub", "sub"], ["sup", "sup"]])
  def(String.prototype, { [n](v) { return `<${t}${a ? ` ${a}="${String(v).replace(/"/g, "&quot;")}"` : ""}>${this}</${t}>`; } });
})(globalThis);

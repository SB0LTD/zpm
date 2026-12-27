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
const native = g.$native, apply = Reflect.apply;
delete g.$native;
const isObject = (o) => (typeof o === "object" && o !== null) || typeof o === "function";
const callable = (f) => {
  if (typeof f !== "function") throw new TypeError(`${typeof f === "object" ? "#<Object>" : String(f)} is not a function`);
  return f;
};

// ── Promise ──
const P = Promise, resolved = P.resolve;
def(P.prototype, {
  catch(f) { return this.then(undefined, f); },
  finally(f) {
    if (!isObject(this)) throw new TypeError("Promise.prototype.finally called on a non-object");
    const C = speciesOf(this, P);
    if (typeof f !== "function") return this.then(f, f);
    return this.then((v) => apply(resolved, C, [f()]).then(() => v), (e) => apply(resolved, C, [f()]).then(() => { throw e; }));
  },
});
// Hands over what a list gives, and closes it when that fails.
const each = (list, f) => {
  const it = open(list);
  for (let v; (v = pull(it)) !== end; ) try { f(v); } catch (e) { quiet(it.it); throw e; }
};
const all = (C, list, step, done) => {
  const { promise, resolve, reject } = withResolvers(C);
  try {
    const take = callable(C.resolve), out = [];
    let left = 1, i = 0;
    const less = () => { if (--left === 0) done(out, resolve, reject); };
    each(list, (v) => {
      const k = i++;
      out[k] = undefined;
      left++;
      let was = false;
      const put = (f) => (x) => { if (was) return; was = true; out[k] = f ? f(x) : x; less(); };
      const p = apply(take, C, [v]), [ok, bad] = step(put, resolve, reject);
      p.then(ok, bad);
    });
    less();
  } catch (e) { reject(e); }
  return promise;
};
const withResolvers = (C) => {
  if (C === P) {
    let resolve, reject;
    const promise = new P((a, b) => { resolve = a; reject = b; });
    return { promise, resolve, reject };
  }
  if (typeof C !== "function") throw new TypeError("Promise constructor expected");
  let resolve, reject;
  const promise = new C((a, b) => {
    if (resolve !== undefined || reject !== undefined) throw new TypeError("Promise executor has already been invoked");
    resolve = a;
    reject = b;
  });
  callable(resolve);
  callable(reject);
  return { promise, resolve, reject };
};
def(P, {
  all(list) { return all(this, list, (put, ok, bad) => [put(), bad], (out, ok) => ok(out)); },
  allSettled(list) {
    return all(this, list, (put) => {
      const a = put((value) => ({ status: "fulfilled", value }));
      const b = put((reason) => ({ status: "rejected", reason }));
      return [a, b];
    }, (out, ok) => ok(out));
  },
  race(list) {
    const { promise, resolve, reject } = withResolvers(this);
    try {
      const take = callable(this.resolve);
      each(list, (v) => { apply(take, this, [v]).then(resolve, reject); });
    } catch (e) { reject(e); }
    return promise;
  },
  any(list) { return all(this, list, (put, ok) => [ok, put()], (out, ok, bad) => bad(new AggregateError(out, "All promises were rejected"))); },
  withResolvers() { return withResolvers(this); },
  try(f, ...args) {
    const { promise, resolve, reject } = withResolvers(this);
    try { resolve(f(...args)); } catch (e) { reject(e); }
    return promise;
  },
  get [Symbol.species]() { return this; },
});

// ── Iterators ──
const IP = Object.getPrototypeOf(Object.getPrototypeOf([][Symbol.iterator]()));
function Iterator() {
  if (new.target === undefined || new.target === Iterator) throw new TypeError("Abstract class Iterator not directly constructable");
}
Object.defineProperty(Iterator, "prototype", { value: IP, writable: false });
// Setting one of these makes a property of the object itself.
const own = (o, k, value) => {
  if (!isObject(o)) throw new TypeError("The value is not an object");
  if (o === IP) throw new TypeError("Cannot assign to this property of Iterator.prototype");
  if (Object.hasOwn(o, k)) o[k] = value; else Object.defineProperty(o, k, { value, writable: true, enumerable: true, configurable: true });
};
def(IP, {
  get constructor() { return Iterator; }, set constructor(v) { own(this, "constructor", v); },
  get [Symbol.toStringTag]() { return "Iterator"; }, set [Symbol.toStringTag](v) { own(this, Symbol.toStringTag, v); },
  [Symbol.dispose]() { const f = this.return; if (f !== undefined && f !== null) apply(callable(f), this, []); },
});
def(Object.getPrototypeOf(Object.getPrototypeOf((async function* () {}).prototype)), {
  [Symbol.asyncDispose]() {
    const { promise, resolve, reject } = withResolvers(P);
    try {
      const f = this.return;
      if (f === undefined || f === null) resolve();
      else apply(resolved, P, [apply(callable(f), this, [undefined])]).then(() => resolve(), reject);
    } catch (e) { reject(e); }
    return promise;
  },
});
def(g, { Iterator });
const again = (it) => ({ [Symbol.iterator]: () => it });
// An iterator with its next(), read once.
const end = Symbol();
const direct = (it) => {
  if (!isObject(it)) throw new TypeError("Iterator helper called on non-object");
  return { it, next: it.next };
};
const open = (list) => {
  const f = list[Symbol.iterator];
  if (typeof f !== "function") throw new TypeError("The value is not iterable");
  return direct(apply(f, list, []));
};
const pull = (r) => {
  const x = apply(callable(r.next), r.it, []);
  if (!isObject(x)) throw new TypeError("Iterator result is not an object");
  return x.done ? end : x.value;
};
const shut = (it) => {
  const f = it.return;
  if (f !== undefined && f !== null && !isObject(apply(callable(f), it, []))) throw new TypeError("Iterator result is not an object");
};
// While another error is on its way
const quiet = (it) => { try { shut(it); } catch {} };
const shutAll = (list, e) => {
  let bad = e !== undefined, why = e;
  for (let i = list.length - 1; i >= 0; i--) try { if (bad) quiet(list[i]); else shut(list[i]); } catch (x) { bad = true; why = x; }
  if (bad) throw why;
};
const helped = (it, f) => {
  if (!isObject(it)) throw new TypeError("Iterator helper called on non-object");
  if (typeof f !== "function") { quiet(it); callable(f); }
  return direct(it);
};
const counted = (it, n) => {
  if (!isObject(it)) throw new TypeError("Iterator helper called on non-object");
  try {
    n = Number(n);
    if (n !== n) throw new RangeError("The limit must be a number");
    n = Math.trunc(n);
    if (n < 0) throw new RangeError("The limit must be positive");
  } catch (e) { quiet(it); throw e; }
  return n;
};
class Helper {
  #step; #close; #state = 0; // 1: it runs, 2: it is over
  constructor(step, close) { this.#step = step; this.#close = close; }
  next() {
    if (this.#state === 1) throw new TypeError("Generator is already running");
    if (this.#state === 2) return { value: undefined, done: true };
    this.#state = 1;
    let v = end;
    try { v = this.#step(); } finally { this.#state = v === end ? 2 : 0; }
    return v === end ? { value: undefined, done: true } : { value: v, done: false };
  }
  return() {
    if (this.#state === 1) throw new TypeError("Generator is already running");
    if (this.#state === 0) {
      this.#state = 1;
      try { this.#close(); } finally { this.#state = 2; }
    }
    return { value: undefined, done: true };
  }
}
const helper = (r, step) => new Helper(step, () => shut(r.it));
Object.setPrototypeOf(Helper.prototype, IP);
delete Helper.prototype.constructor;
Object.defineProperty(Helper.prototype, Symbol.toStringTag, { value: "Iterator Helper", configurable: true });
// What a value of flatMap() or from() goes through; texts only for from()
const flat = (v, texts) => {
  if (!isObject(v) && !(texts && typeof v === "string")) throw new TypeError("The value is not an object");
  const f = v[Symbol.iterator];
  if (f === undefined || f === null) return direct(v);
  return direct(apply(callable(f), v, []));
};
def(IP, {
  map(f) {
    const r = helped(this, f);
    let i = 0;
    return helper(r, () => {
      const v = pull(r);
      if (v === end) return end;
      try { return f(v, i++); } catch (e) { quiet(r.it); throw e; }
    });
  },
  filter(f) {
    const r = helped(this, f);
    let i = 0;
    return helper(r, () => {
      for (let v; (v = pull(r)) !== end; ) try { if (f(v, i++)) return v; } catch (e) { quiet(r.it); throw e; }
      return end;
    });
  },
  take(limit) {
    let n = counted(this, limit);
    const r = direct(this);
    return helper(r, () => {
      if (n <= 0) { shut(r.it); return end; }
      n--;
      return pull(r);
    });
  },
  drop(limit) {
    let n = counted(this, limit);
    const r = direct(this);
    return helper(r, () => {
      for (; n > 0; n--) if (pull(r) === end) return end;
      return pull(r);
    });
  },
  flatMap(f) {
    const r = helped(this, f);
    let i = 0, inner = null;
    return new Helper(() => {
      while (true) {
        if (inner === null) {
          const v = pull(r);
          if (v === end) return end;
          try { inner = flat(f(v, i++)); } catch (e) { quiet(r.it); throw e; }
        }
        let v;
        try { v = pull(inner); } catch (e) { quiet(r.it); throw e; }
        if (v !== end) return v;
        inner = null;
      }
    }, () => {
      if (inner !== null) try { shut(inner.it); } catch (e) { quiet(r.it); throw e; }
      shut(r.it);
    });
  },
  reduce(f, ...init) {
    const r = helped(this, f);
    let acc = init[0], i = 0;
    if (init.length === 0) {
      acc = pull(r);
      if (acc === end) throw new TypeError("Reduce of a done iterator with no initial value");
      i = 1;
    }
    for (let v; (v = pull(r)) !== end; ) try { acc = f(acc, v, i++); } catch (e) { quiet(r.it); throw e; }
    return acc;
  },
  toArray() { const r = direct(this), out = []; for (let v; (v = pull(r)) !== end; ) out.push(v); return out; },
  forEach(f) {
    const r = helped(this, f);
    let i = 0;
    for (let v; (v = pull(r)) !== end; ) try { f(v, i++); } catch (e) { quiet(r.it); throw e; }
  },
  some(f) { return sought(this, f, (x) => x, () => true, false); },
  every(f) { return sought(this, f, (x) => !x, () => false, true); },
  find(f) { return sought(this, f, (x) => x, (v) => v); },
  includes(x, ...[skip]) {
    if (!isObject(this)) throw new TypeError("Iterator helper called on non-object");
    let n = skip === undefined ? 0 : skip;
    if (typeof n !== "number" || n !== n || Math.trunc(n) !== n) { quiet(this); throw new TypeError("The number to skip must be an integer"); }
    if (n < 0 || n > 2 ** 53 - 1 && n !== Infinity) { quiet(this); throw new RangeError("The number to skip is out of range"); }
    const r = direct(this);
    for (let v; (v = pull(r)) !== end; ) {
      if (n > 0) { n--; continue; }
      if (v === x || v !== v && x !== x) { shut(r.it); return true; }
    }
    return false;
  },
  join(by) {
    if (!isObject(this)) throw new TypeError("Iterator helper called on non-object");
    try { by = by === undefined ? "," : `${by}`; } catch (e) { quiet(this); throw e; }
    const r = direct(this);
    let s = "", first = true;
    for (let v; (v = pull(r)) !== end; first = false) try { s += (first ? "" : by) + (v === undefined || v === null ? "" : `${v}`); } catch (e) { quiet(r.it); throw e; }
    return s;
  },
  chunks(size) {
    const n = sized(this, size), r = direct(this);
    return helper(r, () => {
      const l = [];
      for (let v; l.length < n && (v = pull(r)) !== end; ) l.push(v);
      return l.length ? l : end;
    });
  },
  windows(size, ...[small]) {
    const n = sized(this, size);
    if (small !== undefined && small !== "only-full" && small !== "allow-partial") { quiet(this); throw new TypeError("The second argument must be only-full or allow-partial"); }
    const r = direct(this);
    let l = null;
    return helper(r, () => {
      let v;
      if (l !== null) {
        if ((v = pull(r)) === end) return end;
        l = l.slice(1);
        l.push(v);
        return l.slice();
      }
      l = [];
      while (l.length < n && (v = pull(r)) !== end) l.push(v);
      return l.length === n || small === "allow-partial" && l.length ? l.slice() : end;
    });
  },
});
const sized = (it, n) => {
  if (!isObject(it)) throw new TypeError("Iterator helper called on non-object");
  if (typeof n !== "number" || !Number.isInteger(n)) { quiet(it); throw new TypeError("The size must be an integer"); }
  if (n < 1 || n > 2 ** 32 - 1) { quiet(it); throw new RangeError("The size is out of range"); }
  return n;
};
const sought = (it, f, hit, found, none) => {
  const r = helped(it, f);
  let i = 0;
  for (let v; (v = pull(r)) !== end; ) {
    let x;
    try { x = hit(f(v, i++)); } catch (e) { quiet(r.it); throw e; }
    if (x) { shut(r.it); return found(v); }
  }
  return none;
};
class Wrap {
  #r;
  constructor(r) { this.#r = r; }
  next() { return apply(this.#r.next, this.#r.it, []); }
  return() {
    const { it } = this.#r, f = it.return;
    return f === undefined || f === null ? { value: undefined, done: true } : apply(f, it, []);
  }
}
Object.setPrototypeOf(Wrap.prototype, IP);
delete Wrap.prototype.constructor;
const optionsOf = (o) => {
  if (o === undefined) return Object.create(null);
  if (!isObject(o)) throw new TypeError("The options are no object");
  return o;
};
// Goes through several at once; `made` puts the values of a round together.
const zipped = (its, mode, padding, made) => {
  let left = its.slice();
  const alive = its.map(() => true);
  const step = () => {
    const out = [];
    if (its.length === 0) return end;
    for (let i = 0; i < its.length; i++) {
      if (!alive[i]) { out[i] = padding[i]; continue; }
      let v;
      const drop = () => { alive[i] = false; left = left.filter((r) => r !== its[i]); };
      const rest = () => left.map((r) => r.it);
      try { v = pull(its[i]); } catch (e) { drop(); shutAll(rest(), e); throw e; }
      if (v === end) {
        drop();
        if (mode === "shortest") { shutAll(rest()); return end; }
        if (mode === "strict") {
          if (i > 0) { const e = new TypeError("The iterators have different lengths"); shutAll(rest(), e); }
          for (let k = 1; k < its.length; k++) {
            let x;
            try { x = pull(its[k]); } catch (e) { left = left.filter((r) => r !== its[k]); shutAll(rest(), e); throw e; }
            if (x === end) left = left.filter((r) => r !== its[k]); else shutAll(rest(), new TypeError("The iterators have different lengths"));
          }
          return end;
        }
        if (left.length === 0) return end;
        v = padding[i];
      }
      out[i] = v;
    }
    return made(out);
  };
  return new Helper(step, () => shutAll(left.map((r) => r.it)));
};
const zipOptions = (options) => {
  options = optionsOf(options);
  let mode = options.mode, padding;
  if (mode === undefined) mode = "shortest";
  if (mode !== "shortest" && mode !== "longest" && mode !== "strict") throw new TypeError("The mode must be shortest, longest or strict");
  if (mode === "longest") {
    padding = options.padding;
    if (padding !== undefined && !isObject(padding)) throw new TypeError("The padding is no object");
  }
  return [mode, padding];
};
def(Iterator, {
  from(x) {
    const r = flat(x, true);
    return r.it instanceof Iterator ? r.it : new Wrap(r);
  },
  concat(...items) {
    const list = items.map((x) => {
      if (!isObject(x)) throw new TypeError("Iterator.concat takes iterable objects");
      return [callable(x[Symbol.iterator]), x];
    });
    let i = 0, now = null;
    return new Helper(() => {
      while (true) {
        if (now === null) {
          if (i === list.length) return end;
          const [f, x] = list[i++];
          now = direct(apply(f, x, []));
        }
        const v = pull(now);
        if (v !== end) return v;
        now = null;
      }
    }, () => { if (now !== null) shut(now.it); });
  },
  zip(list, options) {
    if (!isObject(list)) throw new TypeError("Iterator.zip takes an iterable object");
    const [mode, pad] = zipOptions(options), its = [], from = open(list);
    while (true) {
      let v;
      try { v = pull(from); } catch (e) { shutAll(its.map((r) => r.it), e); }
      if (v === end) break;
      try { its.push(flat(v)); } catch (e) { shutAll([from.it, ...its.map((r) => r.it)], e); }
    }
    const padding = [];
    if (pad !== undefined) try {
      const p = open(pad);
      let more = true;
      for (let i = 0; i < its.length; i++) {
        const v = more ? pull(p) : end;
        if (v === end) more = false;
        padding[i] = v === end ? undefined : v;
      }
      if (more) shut(p.it);
    } catch (e) { shutAll(its.map((r) => r.it), e); }
    return zipped(its, mode, padding, (out) => out);
  },
  zipKeyed(o, options) {
    if (!isObject(o)) throw new TypeError("Iterator.zipKeyed takes an object");
    const [mode, pad] = zipOptions(options), its = [], keys = [];
    let padding = [];
    try {
      for (const k of Reflect.ownKeys(o)) {
        if (!Reflect.getOwnPropertyDescriptor(o, k)?.enumerable) continue;
        const v = o[k];
        if (v === undefined) continue;
        keys.push(k);
        its.push(flat(v));
      }
      if (pad !== undefined) padding = keys.map((k) => pad[k]);
    } catch (e) { shutAll(its.map((r) => r.it), e); }
    return zipped(its, mode, padding, (out) => {
      const r = Object.create(null);
      keys.forEach((k, i) => { r[k] = out[i]; });
      return r;
    });
  },
});

// ── Grouping, sets, arrays ──
def(Object, {
  groupBy(list, f) {
    const o = Object.create(null);
    let i = 0;
    callable(f);
    for (const v of list) { const k = f(v, i++); (o[k] ??= []).push(v); }
    return o;
  },
});
def(Map, {
  groupBy(list, f) {
    const m = new Map();
    let i = 0;
    callable(f);
    for (const v of list) { const k = f(v, i++); if (m.has(k)) m.get(k).push(v); else m.set(k, [v]); }
    return m;
  },
});
for (const C of [Map, Set, Array, ArrayBuffer]) def(C, { get [Symbol.species]() { return this; } });
// What the methods of sets need of the other one, read once.
const setLike = (o) => {
  if (!isObject(o)) throw new TypeError("The argument is not an object");
  const size = +o.size;
  if (size !== size) throw new TypeError("The size of the argument is not a number");
  if (Math.trunc(size) < 0) throw new RangeError("The size of the argument is negative");
  const has = callable(o.has), keys = callable(o.keys);
  return {
    size: Math.trunc(size),
    has: (v) => !!apply(has, o, [v]),
    keys() { return direct(apply(keys, o, [])); },
  };
};
const SP = Set.prototype, sizeOf = Object.getOwnPropertyDescriptor(SP, "size").get;
const { has: setHas, add: setAdd, delete: setDelete, values: setValues } = SP;
const setNext = Object.getPrototypeOf(new Set().values()).next;
// Its members, also those that come while they are gone through
const members = function* (s) {
  const it = apply(setValues, s, []);
  for (let x; !(x = apply(setNext, it, [])).done; ) yield x.value;
};
const copyOf = (s) => { const r = new Set(); for (const v of members(s)) apply(setAdd, r, [v]); return r; };
def(SP, {
  union(o) {
    apply(sizeOf, this, []);
    const keys = setLike(o).keys(), r = copyOf(this);
    for (let v; (v = pull(keys)) !== end; ) apply(setAdd, r, [v]);
    return r;
  },
  intersection(o) {
    const n = apply(sizeOf, this, []), other = setLike(o), r = new Set();
    if (n <= other.size) { for (const v of members(this)) if (other.has(v)) apply(setAdd, r, [v]); } else {
      const keys = other.keys();
      for (let v; (v = pull(keys)) !== end; ) if (apply(setHas, this, [v])) apply(setAdd, r, [v]);
    }
    return r;
  },
  difference(o) {
    const n = apply(sizeOf, this, []), other = setLike(o), r = copyOf(this);
    if (n <= other.size) { for (const v of members(this)) if (other.has(v)) apply(setDelete, r, [v]); } else {
      const keys = other.keys();
      for (let v; (v = pull(keys)) !== end; ) apply(setDelete, r, [v]);
    }
    return r;
  },
  symmetricDifference(o) {
    apply(sizeOf, this, []);
    const keys = setLike(o).keys(), r = copyOf(this);
    for (let v; (v = pull(keys)) !== end; ) if (apply(setHas, this, [v])) apply(setDelete, r, [v]); else apply(setAdd, r, [v]);
    return r;
  },
  isSubsetOf(o) {
    const n = apply(sizeOf, this, []), other = setLike(o);
    if (n > other.size) return false;
    for (const v of members(this)) if (!other.has(v)) return false;
    return true;
  },
  isSupersetOf(o) {
    const n = apply(sizeOf, this, []), other = setLike(o);
    if (n < other.size) return false;
    const keys = other.keys();
    for (let v; (v = pull(keys)) !== end; ) if (!apply(setHas, this, [v])) { shut(keys.it); return false; }
    return true;
  },
  isDisjointFrom(o) {
    const n = apply(sizeOf, this, []), other = setLike(o);
    if (n <= other.size) { for (const v of members(this)) if (other.has(v)) return false; } else {
      const keys = other.keys();
      for (let v; (v = pull(keys)) !== end; ) if (apply(setHas, this, [v])) { shut(keys.it); return false; }
    }
    return true;
  },
});
for (const C of [Map, WeakMap]) {
  const { has, get, set } = C.prototype;
  def(C.prototype, {
    getOrInsert(k, v) {
      if (apply(has, this, [k])) return apply(get, this, [k]);
      apply(set, this, [k, v]);
      return v;
    },
    getOrInsertComputed(k, f) {
      if (C === WeakMap && !isObject(k) && (typeof k !== "symbol" || Symbol.keyFor(k) !== undefined)) throw new TypeError("Invalid value used as weak map key");
      const there = apply(has, this, [k]);
      callable(f);
      if (there) return apply(get, this, [k]);
      if (k === 0) k = 0; // (not -0)
      const v = f(k);
      apply(set, this, [k, v]);
      return v;
    },
  });
}
def(Error, { isError: native.isError });
def(Math, {
  // Exact: partial sums that do not overlap, rounded once at the end.
  sumPrecise(list) {
    let parts = [], state = -0, big = 0, n = 0;
    each(list, (x) => {
      if (typeof x !== "number") throw new TypeError("Math.sumPrecise takes numbers");
      if (++n > 2 ** 53 - 1) throw new RangeError("Too many numbers");
      if (x !== x || Math.abs(x) === Infinity) { state = Math.abs(state) === Infinity || state !== state ? state + x : x; return; }
      if (Math.abs(state) === Infinity || state !== state) return;
      if (x === 0) { if (!Object.is(x, -0) && parts.length === 0) state = 0; return; }
      state = 0;
      const next = [];
      for (let y of parts) {
        if (Math.abs(x) < Math.abs(y)) [x, y] = [y, x];
        let hi = x + y;
        if (Math.abs(hi) === Infinity) { // 2**1024 is counted apart
          const s = Math.sign(hi);
          big += s;
          x = x - s * 2 ** 1023 - s * 2 ** 1023;
          if (Math.abs(x) < Math.abs(y)) [x, y] = [y, x];
          hi = x + y;
        }
        const lo = y - (hi - x);
        if (lo !== 0) next.push(lo);
        x = hi;
      }
      if (x !== 0) next.push(x);
      parts = next;
    });
    if (Math.abs(state) === Infinity || state !== state) return state;
    let i = parts.length - 1;
    let hi = 0, lo = 0;
    if (big !== 0) {
      const next = i >= 0 ? parts[i--] : 0;
      // Enough to come back below the largest number, or too much
      if (Math.abs(big) > 1 || (big > 0) === (next > 0) && next !== 0 || next === 0) return big > 0 ? Infinity : -Infinity;
      hi = big * 2 ** 1023 + next / 2;
      lo = next / 2 - (hi - big * 2 ** 1023);
      hi *= 2;
      lo *= 2;
      if (Math.abs(hi) === Infinity) return hi;
    } else if (i >= 0) hi = parts[i--];
    else return state;
    while (i >= 0 && lo === 0) {
      const x = hi, y = parts[i--];
      hi = x + y;
      lo = y - (hi - x);
    }
    // Halfway, the rest says to which side.
    if (i >= 0 && (lo < 0 && parts[i] < 0 || lo > 0 && parts[i] > 0)) {
      const y = lo * 2, x = hi + y;
      if (y === x - hi) hi = x;
    }
    return hi;
  },
});

// ── RegExp: the long way, for those that were changed ──
const RP = RegExp.prototype, plainExec = RP.exec;
const execOf = (r, s) => {
  const f = r.exec;
  if (typeof f !== "function") return apply(plainExec, r, [s]);
  const m = apply(f, r, [s]);
  if (m !== null && !isObject(m)) throw new TypeError("The answer of exec() is neither an object nor null");
  return m;
};
const toLength = (v) => { v = Math.trunc(+v); return v > 0 ? Math.min(v, 2 ** 53 - 1) : 0; };
const after = (s, i, full) => {
  if (!full || i + 1 >= s.length) return i + 1;
  return i + (s.codePointAt(i) > 0xffff ? 2 : 1);
};
const isFull = (flags) => flags.includes("u") || flags.includes("v");
const speciesOf = (o, C) => {
  const c = o.constructor;
  if (c === undefined) return C;
  if (!isObject(c)) throw new TypeError("The constructor is not an object");
  return c[Symbol.species] ?? C;
};
// $1, $&, $<name> and the rest in the text of a replacement
const filled = (t, hit, s, at, groups, named) => {
  let out = "", i = 0;
  while (true) {
    const d = t.indexOf("$", i);
    if (d < 0 || d === t.length - 1) return out + t.slice(i);
    out += t.slice(i, d);
    const c = t[d + 1];
    i = d + 2;
    if (c === "$") out += "$";
    else if (c === "&") out += hit;
    else if (c === "`") out += s.slice(0, at);
    else if (c === "'") out += s.slice(Math.min(at + hit.length, s.length));
    else if (c >= "0" && c <= "9") {
      let n = +c;
      const e = t[i];
      if (e >= "0" && e <= "9" && n * 10 + +e > 0 && n * 10 + +e <= groups.length) { n = n * 10 + +e; i++; }
      if (n > 0 && n <= groups.length) out += groups[n - 1] ?? "";
      else out += "$" + c;
    } else if (c === "<" && named !== undefined && t.indexOf(">", i) >= 0) {
      const e = t.indexOf(">", i), v = named[t.slice(i, e)];
      if (v !== undefined) out += `${v}`;
      i = e + 1;
    } else { out += "$"; i--; }
  }
};
native.regexp(
  (r, s) => execOf(r, `${s}`) !== null,
  (r, s) => {
    s = `${s}`;
    const flags = `${r.flags}`;
    if (!flags.includes("g")) return execOf(r, s);
    const out = [];
    r.lastIndex = 0;
    for (let m; (m = execOf(r, s)) !== null; ) {
      const t = `${m[0]}`;
      out.push(t);
      if (t === "") r.lastIndex = after(s, toLength(r.lastIndex), isFull(flags));
    }
    return out.length ? out : null;
  },
  (r, s, by) => {
    s = `${s}`;
    if (typeof by !== "function") by = `${by}`;
    const flags = `${r.flags}`, all = flags.includes("g"), hits = [];
    if (all) r.lastIndex = 0;
    for (let m; (m = execOf(r, s)) !== null; ) {
      hits.push(m);
      if (!all) break;
      if (`${m[0]}` === "") r.lastIndex = after(s, toLength(r.lastIndex), isFull(flags));
    }
    let out = "", done = 0;
    for (const m of hits) {
      const n = Math.max(toLength(m.length) - 1, 0), hit = `${m[0]}`, at = Math.max(Math.min(Math.trunc(+m.index) || 0, s.length), 0), groups = [];
      for (let i = 1; i <= n; i++) groups.push(m[i] === undefined ? undefined : `${m[i]}`);
      let named = m.groups, put;
      if (typeof by === "function") put = `${by(hit, ...groups, at, s, ...(named === undefined ? [] : [named]))}`;
      else {
        if (named !== undefined) named = Object(named);
        if (named === null) throw new TypeError("The groups are null");
        put = filled(by, hit, s, at, groups, named);
      }
      if (at >= done) { out += s.slice(done, at) + put; done = at + hit.length; }
    }
    return done >= s.length ? out : out + s.slice(done);
  },
  (r, s) => {
    s = `${s}`;
    const was = r.lastIndex;
    if (!Object.is(was, 0)) r.lastIndex = 0;
    const m = execOf(r, s);
    if (!Object.is(r.lastIndex, was)) r.lastIndex = was;
    return m === null ? -1 : m.index;
  },
  (r, s, limit) => {
    s = `${s}`;
    const C = speciesOf(r, RegExp), flags = `${r.flags}`, out = [];
    const re = new C(r, flags.includes("y") ? flags : flags + "y");
    limit = limit === undefined ? 2 ** 32 - 1 : limit >>> 0;
    if (limit === 0) return out;
    if (s === "") return execOf(re, s) === null ? [s] : out;
    let done = 0, at = 0;
    while (at < s.length) {
      re.lastIndex = at;
      const m = execOf(re, s), e = m === null ? 0 : Math.min(toLength(re.lastIndex), s.length);
      if (m === null || e === done) { at = after(s, at, isFull(flags)); continue; }
      out.push(s.slice(done, at));
      if (out.length === limit) return out;
      done = e;
      const n = Math.max(toLength(m.length) - 1, 0);
      for (let i = 1; i <= n; i++) { out.push(m[i]); if (out.length === limit) return out; }
      at = done;
    }
    out.push(s.slice(done));
    return out;
  },
);
class Matches {
  #r; #s; #all; #full; #over = false;
  constructor(r, s, all, full) { this.#r = r; this.#s = s; this.#all = all; this.#full = full; }
  next() {
    if (this.#over) return { value: undefined, done: true };
    const m = execOf(this.#r, this.#s);
    if (m === null || !this.#all) this.#over = true;
    if (m === null) return { value: undefined, done: true };
    if (this.#all && `${m[0]}` === "") this.#r.lastIndex = after(this.#s, toLength(this.#r.lastIndex), this.#full);
    return { value: m, done: false };
  }
}
Object.setPrototypeOf(Matches.prototype, IP);
delete Matches.prototype.constructor;
Object.defineProperty(Matches.prototype, Symbol.toStringTag, { value: "RegExp String Iterator", configurable: true });
def(RP, {
  [Symbol.matchAll](s) {
    if (!isObject(this)) throw new TypeError("Receiver is not an object");
    s = `${s}`;
    const C = speciesOf(this, RegExp), flags = `${this.flags}`, r = new C(this, flags);
    r.lastIndex = toLength(this.lastIndex);
    return new Matches(r, s, flags.includes("g"), isFull(flags));
  },
});
def(RegExp, { get [Symbol.species]() { return this; } });

def(Array, {
  async fromAsync(list, ...[f, self]) {
    if (f !== undefined) callable(f);
    let m = list[Symbol.asyncIterator], how = Symbol.asyncIterator, C = this, i = 0;
    if (m === undefined || m === null) { m = list[Symbol.iterator]; how = Symbol.iterator; }
    try { Reflect.construct(Object, [], C); } catch { C = Array; }
    const put = (r, value) => Object.defineProperty(r, i, { value, writable: true, enumerable: true, configurable: true });
    if (m !== undefined && m !== null) {
      callable(m);
      const r = new C();
      for await (const v of { [how]: () => apply(m, list, []) }) { put(r, f === undefined ? v : await apply(f, self, [v, i])); i++; }
      r.length = i;
      return r;
    }
    const o = Object(list), n = toLength(o.length), r = new C(n);
    for (; i < n; i++) { const v = await o[i]; put(r, f === undefined ? v : await apply(f, self, [v, i])); }
    r.length = n;
    return r;
  },
});
Object.defineProperty(Array.prototype, Symbol.unscopables, {
  configurable: true,
  value: Object.assign(Object.create(null), { at: true, copyWithin: true, entries: true, fill: true, find: true, findIndex: true, findLast: true, findLastIndex: true, flat: true, flatMap: true, includes: true, keys: true, toReversed: true, toSorted: true, toSpliced: true, values: true }),
});

// ── Typed arrays: what Array does, on their elements ──
const TA = Object.getPrototypeOf(Uint8Array), TP = TA.prototype, AP = Array.prototype;
for (const n of ["at", "every", "some", "forEach", "find", "findIndex", "findLast", "findLastIndex", "includes", "indexOf", "lastIndexOf", "join", "reduce", "reduceRight", "reverse", "copyWithin", "keys", "entries", "values"])
  def(TP, { [n]: native.typed(AP[n], n, AP[n].length) });
def(TP, { toString: AP.toString, [Symbol.iterator]: TP.values });
const kinds = {}, nameOf = Object.getOwnPropertyDescriptor(TP, Symbol.toStringTag).get;
for (const n of ["Int8", "Uint8", "Uint8Clamped", "Int16", "Uint16", "Int32", "Uint32", "Float16", "Float32", "Float64", "BigInt64", "BigUint64"]) kinds[n + "Array"] = g[n + "Array"];
const kindOf = (o) => {
  const n = apply(nameOf, o, []);
  if (n === undefined) throw new TypeError("this is not a typed array.");
  return kinds[n];
};
const isBig = (o) => apply(nameOf, o, [])[0] === "B";
const lengthOf = Object.getOwnPropertyDescriptor(TP, "length").get;
const look = native.typed(() => {}, "", 0); // throws when `this` has no elements any more
const { slice: plainSlice, subarray: plainPart, sort: plainSort } = TP;
const madeBy = (C, args) => {
  const r = new C(...args);
  apply(look, r, []);
  if (args.length === 1 && typeof args[0] === "number" && apply(lengthOf, r, []) < args[0]) throw new TypeError("The new typed array is too short");
  return r;
};
const like = (o, args) => {
  const K = kindOf(o), r = madeBy(speciesOf(o, K), args);
  if (isBig(r) !== isBig(o)) throw new TypeError("Cannot mix BigInt and other types, use explicit conversions");
  return r;
};
const start = (v, n) => { v = Math.trunc(+v) || 0; return v < 0 ? Math.max(0, n + v) : Math.min(v, n); };
def(TP, {
  map(f, self) {
    apply(look, this, []);
    callable(f);
    const n = apply(lengthOf, this, []), r = like(this, [n]);
    for (let i = 0; i < n; i++) r[i] = apply(f, self, [this[i], i, this]);
    return r;
  },
  filter(f, self) {
    apply(look, this, []);
    callable(f);
    const n = apply(lengthOf, this, []), out = [];
    for (let i = 0; i < n; i++) { const v = this[i]; if (apply(f, self, [v, i, this])) out.push(v); }
    const r = like(this, [out.length]);
    for (let i = 0; i < out.length; i++) r[i] = out[i];
    return r;
  },
  slice(from, to) {
    apply(look, this, []);
    const K = kindOf(this), n = apply(lengthOf, this, []);
    from = start(from, n);
    to = to === undefined ? n : start(to, n);
    if (speciesOf(this, K) === K) return apply(plainSlice, this, [from, to]);
    const many = Math.max(0, to - from), r = like(this, [many]);
    if (many > 0) {
      apply(look, this, []);
      to = Math.min(to, apply(lengthOf, this, []));
      for (let i = from; i < to; i++) r[i - from] = this[i];
    }
    return r;
  },
  subarray(from, to) {
    const K = kindOf(this);
    if (speciesOf(this, K) === K) return apply(plainPart, this, [from, to]);
    const p = apply(plainPart, this, [from, to]);
    return like(this, to === undefined && this.buffer.resizable ? [p.buffer, p.byteOffset] : [p.buffer, p.byteOffset, p.length]);
  },
  toReversed() { apply(look, this, []); return apply(plainSlice, this, []).reverse(); },
  toSorted(f) {
    if (f !== undefined) callable(f);
    apply(look, this, []);
    return apply(plainSort, apply(plainSlice, this, []), [f]);
  },
  with(i, v) {
    apply(look, this, []);
    const n = apply(lengthOf, this, []);
    i = Math.trunc(+i) || 0;
    if (i < 0) i += n;
    v = isBig(this) ? BigInt.asIntN(64, big(v)) : +v;
    if (i < 0 || i >= apply(lengthOf, this, [])) throw new RangeError("Invalid typed array index");
    const r = new (kindOf(this))(n);
    for (let k = 0; k < n; k++) r[k] = k === i ? v : this[k];
    return r;
  },
  toLocaleString(...a) {
    apply(look, this, []);
    const out = [], n = apply(lengthOf, this, []);
    for (let i = 0; i < n; i++) { const v = this[i]; out.push(v === undefined ? "" : `${v.toLocaleString(...a)}`); }
    return out.join(",");
  },
});
const big = (v) => { const b = new BigInt64Array(1); b[0] = v; return b[0]; };
def(TA, {
  from(list, f, self) {
    if (typeof this !== "function") throw new TypeError("this is not a constructor");
    if (f !== undefined) callable(f);
    const m = list[Symbol.iterator];
    let from = list;
    if (m !== undefined && m !== null) { from = []; const it = direct(apply(callable(m), list, [])); for (let v; (v = pull(it)) !== end; ) from.push(v); }
    const n = toLength(from.length), r = madeBy(this, [n]);
    for (let i = 0; i < n; i++) { const v = from[i]; r[i] = f === undefined ? v : apply(f, self, [v, i]); }
    return r;
  },
  of(...v) {
    if (typeof this !== "function") throw new TypeError("this is not a constructor");
    const r = madeBy(this, [v.length]);
    for (let i = 0; i < v.length; i++) r[i] = v[i];
    return r;
  },
  get [Symbol.species]() { return this; },
});

// ── Bytes as text ──
const plain64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const letters = { base64: plain64, base64url: plain64.slice(0, 62) + "-_" };
const bytes = (o) => {
  if (!isObject(o) || apply(nameOf, o, []) !== "Uint8Array") throw new TypeError("this is not a Uint8Array");
  return o;
};
const option = (o, name, list) => {
  const v = o[name];
  if (v === undefined) return list[0];
  if (!list.includes(v)) throw new TypeError(`Invalid value for ${name}`);
  return v;
};
const values = {};
for (const k in letters) { values[k] = {}; [...letters[k]].forEach((c, i) => { values[k][c] = i; }); }
// { read, out, error }: up to `most` bytes
const read64 = (s, alphabet, last, most) => {
  const out = [], known = values[alphabet], bad = (why) => ({ read, out, error: new SyntaxError(why) });
  let read = 0, i = 0, chunk = [];
  if (most === 0) return { read, out };
  const skip = () => { while (i < s.length && " \t\n\f\r".includes(s[i])) i++; };
  const flush = (strict) => {
    const [a, b, c] = chunk;
    if (strict && (chunk.length === 2 ? b & 15 : c & 3)) return false;
    out.push((a << 2 | b >> 4) & 255);
    if (chunk.length === 3) out.push((b << 4 | c >> 2) & 255);
    return true;
  };
  while (true) {
    skip();
    if (i === s.length) {
      if (chunk.length === 0) { read = i; return { read, out }; }
      if (last === "stop-before-partial") return { read, out };
      if (last === "strict" || chunk.length === 1) return bad("The base64 text ends too early");
      flush(false);
      read = i;
      return { read, out };
    }
    const c = s[i++];
    if (c === "=") {
      if (chunk.length < 2) return bad("Unexpected = in the base64 text");
      skip();
      if (chunk.length === 2) {
        if (i === s.length) return last === "stop-before-partial" ? { read, out } : bad("The base64 text ends too early");
        if (s[i] !== "=") return bad("One more = expected in the base64 text");
        i++;
        skip();
      }
      if (i < s.length) return bad("The base64 text goes on behind its end");
      if (!flush(last === "strict")) return bad("The base64 text has bits too many");
      read = i;
      return { read, out };
    }
    const v = Object.hasOwn(known, c) ? known[c] : -1;
    if (v < 0) return bad("Invalid character in the base64 text");
    const left = most - out.length;
    if (left === 1 && chunk.length === 2 || left === 2 && chunk.length === 3) return { read, out };
    chunk.push(v);
    if (chunk.length === 4) {
      const [a, b, d, e] = chunk;
      out.push((a << 2 | b >> 4) & 255, (b << 4 | d >> 2) & 255, (d << 6 | e) & 255);
      chunk = [];
      read = i;
      if (out.length === most) return { read, out };
    }
  }
};
const readHex = (s, most) => {
  const out = [];
  let read = 0;
  if (s.length % 2) return { read, out, error: new SyntaxError("The hex text has an odd length") };
  while (read < s.length && out.length < most) {
    const h = s.slice(read, read + 2);
    if (!/^[0-9a-fA-F]{2}$/.test(h)) return { read, out, error: new SyntaxError("Invalid character in the hex text") };
    out.push(parseInt(h, 16));
    read += 2;
  }
  return { read, out };
};
const text = (s) => { if (typeof s !== "string") throw new TypeError("The argument is not a string"); return s; };
const options64 = (o) => {
  o = optionsOf(o);
  return [option(o, "alphabet", ["base64", "base64url"]), option(o, "lastChunkHandling", ["loose", "strict", "stop-before-partial"])];
};
const stored = (to, r) => {
  for (let i = 0; i < r.out.length; i++) to[i] = r.out[i];
  if (r.error) throw r.error;
  return { read: r.read, written: r.out.length };
};
const whole64 = (r) => { if (r.error) throw r.error; return new Uint8Array(r.out); };
def(Uint8Array, {
  fromBase64(s, o) { text(s); return whole64(read64(s, ...options64(o), Infinity)); },
  fromHex(s) { return whole64(readHex(text(s), Infinity)); },
});
def(Uint8Array.prototype, {
  toBase64(o) {
    bytes(this);
    o = optionsOf(o);
    const l = letters[option(o, "alphabet", ["base64", "base64url"])], bare = !!o.omitPadding;
    apply(look, this, []);
    const n = apply(lengthOf, this, []), out = [];
    for (let i = 0; i < n; i += 3) {
      const a = this[i], b = this[i + 1], c = this[i + 2];
      out.push(l[a >> 2] + l[(a & 3) << 4 | b >> 4] + (i + 1 < n ? l[(b & 15) << 2 | c >> 6] : bare ? "" : "=") + (i + 2 < n ? l[c & 63] : bare ? "" : "="));
    }
    return out.join("");
  },
  toHex() {
    apply(look, bytes(this), []);
    const n = apply(lengthOf, this, []), out = [];
    for (let i = 0; i < n; i++) out.push((this[i] < 16 ? "0" : "") + this[i].toString(16));
    return out.join("");
  },
  setFromBase64(s, o) {
    bytes(this);
    text(s);
    const how = options64(o);
    apply(look, this, []);
    return stored(this, read64(s, ...how, apply(lengthOf, this, [])));
  },
  setFromHex(s) {
    bytes(this);
    text(s);
    apply(look, this, []);
    return stored(this, readHex(s, apply(lengthOf, this, [])));
  },
});

// ── References: they hold on, which the standard allows ──
const goes = (o) => isObject(o) || typeof o === "symbol" && Symbol.keyFor(o) === undefined;
class WeakRef {
  #o;
  constructor(o) { if (!goes(o)) throw new TypeError("WeakRef: target must be an object"); this.#o = o; }
  deref() { return this.#o; }
}
class FinalizationRegistry {
  #tokens = new WeakMap();
  constructor(f) { callable(f); }
  register(o, held, ...[token]) {
    const tokens = this.#tokens;
    if (!goes(o)) throw new TypeError("FinalizationRegistry.prototype.register: invalid target");
    if (o === held) throw new TypeError("FinalizationRegistry.prototype.register: target and holdings must not be the same");
    if (goes(token)) tokens.set(token, true); else if (token !== undefined) throw new TypeError("FinalizationRegistry.prototype.register: invalid unregister token");
  }
  unregister(token) {
    const tokens = this.#tokens;
    if (!goes(token)) throw new TypeError("FinalizationRegistry.prototype.unregister: invalid unregister token");
    return tokens.delete(token);
  }
}
def(g, { WeakRef, FinalizationRegistry });

// ── What is given back at the end ──
const joined = (bad, e, why) => (bad ? new SuppressedError(e, why) : e);
class DisposableStack {
  #list = [];
  #open() { const l = this.#list; if (l === null) throw new ReferenceError("The DisposableStack was disposed already"); return l; }
  use(v) {
    const l = this.#open();
    if (v === undefined || v === null) return v;
    if (!isObject(v)) throw new TypeError("The value is not an object");
    const f = callable(v[Symbol.dispose]);
    l.push(() => apply(f, v, []));
    return v;
  }
  adopt(v, f) { const l = this.#open(); callable(f); l.push(() => apply(f, undefined, [v])); return v; }
  defer(f) { const l = this.#open(); callable(f); l.push(() => apply(f, undefined, [])); }
  move() { const l = this.#open(), r = new DisposableStack(); r.#list = l; this.#list = null; return r; }
  dispose() {
    const l = this.#list;
    if (l === null) return;
    this.#list = null;
    let bad = false, why;
    for (let i = l.length - 1; i >= 0; i--) try { l[i](); } catch (e) { why = joined(bad, e, why); bad = true; }
    if (bad) throw why;
  }
  get disposed() { return this.#list === null; }
}
class AsyncDisposableStack {
  #list = [];
  #open() { const l = this.#list; if (l === null) throw new ReferenceError("The AsyncDisposableStack was disposed already"); return l; }
  use(v) {
    const l = this.#open();
    if (v === undefined || v === null) { l.push(null); return v; }
    if (!isObject(v)) throw new TypeError("The value is not an object");
    let f = v[Symbol.asyncDispose];
    if (f === undefined || f === null) {
      const plain = callable(v[Symbol.dispose]);
      f = function () { apply(plain, this, []); };
    } else callable(f);
    l.push(() => apply(f, v, []));
    return v;
  }
  adopt(v, f) { const l = this.#open(); callable(f); l.push(() => apply(f, undefined, [v])); return v; }
  defer(f) { const l = this.#open(); callable(f); l.push(() => apply(f, undefined, [])); }
  move() { const l = this.#open(), r = new AsyncDisposableStack(); r.#list = l; this.#list = null; return r; }
  async disposeAsync() {
    const l = this.#list;
    if (l === null) return;
    this.#list = null;
    let bad = false, why, wait = false;
    for (let i = l.length - 1; i >= 0; i--) {
      if (l[i] === null) { wait = true; continue; }
      try { await l[i](); wait = false; } catch (e) { why = joined(bad, e, why); bad = true; }
    }
    if (wait) await undefined;
    if (bad) throw why;
  }
  get disposed() { return this.#list === null; }
}
def(DisposableStack.prototype, { [Symbol.dispose]: DisposableStack.prototype.dispose });
def(AsyncDisposableStack.prototype, { [Symbol.asyncDispose]: AsyncDisposableStack.prototype.disposeAsync });
def(g, { DisposableStack, AsyncDisposableStack });
for (const C of [WeakRef, FinalizationRegistry, DisposableStack, AsyncDisposableStack]) Object.defineProperty(C.prototype, Symbol.toStringTag, { value: C.name, configurable: true });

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
def(Number.prototype, { toLocaleString(...[l, o]) { return (l === undefined && o === undefined ? plainNumber : new NumberFormat(l, o)).format(this.valueOf()); } });
def(BigInt.prototype, { toLocaleString(...[l, o]) { return new NumberFormat(l, o).format(this.valueOf()); } });
def(Array.prototype, {
  toLocaleString(...a) {
    if (this === undefined || this === null) throw new TypeError("Array.prototype.toLocaleString called on null or undefined");
    const o = Object(this), n = toLength(o.length);
    let s = "";
    for (let i = 0; i < n; i++) { const v = o[i]; s += (i ? "," : "") + (v === undefined || v === null ? "" : `${v.toLocaleString(...a)}`); }
    return s;
  },
});
def(String.prototype, {
  localeCompare(b, ...[l, o]) { return o ? new Collator(l, o).compare(this, b) : compare.call(this, b); },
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

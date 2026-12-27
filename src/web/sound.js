// Sound, the microphone and the camera, over the nodes of the mixer (S).
"use strict";
(function ($, { def, missing, str, DOMException, kind, Event, EventTarget, handlers, fire, simple, Blob, bytes, blobs }) {
const S = $.sound, K = Symbol("sound");
const bad = (name, m) => new DOMException(m, name);
const later = (f, ms = 0) => $.timer(f, ms, false);
const number = (v) => { v = +v; if (!Number.isFinite(v)) throw new TypeError("The provided float value is non-finite."); return v; };
const inside = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
const big = 3.4028234663852886e38;

/** Whether the page is heard; it waits until the app has said so. */
const ears = [];
const earshot = () => new Promise((ok) => { const h = S.open(); if (h === null) ears.push(ok); else ok(h); });
/** What sounds now, by its number in the mixer: nodes that end, and elements. */
const playing = new Map();

// ── Parameters ──
class AudioParam {
  get value() { const p = this[K]; return p.f ? p.v : Math.fround(inside(S.value(p.h, p.k), p.lo, p.hi)); }
  set value(v) { const p = this[K]; v = number(v); if (p.f) { p.v = v; p.f(); } else S.put(p.h, p.k, v); }
  get defaultValue() { return this[K].d; } get minValue() { return Math.fround(this[K].lo); } get maxValue() { return Math.fround(this[K].hi); }
  get automationRate() { return this[K].rate ?? "a-rate"; } set automationRate(v) { if (v === "a-rate" || v === "k-rate") this[K].rate = v; }
  setValueAtTime(v, t) { return plan(this, 0, number(v), t); }
  linearRampToValueAtTime(v, t) { return plan(this, 1, number(v), t); }
  exponentialRampToValueAtTime(v, t) { v = number(v); if (!v) throw new RangeError("Failed to execute 'exponentialRampToValueAtTime' on 'AudioParam': The float target value provided (0) should not be in the range (-1.40130e-45, 1.40130e-45)."); return plan(this, 2, v, t); }
  setTargetAtTime(v, t, c) { c = number(c); if (c < 0) throw new RangeError("The time constant must not be negative."); return plan(this, c ? 3 : 0, number(v), t, c); }
  setValueCurveAtTime(l, t, d) {
    t = number(t); d = number(d); l = Array.from(l, number);
    if (l.length < 2) throw bad("InvalidStateError", "The curve has fewer than two values.");
    if (d <= 0) throw new RangeError("The duration must be positive.");
    const n = Math.min(l.length, 1024);
    for (let i = 0; i < n; i++) plan(this, i ? 1 : 0, l[Math.round((i * (l.length - 1)) / (n - 1))], t + (d * i) / (n - 1));
    return this;
  }
  cancelScheduledValues(t) { const p = this[K]; if (!p.f) S.forget(p.h, p.k, number(t), false); return this; }
  cancelAndHoldAtTime(t) { const p = this[K]; if (!p.f) S.forget(p.h, p.k, number(t), true); return this; }
}
const plan = (o, how, v, t, c = 0) => {
  const p = o[K];
  t = number(t);
  if (t < 0) throw new RangeError("The time must not be negative.");
  if (p.f) { if (how || t > p.ctx.currentTime + 0.05) missing("Moving a sound in space over time"); o.value = v; return o; }
  if (!S.plan(p.h, p.k, how, v, t, c)) throw bad("QuotaExceededError", "There are too many changes of parameters.");
  return o;
};
/** Parameter k of a node, from an option of the same name. */
const knob = (n, name, k, d, o, lo = -big, hi = big) => {
  const p = Object.create(AudioParam.prototype), { h, ctx } = n[K];
  def(p, { [K]: { h, k, d, lo, hi, ctx } });
  S.put(h, k, o?.[name] === undefined ? d : number(o[name]));
  Object.defineProperty(n, name, { value: p, enumerable: true });
};
/** One that is only a number: `f` works out what follows from it. */
const loose = (ctx, d, f) => { const p = Object.create(AudioParam.prototype); def(p, { [K]: { v: d, d, lo: -big, hi: big, ctx, f } }); return p; };

// ── Nodes ──
const GAIN = 2, TONE = 3, BUFFER = 4, CONSTANT = 5, DELAY = 6, FILTER = 7, PAN = 8, SQUEEZE = 9, SHAPER = 10, ECHO = 11, METER = 12, SPLIT = 13, JOIN = 14, STREAM = 15, TAP = 16;
class AudioNode extends EventTarget {
  constructor(ctx, what, ins = 1, outs = 1, x = 0) {
    super();
    if (!(ctx instanceof BaseAudioContext) || typeof what !== "number") throw new TypeError("Illegal constructor");
    const h = what === 1 ? S.end(ctx[K].c) : S.node(what, ctx[K].c, x);
    if (h === null) throw bad("NotSupportedError", "There are too many nodes of sound.");
    def(this, { [K]: { h, ctx, ins, outs, what } });
  }
  get context() { return this[K].ctx; } get numberOfInputs() { return this[K].ins; } get numberOfOutputs() { return this[K].outs; }
  get channelCount() { return this[K].count ?? 2; } set channelCount(v) { this[K].count = v >>> 0; }
  get channelCountMode() { return this[K].mode ?? "max"; } set channelCountMode(v) { this[K].mode = str(v); }
  get channelInterpretation() { return this[K].sense ?? "speakers"; } set channelInterpretation(v) { this[K].sense = str(v); }
  connect(to, out = 0, into = 0) {
    const a = this[K], b = to?.[K];
    if (!(to instanceof AudioNode || to instanceof AudioParam) || !b) throw new TypeError("Failed to execute 'connect' on 'AudioNode': parameter 1 is not of type 'AudioNode'.");
    if (b.ctx !== a.ctx) throw bad("InvalidAccessError", "Failed to execute 'connect' on 'AudioNode': cannot connect to an AudioNode belonging to a different audio context.");
    if ((out >>>= 0) >= a.outs) throw bad("IndexSizeError", `Failed to execute 'connect' on 'AudioNode': output index (${out}) exceeds number of outputs (${a.outs}).`);
    if (to instanceof AudioNode && (into >>>= 0) >= b.ins) throw bad("IndexSizeError", `Failed to execute 'connect' on 'AudioNode': input index (${into}) exceeds number of inputs (${b.ins}).`);
    const ret = to instanceof AudioNode ? to : undefined;
    if (b.f) { missing("Moving a sound in space with another sound"); return ret; }
    if (b.what === JOIN && into > 1) missing("Sound with more than two channels");
    // (a third channel is always silent)
    else if (!(a.what === SPLIT && out > 1) && !S.wire(a.h, a.what === SPLIT ? out : 255, b.h, port(to, into)) && a.ctx.state !== "closed") throw bad("NotSupportedError", "There are too many connections between nodes of sound.");
    return ret;
  }
  disconnect(a, b, c) {
    const me = this[K];
    if (a === undefined) S.unwire(me.h);
    else if (typeof a === "number") { if (a >>> 0 >= me.outs) throw bad("IndexSizeError", "The output index is out of range."); S.unwire(me.h, me.what === SPLIT ? a : undefined); }
    else S.unwire(me.h, b === undefined || me.what !== SPLIT ? undefined : b, a[K].h, a instanceof AudioParam || (c !== undefined && a[K].what === JOIN) ? port(a, c) : undefined);
  }
}
const port = (to, i) => (to instanceof AudioParam ? 100 + to[K].k : to[K].what === JOIN ? i : 0);
const options = (n, o, names) => { for (const k of names.split(" ")) if (o?.[k] !== undefined) n[k] = o[k]; };
class AudioDestinationNode extends AudioNode { constructor(ctx) { super(ctx, 1, 1, 0); } get maxChannelCount() { return 2; } }
class GainNode extends AudioNode { constructor(ctx, o) { super(ctx, GAIN); knob(this, "gain", 0, 1, o); } }
class DelayNode extends AudioNode {
  constructor(ctx, o) {
    const most = number(o?.maxDelayTime ?? 1);
    if (!(most > 0 && most < 180)) throw bad("NotSupportedError", "The longest delay must be between 0 and 180 seconds.");
    super(ctx, DELAY, 1, 1, Math.ceil(most * ctx.sampleRate));
    knob(this, "delayTime", 0, 0, o, 0, most);
  }
}
class StereoPannerNode extends AudioNode { constructor(ctx, o) { super(ctx, PAN); S.put(this[K].h, 1, 1); knob(this, "pan", 0, 0, o, -1, 1); } }
const FILTERS = ["lowpass", "highpass", "bandpass", "lowshelf", "highshelf", "peaking", "notch", "allpass"];
class BiquadFilterNode extends AudioNode {
  constructor(ctx, o) {
    super(ctx, FILTER);
    knob(this, "frequency", 0, 350, o, 0, ctx.sampleRate / 2); knob(this, "detune", 1, 0, o, -153600, 153600); knob(this, "Q", 2, 1, o); knob(this, "gain", 3, 0, o, -big, 1541);
    this[K].type = "lowpass";
    options(this, o, "type");
  }
  get type() { return this[K].type; } set type(v) { const i = FILTERS.indexOf(v = str(v)); if (i >= 0) { this[K].type = v; S.form(this[K].h, i); } }
  getFrequencyResponse(f, m, p) { if (!S.response(this[K].h, f, m, p)) throw bad("InvalidAccessError", "The arrays must be Float32Arrays of the same length."); }
}
class DynamicsCompressorNode extends AudioNode {
  constructor(ctx, o) { super(ctx, SQUEEZE); knob(this, "threshold", 0, -24, o, -100, 0); knob(this, "knee", 1, 30, o, 0, 40); knob(this, "ratio", 2, 12, o, 1, 20); knob(this, "attack", 3, 0.003, o, 0, 1); knob(this, "release", 4, 0.25, o, 0, 1); }
  get reduction() { return S.level(this[K].h); }
}
class WaveShaperNode extends AudioNode {
  constructor(ctx, o) { super(ctx, SHAPER); this[K].over = "none"; options(this, o, "curve oversample"); }
  get curve() { return this[K].curve ?? null; }
  set curve(v) {
    const c = v === null || v === undefined ? null : new Float32Array(v);
    if (c && c.length < 2) throw bad("InvalidStateError", "The curve has fewer than two values.");
    this[K].curve = c;
    S.use(this[K].h, c ? S.wave([c], 48000, 0) : 0);
  }
  get oversample() { return this[K].over; } set oversample(v) { if (["none", "2x", "4x"].includes(v)) this[K].over = v; }
}
class ConvolverNode extends AudioNode {
  constructor(ctx, o) { super(ctx, ECHO); this[K].normal = !o?.disableNormalization; options(this, o, "buffer"); }
  get buffer() { return this[K].buffer ?? null; }
  set buffer(b) {
    if (b && b.sampleRate !== this.context.sampleRate) throw bad("NotSupportedError", "The buffer has another sample rate than the context.");
    this[K].buffer = b;
    S.echo(this[K].h, b ? upload(b) : 0, this[K].normal);
  }
  get normalize() { return this[K].normal; } set normalize(v) { this[K].normal = !!v; }
}
class AnalyserNode extends AudioNode {
  constructor(ctx, o) { super(ctx, METER); Object.assign(this[K], { size: 2048, lo: -100, hi: -30, smooth: 0.8 }); options(this, o, "fftSize"); if (o?.maxDecibels > -100) options(this, o, "maxDecibels minDecibels"); else options(this, o, "minDecibels maxDecibels"); options(this, o, "smoothingTimeConstant"); }
  get fftSize() { return this[K].size; } set fftSize(v) { v >>>= 0; if (v < 32 || v > 32768 || v & (v - 1)) throw bad("IndexSizeError", `Failed to set the 'fftSize' property on 'AnalyserNode': The value provided (${v}) is not a power of two between 32 and 32768.`); this[K].size = v; }
  get frequencyBinCount() { return this[K].size / 2; }
  get minDecibels() { return this[K].lo; } set minDecibels(v) { if (number(v) >= this[K].hi) throw bad("IndexSizeError", "minDecibels must be less than maxDecibels."); this[K].lo = +v; }
  get maxDecibels() { return this[K].hi; } set maxDecibels(v) { if (number(v) <= this[K].lo) throw bad("IndexSizeError", "maxDecibels must be more than minDecibels."); this[K].hi = +v; }
  get smoothingTimeConstant() { return this[K].smooth; } set smoothingTimeConstant(v) { if (!(v >= 0 && v <= 1)) throw bad("IndexSizeError", "The smoothing must be between 0 and 1."); this[K].smooth = +v; }
  getFloatTimeDomainData(a) { meter(this, 0, a); } getByteTimeDomainData(a) { meter(this, 1, a); } getFloatFrequencyData(a) { meter(this, 2, a); } getByteFrequencyData(a) { meter(this, 3, a); }
}
const meter = (n, what, a) => { const m = n[K]; S.read(m.h, what, a, m.size, m.smooth, m.lo, m.hi); };
class ChannelSplitterNode extends AudioNode { constructor(ctx, o) { super(ctx, SPLIT, 1, inside(o?.numberOfOutputs ?? 6, 1, 32)); } }
class ChannelMergerNode extends AudioNode { constructor(ctx, o) { super(ctx, JOIN, inside(o?.numberOfInputs ?? 6, 1, 32)); } }

// Sources
class AudioScheduledSourceNode extends AudioNode {
  start(t = 0) { begin(this); S.start(this[K].h, moment(t), 0); }
  stop(t = 0) { if (!this[K].begun) throw bad("InvalidStateError", "Failed to execute 'stop' on 'AudioScheduledSourceNode': cannot call stop without calling start first."); S.stop(this[K].h, moment(t)); }
}
handlers(AudioScheduledSourceNode.prototype, ["ended"]);
const moment = (t) => { t = number(t); if (t < 0) throw new RangeError("The time must not be negative."); return t; };
const begin = (n) => {
  const k = n[K];
  if (k.begun) throw bad("InvalidStateError", "Failed to execute 'start' on 'AudioScheduledSourceNode': cannot call start more than once.");
  k.begun = true;
  if (k.ctx.state !== "closed") playing.set(S.index(k.h), n);
};
class OscillatorNode extends AudioScheduledSourceNode {
  constructor(ctx, o) { super(ctx, TONE, 0); knob(this, "frequency", 0, 440, o, -ctx.sampleRate / 2, ctx.sampleRate / 2); knob(this, "detune", 1, 0, o, -153600, 153600); this[K].type = "sine"; if (o?.periodicWave) this.setPeriodicWave(o.periodicWave); else options(this, o, "type"); }
  get type() { return this[K].type; }
  set type(v) {
    const i = ["sine", "square", "sawtooth", "triangle"].indexOf(v = str(v));
    if (i >= 0) { this[K].type = v; S.form(this[K].h, i); } else if (v === "custom") throw bad("InvalidStateError", "Failed to set the 'type' property on 'OscillatorNode': 'type' cannot be set directly to 'custom'. Use setPeriodicWave() to create a custom Oscillator type.");
  }
  setPeriodicWave(w) { const k = w?.[K]; if (!k?.turn) throw new TypeError("Failed to execute 'setPeriodicWave' on 'OscillatorNode': parameter 1 is not of type 'PeriodicWave'."); k.id = S.wave([k.turn], 48000, k.id); S.use(this[K].h, k.id); S.form(this[K].h, 4); this[K].type = "custom"; }
}
class PeriodicWave {
  constructor(ctx, o = {}) {
    const n = (o.real ?? o.imag)?.length ?? 2, l = (x) => (x ? new Float32Array(x) : new Float32Array(n)), re = l(o.real), im = l(o.imag);
    if (!o.real && !o.imag) im[1] = 1;
    if (re.length !== im.length || n < 2) throw bad("IndexSizeError", "The real and the imaginary part must have the same length of at least 2.");
    def(this, { [K]: { turn: S.turn(re, im, !o.disableNormalization), id: 0 } });
  }
}
class ConstantSourceNode extends AudioScheduledSourceNode { constructor(ctx, o) { super(ctx, CONSTANT, 0); knob(this, "offset", 0, 1, o); } }
class AudioBuffer {
  constructor(o) {
    const n = o.length >>> 0, c = (o.numberOfChannels ?? 1) >>> 0, r = number(o.sampleRate);
    if (!n || !c || c > 32 || r < 3000 || r > 768000) throw bad("NotSupportedError", `Failed to create an AudioBuffer: ${c} channels of ${n} frames at ${r} Hz are not possible.`);
    def(this, { [K]: { d: o[K] ?? Array.from({ length: c }, () => new Float32Array(n)), id: 0, n, r } });
  }
  get length() { return this[K].n; } get sampleRate() { return this[K].r; } get duration() { return this[K].n / this[K].r; } get numberOfChannels() { return this[K].d.length; }
  getChannelData(i) { const d = this[K].d[i >>> 0]; if (!d) throw bad("IndexSizeError", `Failed to execute 'getChannelData' on 'AudioBuffer': channel index (${i}) exceeds number of channels (${this[K].d.length}).`); return d; }
  copyFromChannel(to, c, at = 0) { const d = this.getChannelData(c); to.set(d.subarray(at, at + to.length)); }
  copyToChannel(from, c, at = 0) { const d = this.getChannelData(c); if (at < d.length) d.set(from.subarray(0, d.length - at), at); }
}
/** Its samples as they are now; the mixer keeps those that did not change. */
const upload = (b) => { const k = b[K]; k.id = S.wave(k.d, k.r, k.id); if (!k.id) throw bad("NotSupportedError", "There is no more memory for sounds."); return k.id; };
class AudioBufferSourceNode extends AudioScheduledSourceNode {
  constructor(ctx, o) { super(ctx, BUFFER, 0); knob(this, "playbackRate", 0, 1, o); knob(this, "detune", 1, 0, o); Object.assign(this[K], { buffer: null, loop: false, a: 0, b: 0 }); options(this, o, "buffer loop loopStart loopEnd"); }
  get buffer() { return this[K].buffer; }
  set buffer(b) {
    const k = this[K];
    if (b !== null && !(b instanceof AudioBuffer)) throw new TypeError("Failed to set the 'buffer' property on 'AudioBufferSourceNode': Failed to convert value to 'AudioBuffer'.");
    if (b && k.set) throw bad("InvalidStateError", "Failed to set the 'buffer' property on 'AudioBufferSourceNode': Cannot set buffer to non-null after it has been already been set to a non-null buffer");
    k.buffer = b;
    if (b) { k.set = true; if (k.begun) S.use(k.h, upload(b)); }
  }
  get loop() { return this[K].loop; } set loop(v) { this[K].loop = !!v; looped(this[K]); }
  get loopStart() { return this[K].a; } set loopStart(v) { this[K].a = number(v); looped(this[K]); }
  get loopEnd() { return this[K].b; } set loopEnd(v) { this[K].b = number(v); looped(this[K]); }
  start(t = 0, from = 0, long) { t = moment(t); from = moment(from); if (long !== undefined) long = moment(long); begin(this); const k = this[K]; if (k.buffer) S.use(k.h, upload(k.buffer)); S.start(k.h, t, from, long); }
}
const looped = (k) => S.loop(k.h, k.loop, k.a, k.b);

// In space
const three = (o, names, f) => { for (const [name, d] of names) Object.defineProperty(o, name, { value: loose(o.context ?? o[K].ctx, d, f), enumerable: true }); };
class AudioListener {
  constructor(ctx) { if (!(ctx instanceof BaseAudioContext)) throw new TypeError("Illegal constructor"); def(this, { [K]: { ctx, near: [] } }); three(this, [["positionX", 0], ["positionY", 0], ["positionZ", 0], ["forwardX", 0], ["forwardY", 0], ["forwardZ", -1], ["upX", 0], ["upY", 1], ["upZ", 0]], () => { for (const n of this[K].near) stand(n); }); }
  setPosition(x, y, z) { this.positionX.value = x; this.positionY.value = y; this.positionZ.value = z; }
  setOrientation(x, y, z, a, b, c) { this.forwardX.value = x; this.forwardY.value = y; this.forwardZ.value = z; this.upX.value = a; this.upY.value = b; this.upZ.value = c; }
}
class PannerNode extends AudioNode {
  constructor(ctx, o) {
    super(ctx, PAN);
    Object.assign(this[K], { panningModel: "equalpower", distanceModel: "inverse", refDistance: 1, maxDistance: 10000, rolloffFactor: 1, coneInnerAngle: 360, coneOuterAngle: 360, coneOuterGain: 0 });
    three(this, [["positionX", o?.positionX ?? 0], ["positionY", o?.positionY ?? 0], ["positionZ", o?.positionZ ?? 0], ["orientationX", o?.orientationX ?? 1], ["orientationY", o?.orientationY ?? 0], ["orientationZ", o?.orientationZ ?? 0]], () => stand(this));
    options(this, o, "panningModel distanceModel refDistance maxDistance rolloffFactor coneInnerAngle coneOuterAngle coneOuterGain");
    // (when the listener moves, the newest of them follow)
    const near = ctx.listener[K].near;
    if (near.push(this) > 256) near.shift();
    stand(this);
  }
  setPosition(x, y, z) { this.positionX.value = x; this.positionY.value = y; this.positionZ.value = z; }
  setOrientation(x, y, z) { this.orientationX.value = x; this.orientationY.value = y; this.orientationZ.value = z; }
}
for (const k of ["panningModel", "distanceModel", "refDistance", "maxDistance", "rolloffFactor", "coneInnerAngle", "coneOuterAngle", "coneOuterGain"]) Object.defineProperty(PannerNode.prototype, k, { get() { return this[K][k]; }, set(v) { this[K][k] = typeof this[K][k] === "string" ? str(v) : number(v); stand(this); }, configurable: true, enumerable: true });
const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2], cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
const unit = (a) => { const l = Math.hypot(...a); return l > 1e-9 ? a.map((x) => x / l) : null; };
const vec = (o, k) => ["X", "Y", "Z"].map((x) => o[k + x][K].v);
/** Where a sound stands, as a side and a loudness. */
const stand = (n) => {
  const k = n[K];
  if (!n.orientationZ) return;
  const l = n.context.listener, d = vec(n, "position").map((x, i) => x - vec(l, "position")[i]), far = Math.hypot(...d);
  const r = Math.max(0, k.refDistance), roll = Math.max(0, k.rolloffFactor), most = Math.max(k.maxDistance, r);
  let gain = k.distanceModel === "linear" ? (most > r ? 1 - (Math.min(1, roll) * (inside(far, r, most) - r)) / (most - r) : 1) : r === 0 ? 0 : k.distanceModel === "exponential" ? (Math.max(far, r) / r) ** -roll : r / (r + roll * (Math.max(far, r) - r));
  const to = unit(d), face = unit(vec(n, "orientation"));
  if (to && face && (k.coneInnerAngle < 360 || k.coneOuterAngle < 360)) {
    const a = (Math.acos(inside(-dot(to, face), -1, 1)) * 180) / Math.PI, i = Math.abs(k.coneInnerAngle) / 2, o = Math.abs(k.coneOuterAngle) / 2;
    gain *= a <= i ? 1 : a >= o ? k.coneOuterGain : 1 + ((k.coneOuterGain - 1) * (a - i)) / (o - i);
  }
  let side = 0;
  const f = unit(vec(l, "forward")), right = f && unit(cross(f, vec(l, "up")));
  if (to && right) {
    const up = cross(right, f), h = dot(to, up), flat = unit(to.map((x, i) => x - h * up[i]));
    if (flat) {
      let a = (Math.acos(inside(dot(flat, right), -1, 1)) * 180) / Math.PI;
      if (dot(flat, f) < 0) a = 360 - a;
      a = a <= 270 ? 90 - a : 450 - a;
      side = (a < -90 ? -180 - a : a > 90 ? 180 - a : a) / 90;
    }
  }
  S.put(k.h, 0, side); S.put(k.h, 1, gain);
};

// ── Contexts ──
class BaseAudioContext extends EventTarget {
  constructor(hz, live) {
    super();
    if (typeof live !== "boolean") throw new TypeError("Illegal constructor");
    const c = S.context(hz, live);
    if (c === null) throw bad("NotSupportedError", "Failed to construct 'AudioContext': The number of audio contexts is at its maximum. Close some.");
    def(this, { [K]: { c, rate: hz, state: "suspended", want: live, waits: [], live } });
    this[K].end = new AudioDestinationNode(this);
    this[K].ear = new AudioListener(this);
  }
  get sampleRate() { return this[K].rate; } get destination() { return this[K].end; } get listener() { return this[K].ear; } get state() { return this[K].state; }
  get currentTime() { return this[K].stopped ?? S.time(this[K].c); }
  get audioWorklet() { return { addModule() { missing("AudioWorklet"); return Promise.reject(bad("NotSupportedError", "AudioWorklet is not supported in this viewer.")); } }; }
  createGain() { return new GainNode(this); } createOscillator() { return new OscillatorNode(this); } createBiquadFilter() { return new BiquadFilterNode(this); } createDelay(maxDelayTime = 1) { return new DelayNode(this, { maxDelayTime }); } createStereoPanner() { return new StereoPannerNode(this); } createPanner() { return new PannerNode(this); } createDynamicsCompressor() { return new DynamicsCompressorNode(this); } createWaveShaper() { return new WaveShaperNode(this); } createConvolver() { return new ConvolverNode(this); } createAnalyser() { return new AnalyserNode(this); } createBufferSource() { return new AudioBufferSourceNode(this); } createConstantSource() { return new ConstantSourceNode(this); }
  createChannelSplitter(numberOfOutputs = 6) { return new ChannelSplitterNode(this, { numberOfOutputs }); } createChannelMerger(numberOfInputs = 6) { return new ChannelMergerNode(this, { numberOfInputs }); }
  createPeriodicWave(real, imag, o) { return new PeriodicWave(this, { real, imag, ...o }); }
  createBuffer(numberOfChannels, length, sampleRate) { return new AudioBuffer({ numberOfChannels, length, sampleRate }); }
  createIIRFilter() { missing("The IIR filter"); throw bad("NotSupportedError", "The IIR filter is not supported in this viewer."); }
  createScriptProcessor() { missing("Sound made by a script (ScriptProcessor)"); throw bad("NotSupportedError", "ScriptProcessor is not supported in this viewer."); }
  decodeAudioData(b, ok, no) {
    const p = new Promise((yes, fail) => later(() => {
      const d = b instanceof ArrayBuffer ? S.decode(new Uint8Array(b), this.sampleRate) : null;
      if (d) return yes(new AudioBuffer({ length: d[0].length, numberOfChannels: d.length, sampleRate: this.sampleRate, [K]: d }));
      $.say(3, "This sound cannot be decoded: it is neither WAV nor MP3, or it is damaged.");
      fail(bad("EncodingError", "Unable to decode audio data"));
    }));
    if (ok || no) p.then(ok, no ?? (() => {}));
    return p;
  }
}
handlers(BaseAudioContext.prototype, ["statechange"]);
const contexts = new Set();
/** Goes on when it is wanted and the page is heard. */
const settle = (ctx) => {
  const k = ctx[K];
  if (k.state === "closed") return;
  const s = k.want && S.heard() ? "running" : "suspended";
  S.state(k.c, s === "running" ? 1 : 0);
  if (s === "running") for (const ok of k.waits.splice(0)) ok();
  if (s !== k.state) { k.state = s; simple(ctx, "statechange"); }
};
class AudioContext extends BaseAudioContext {
  constructor(o) {
    super(48000, true);
    if (o?.sampleRate && o.sampleRate !== 48000) missing("A sample rate other than 48000 Hz for an AudioContext");
    contexts.add(this);
    earshot().then(() => settle(this));
  }
  get baseLatency() { return 128 / 48000; } get outputLatency() { return S.late(); }
  getOutputTimestamp() { return { contextTime: Math.max(0, this.currentTime - S.late()), performanceTime: performance.now() }; }
  resume() {
    const k = this[K];
    if (k.state === "closed") return Promise.reject(bad("InvalidStateError", "Cannot resume a closed AudioContext."));
    k.want = true;
    const p = new Promise((ok) => k.waits.push(ok));
    earshot().then(() => settle(this));
    return p;
  }
  suspend() { if (this.state === "closed") return Promise.reject(bad("InvalidStateError", "Cannot suspend a closed AudioContext.")); this[K].want = false; settle(this); return Promise.resolve(); }
  close() {
    const k = this[K];
    if (k.state === "closed") return Promise.reject(bad("InvalidStateError", "Cannot close a closed AudioContext."));
    closed(this);
    contexts.delete(this);
    return Promise.resolve();
  }
  createMediaElementSource(mediaElement) { return new MediaElementAudioSourceNode(this, { mediaElement }); }
  createMediaStreamSource(mediaStream) { return new MediaStreamAudioSourceNode(this, { mediaStream }); }
  createMediaStreamDestination() { return new MediaStreamAudioDestinationNode(this); }
}
const closed = (ctx) => { const k = ctx[K]; k.stopped = ctx.currentTime; for (const [i, n] of playing) if (n[K]?.ctx === ctx) playing.delete(i); S.state(k.c, 2); k.state = "closed"; simple(ctx, "statechange"); };
const OfflineAudioCompletionEvent = kind("OfflineAudioCompletionEvent", Event, { renderedBuffer: null });
class OfflineAudioContext extends BaseAudioContext {
  constructor(o, length, sampleRate) {
    if (typeof o !== "object") o = { numberOfChannels: o, length, sampleRate };
    const b = new AudioBuffer(o);
    if (b.numberOfChannels > 2) missing("Sound with more than two channels");
    super(b.sampleRate, false);
    this[K].b = b;
  }
  get length() { return this[K].b.length; }
  startRendering() {
    const k = this[K];
    if (k.begun) return Promise.reject(bad("InvalidStateError", "Cannot call startRendering more than once."));
    k.begun = true; k.state = "running";
    simple(this, "statechange");
    return new Promise((ok) => {
      const go = (at) => {
        at = S.render(k.c, k.b[K].d, at);
        if (at < k.b.length) return later(() => go(at));
        rang();
        closed(this);
        fire(this, OfflineAudioCompletionEvent, "complete", { renderedBuffer: k.b });
        ok(k.b);
      };
      go(0);
    });
  }
  suspend() { missing("Halting an OfflineAudioContext"); return Promise.reject(bad("NotSupportedError", "Not supported in this viewer.")); }
  resume() { return Promise.reject(bad("InvalidStateError", "It is not halted.")); }
}
handlers(OfflineAudioContext.prototype, ["complete"]);

// ── <audio>, and <video> for a camera ──
class MediaError { constructor(code, message) { this.code = code; this.message = message; } }
def(MediaError, { MEDIA_ERR_ABORTED: 1, MEDIA_ERR_NETWORK: 2, MEDIA_ERR_DECODE: 3, MEDIA_ERR_SRC_NOT_SUPPORTED: 4 });
class TimeRanges { #l; constructor(l) { this.#l = l; } get length() { return this.#l.length; } start(i) { return this.#at(i)[0]; } end(i) { return this.#at(i)[1]; } #at(i) { const x = this.#l[i]; if (!x) throw bad("IndexSizeError", "The index is out of range."); return x; } }
const KINDS = /^\s*audio\/(wav|wave|x-wav|vnd\.wave|mpeg|mp3|mpeg3|x-mpeg-3)\s*(;|$)/i;
const can = (t) => { if (!KINDS.test(t)) return ""; const c = /codecs\s*=\s*"?([^";]*)/i.exec(t)?.[1].trim(); return c === undefined ? "maybe" : /^(1|mp3|mp4a\.69|mp4a\.6b)$/i.test(c) ? "probably" : ""; };
const M = (el) => { if (!el[K]) def(el, { [K]: { turn: 0, net: 0, ready: 0, error: null, h: null, g: null, len: NaN, from: 0, paused: true, ended: false, auto: true, vol: 1, mute: el.hasAttribute("muted"), rate: 1, usual: 1, waits: [], src: "", stream: null, tag: $.tag(el), on: false } }); return el[K]; };
const strip = (el) => { if (el.controls) { const m = M(el); S.show(el, !m.paused, spot(m), m.len || 0, m.mute ? 0 : m.vol); } };
/** The second it is at. */
const spot = (m) => (m.stream ? (!m.on ? m.from : m.from + (performance.now() - m.t0) / 1000) : m.h ? S.place(m.h) : m.from);
const refuse = (m, e) => { for (const w of m.waits.splice(0)) w.no(e); };
const loudness = (m) => { if (m.h) { S.put(m.h, m.stream ? 0 : 1, m.mute || (m.stream && m.paused) ? 0 : m.vol); if (!m.stream) S.put(m.h, 0, m.rate); } };
/** To the loudspeakers, or to the node that a script made for it. */
const lead = (m) => {
  if (m.g) {
    // What another site did not agree to may be heard, but not by scripts.
    S.put(m.g[K].h, 0, m.own === false ? 0 : 1);
    if (m.own === false) $.say(3, "MediaElementAudioSource outputs zeroes due to CORS access restrictions for " + m.src.slice(0, 200));
  }
  if (!m.h) return;
  S.move(m.h, m.g ? m.g[K].ctx[K].c : 0); S.wire(m.h, 255, m.g ? m.g[K].h : S.end(0), 0);
};
const hush = (el) => { const m = M(el); if (m.on) { if (!m.stream) { S.play(m.h, false); playing.delete(S.index(m.h)); } m.on = false; } live.delete(el); loudness(m); };
const live = new Set(), filming = new Set();
let ticking = 0;
const tick = () => {
  ticking = 0;
  for (const el of [...live]) {
    const m = M(el);
    // One that is taken out of the page falls silent.
    if (m.within && !el.isConnected) { el.pause(); continue; }
    m.within = el.isConnected;
    simple(el, "timeupdate");
    strip(el);
  }
  if (live.size) ticking = later(tick, 250);
};
const begun = (el) => {
  const m = M(el), my = m.turn;
  const go = (yes) => {
    if (my !== m.turn || m.paused || m.on) return;
    if (!yes) {
      m.paused = true;
      simple(el, "pause");
      strip(el);
      refuse(m, bad("NotAllowedError", "play() failed because the user didn't interact with the document first."));
      return;
    }
    m.on = true; m.ended = false; m.t0 = performance.now();
    if (m.stream) S.film(el, m.cam ?? 0, false);
    else { S.play(m.h, true); playing.set(S.index(m.h), el); }
    loudness(m);
    live.add(el);
    m.within = el.isConnected;
    simple(el, "playing");
    for (const w of m.waits.splice(0)) w.ok();
    if (!ticking) ticking = later(tick, 250);
    strip(el);
  };
  // (pictures alone need no leave)
  if (m.stream && !m.h) go(true); else earshot().then(go);
};
const readied = (el, long) => {
  const m = M(el);
  m.ready = 4; m.net = 1; m.len = long;
  for (const t of ["durationchange", "loadedmetadata", "loadeddata", "canplay", "canplaythrough"]) simple(el, t);
  strip(el);
  if (!m.paused) begun(el); else if (m.auto && el.autoplay) { m.paused = false; simple(el, "play"); begun(el); }
};
const broke = (el, code, why, tell) => {
  const m = M(el);
  m.net = 3; m.error = new MediaError(code, why);
  if (tell) $.say(3, tell);
  simple(el, "error");
  strip(el);
  refuse(m, bad("NotSupportedError", "Failed to load because no supported source was found."));
};
/** Chooses what an element plays, from the beginning. */
const choose = (el) => {
  const m = M(el), my = ++m.turn;
  hush(el);
  if (m.net || m.h) { m.paused = true; simple(el, "emptied"); }
  if (m.h) S.unwire(m.h);
  filming.delete(el);
  if (m.cam) S.film(el, 0);
  Object.assign(m, { h: null, cam: null, net: 0, ready: 0, error: null, len: NaN, from: 0, ended: false, src: "" });
  refuse(m, bad("AbortError", "The play() request was interrupted by a new load request."));
  later(() => {
    if (my !== m.turn) return;
    if (m.stream) return receive(el);
    const l = el.hasAttribute("src") ? [[el.getAttribute("src"), "", null]] : [...el.children].filter((c) => $.tag(c) === "source" && c.hasAttribute("src")).map((c) => [c.getAttribute("src"), c.getAttribute("type") ?? "", c]);
    if (!l.length) return;
    m.net = 2;
    if (el.preload === "none" && m.paused && !el.autoplay) { m.net = 1; m.lazy = () => pull(el, l, my); return; }
    pull(el, l, my);
  });
};
const pull = (el, l, my) => {
  const m = M(el);
  m.lazy = null; m.net = 2;
  simple(el, "loadstart");
  const next = (i, status) => {
    if (my !== m.turn) return;
    const x = l[i];
    if (!x) return broke(el, 4, "MEDIA_ELEMENT_ERROR: Format error", m.tag === "video" ? "This viewer cannot play video files." : `This sound cannot be played${status ? ` (${status})` : ""}: ${(m.src || "").slice(0, 200)}. The viewer plays WAV and MP3.`);
    const failed = (s) => { if (x[2]) simple(x[2], "error"); next(i + 1, s); };
    if (x[1] && !can(x[1])) return failed();
    const u = $.join(x[0]);
    m.src = u ?? x[0];
    if (!u) return failed();
    // A video is not even fetched.
    if (m.tag === "video" && !x[1] && !/^(data:audio|blob:)|\.(mp3|wav)([?#]|$)/i.test(u)) return failed();
    const have = (b, s) => {
      if (my !== m.turn) return;
      const p = b && S.player(b);
      if (!p) return failed(s);
      m.h = p[0];
      if (m.from) S.seek(m.h, m.from);
      lead(m); loudness(m); S.loop(m.h, el.loop);
      readied(el, p[1]);
    };
    if (u.startsWith("blob:")) { const b = blobs.get(u); return have(b && bytes(b)); }
    if (u.startsWith("data:")) return have($.data(u)?.[1]);
    const came = (status, _, b, why) => have(status >= 200 && status < 300 ? b : null, why || status);
    // (with `crossorigin` the other site has to agree, and scripts may hear it)
    m.own = el.hasAttribute("crossorigin") || $.cut(u)?.origin === location.origin;
    if (el.hasAttribute("crossorigin")) $.fetch(u, "GET", "", null, came); else S.load(u, came);
  };
  m.own = true;
  next(0);
};
/** Shows and plays a stream. */
const receive = (el) => {
  const m = M(el), a = m.stream.getAudioTracks().find((t) => t.readyState === "live"), v = m.tag === "video" && m.stream.getVideoTracks().find((t) => t.readyState === "live");
  m.net = 2; m.own = true;
  if (a) { m.h = S.node(STREAM, 0, a[K].src.slot); lead(m); loudness(m); }
  if (v) { m.cam = v[K].src.id; filming.add(el); if (S.film(el, m.cam, false)) readied(el, Infinity); } else if (a) readied(el, Infinity);
};
const finished = (el) => {
  const m = M(el);
  hush(el);
  m.ended = true; m.paused = true;
  simple(el, "timeupdate"); simple(el, "pause"); simple(el, "ended");
  strip(el);
};
const media = {
  play() {
    const m = M(this);
    if (m.error?.code === 4) return Promise.reject(bad("NotSupportedError", "Failed to load because no supported source was found."));
    const p = new Promise((ok, no) => m.waits.push({ ok, no }));
    if (m.net === 0 && !m.stream) { const w = m.waits.splice(0); choose(this); m.waits = w; } else if (m.lazy) m.lazy();
    m.auto = false;
    if (m.ended) { m.ended = false; if (m.h) S.seek(m.h, 0); }
    if (m.paused) { m.paused = false; simple(this, "play"); if (m.ready < 3) simple(this, "waiting"); }
    if (m.on) for (const w of m.waits.splice(0)) w.ok(); else if (m.ready > 2) begun(this);
    strip(this);
    return p;
  },
  pause() {
    const m = M(this);
    if (m.net === 0 && !m.stream) choose(this);
    m.auto = false;
    if (m.paused) return;
    m.from = spot(m); m.paused = true;
    hush(this);
    if (m.cam) S.film(this, m.cam, true);
    simple(this, "timeupdate"); simple(this, "pause");
    refuse(m, bad("AbortError", "The play() request was interrupted by a call to pause()."));
    strip(this);
  },
  load() { choose(this); }, canPlayType(t) { return can(str(t)); }, fastSeek(t) { this.currentTime = t; },
  get paused() { return M(this).paused; }, get ended() { return M(this).ended; }, get duration() { return M(this).len; }, get readyState() { return M(this).ready; }, get networkState() { return M(this).net; }, get error() { return M(this).error; }, get currentSrc() { return M(this).src; }, get seeking() { return !!M(this).seeking; },
  get buffered() { const m = M(this); return new TimeRanges(m.len > 0 && m.len < Infinity ? [[0, m.len]] : []); }, get seekable() { return this.buffered; }, get played() { const t = spot(M(this)); return new TimeRanges(t ? [[0, t]] : []); },
  get currentTime() { return spot(M(this)); },
  set currentTime(v) {
    const m = M(this);
    v = Math.max(0, number(v));
    if (!m.h || m.stream) { if (!m.stream) m.from = v; return; }
    m.seeking = true;
    if (!m.on) m.ended = false;
    S.seek(m.h, Math.min(v, m.len));
    simple(this, "seeking");
    later(() => { m.seeking = false; simple(this, "timeupdate"); simple(this, "seeked"); strip(this); });
  },
  get volume() { return M(this).vol; }, set volume(v) { const m = M(this); if (!(number(v) >= 0 && v <= 1)) throw bad("IndexSizeError", `Failed to set the 'volume' property on 'HTMLMediaElement': The volume provided (${v}) is outside the range [0, 1].`); if (m.vol !== +v) { m.vol = +v; loudness(m); later(() => simple(this, "volumechange")); strip(this); } },
  get muted() { return M(this).mute; }, set muted(v) { const m = M(this); if (m.mute !== !!v) { m.mute = !!v; loudness(m); later(() => simple(this, "volumechange")); strip(this); } },
  get playbackRate() { return M(this).rate; }, set playbackRate(v) { const m = M(this); v = number(v); if (v < 0 || v > 16) throw bad("NotSupportedError", "The speed must be between 0 and 16."); if (v !== m.rate) { if (v !== 1 && v) missing("Another speed at the same pitch"); m.rate = v; loudness(m); later(() => simple(this, "ratechange")); } },
  get defaultPlaybackRate() { return M(this).usual; }, set defaultPlaybackRate(v) { M(this).usual = number(v); }, get preservesPitch() { return false; }, set preservesPitch(_) {},
  get loop() { return this.hasAttribute("loop"); }, set loop(v) { this.toggleAttribute("loop", !!v); const m = M(this); if (m.h && !m.stream) S.loop(m.h, !!v); },
  get srcObject() { return M(this).stream; }, set srcObject(s) { if (s !== null && !(s instanceof MediaStream)) throw new TypeError("Failed to set the 'srcObject' property on 'HTMLMediaElement': The provided value is not of type 'MediaStream'."); M(this).stream = s; choose(this); },
  setSinkId(id) { return id ? Promise.reject(bad("NotFoundError", "Requested device not found")) : Promise.resolve(); }, sinkId: "", captureStream() { missing("Recording an element"); throw bad("NotSupportedError", "Not supported in this viewer."); },
  requestVideoFrameCallback(f) { return $.raf((t) => f(t, { presentationTime: t, expectedDisplayTime: t, width: $.media(this, 0), height: $.media(this, 1), mediaTime: spot(M(this)), presentedFrames: 0 })); }, cancelVideoFrameCallback(i) { $.unraf(i); },
  addTextTrack() { missing("Subtitles"); return null; }, get textTracks() { return []; },
};
const states = { NETWORK_EMPTY: 0, NETWORK_IDLE: 1, NETWORK_LOADING: 2, NETWORK_NO_SOURCE: 3, HAVE_NOTHING: 0, HAVE_METADATA: 1, HAVE_CURRENT_DATA: 2, HAVE_FUTURE_DATA: 3, HAVE_ENOUGH_DATA: 4 };
class MediaElementAudioSourceNode extends AudioNode {
  constructor(ctx, o) {
    const el = o?.mediaElement;
    if (!(el instanceof HTMLMediaElement)) throw new TypeError("The option mediaElement is not a media element.");
    const m = M(el);
    if (m.g) throw bad("InvalidStateError", "Failed to execute 'createMediaElementSource' on 'AudioContext': HTMLMediaElement already connected previously to a different MediaElementSourceNode.");
    super(ctx, GAIN, 0);
    this[K].el = el;
    m.g = this;
    lead(m);
  }
  get mediaElement() { return this[K].el; }
}

// ── Streams ──
const sources = new Map();
class MediaStreamTrack extends EventTarget {
  constructor(src) { super(); if (!src?.uses) throw new TypeError("Illegal constructor"); src.uses.add(this); def(this, { [K]: { src, on: true, state: "live", id: crypto.randomUUID() } }); }
  get kind() { return this[K].src.kind; } get id() { return this[K].id; } get label() { return this[K].src.name; } get muted() { return false; } get readyState() { return this[K].state; } get contentHint() { return ""; } set contentHint(_) {}
  get enabled() { return this[K].on; } set enabled(v) { const { src } = this[K]; this[K].on = !!v; if (this[K].state !== "live") return; const off = [...src.uses].every((t) => !t[K].on); if (src.slot >= 0) S.mute(src.slot, off); else S.dark(src.id, off); }
  stop() { over(this, false); }
  clone() { const { src, state } = this[K], t = new MediaStreamTrack(src); if (state === "ended") over(t, false); else t.enabled = this.enabled; return t; }
  getSettings() { return { ...this[K].src.set }; }
  getCapabilities() { const s = this[K].src.set; return this.kind === "audio" ? { deviceId: s.deviceId, groupId: "", sampleRate: { min: 48000, max: 48000 }, channelCount: { min: 1, max: 1 }, echoCancellation: [false], autoGainControl: [false], noiseSuppression: [false] } : { deviceId: s.deviceId, groupId: "", width: { min: 1, max: s.width }, height: { min: 1, max: s.height }, frameRate: { min: 1, max: s.frameRate }, facingMode: [] }; }
  getConstraints() { return structuredClone(this[K].c ?? {}); }
  applyConstraints(c = {}) { const w = unmet(c, this[K].src.set); if (w) return Promise.reject(new OverconstrainedError(w)); this[K].c = c; return Promise.resolve(); }
}
handlers(MediaStreamTrack.prototype, ["ended", "mute", "unmute"]);
/** `told`: it ended from outside. */
const over = (t, told) => {
  const k = t[K];
  if (k.state === "ended") return;
  k.state = "ended";
  k.src.uses.delete(t);
  // (elements keep its last picture)
  if (!k.src.uses.size && k.src.id) for (const el of filming) if (M(el).cam === k.src.id && !M(el).paused) S.film(el, k.src.id, true);
  if (!k.src.uses.size && !told) { sources.delete(k.src.id); if (k.src.id) S.drop(k.src.id); else S.mute(k.src.slot, true); }
  if (told) simple(t, "ended");
  for (const r of recorders) if (r[K].of.every((x) => x.readyState === "ended")) halt(r);
  for (const el of filming) { const m = M(el); if (m.cam === k.src.id && !k.src.uses.size && m.stream && !m.stream.active) { hush(el); filming.delete(el); m.ended = true; simple(el, "ended"); } }
};
const MediaStreamTrackEvent = kind("MediaStreamTrackEvent", Event, { track: null });
class MediaStream extends EventTarget {
  constructor(x) { super(); def(this, { [K]: { l: x === undefined ? [] : [...new Set(x instanceof MediaStream ? x[K].l : x)], id: crypto.randomUUID() } }); }
  get id() { return this[K].id; } get active() { return this[K].l.some((t) => t.readyState === "live"); }
  getTracks() { return [...this[K].l]; } getAudioTracks() { return this[K].l.filter((t) => t.kind === "audio"); } getVideoTracks() { return this[K].l.filter((t) => t.kind === "video"); } getTrackById(id) { return this[K].l.find((t) => t.id === id) ?? null; }
  addTrack(t) { if (!this[K].l.includes(t)) this[K].l.push(t); } removeTrack(t) { this[K].l = this[K].l.filter((x) => x !== t); }
  clone() { return new MediaStream(this[K].l.map((t) => t.clone())); }
}
handlers(MediaStream.prototype, ["addtrack", "removetrack", "active", "inactive"]);
class MediaStreamAudioSourceNode extends AudioNode {
  constructor(ctx, o) {
    const s = o?.mediaStream, t = s instanceof MediaStream && s.getAudioTracks()[0];
    if (!t) throw bad("InvalidStateError", "Failed to execute 'createMediaStreamSource' on 'AudioContext': MediaStream has no audio track");
    super(ctx, STREAM, 0, 1, Math.max(0, t[K].src.slot));
    S.put(this[K].h, 0, t.readyState === "live" ? 1 : 0);
    this[K].s = s;
  }
  get mediaStream() { return this[K].s; }
}
class MediaStreamAudioDestinationNode extends AudioNode {
  constructor(ctx) {
    const slot = S.stream();
    if (slot === null) throw bad("NotSupportedError", "There are too many streams.");
    super(ctx, TAP, 1, 0, slot);
    this[K].s = new MediaStream([new MediaStreamTrack({ kind: "audio", id: 0, slot, name: "MediaStreamAudioDestinationNode", node: this, uses: new Set(), set: { deviceId: "", groupId: "", channelCount: 2, sampleRate: 48000, sampleSize: 16 } })]);
  }
  get stream() { return this[K].s; }
}

// ── The microphone and the camera ──
class OverconstrainedError extends DOMException { constructor(constraint, m = "") { super(m, "OverconstrainedError"); this.constraint = constraint; } }
const asked = new Map(), lists = new Map(), may = {};
const exact = (c, k) => { const x = c?.[k]; return typeof x === "object" && x && !Array.isArray(x) ? x.exact : undefined; };
const wish = (c, k) => { const x = c?.[k]; return typeof x === "object" && x && !Array.isArray(x) ? x.exact ?? x.ideal ?? (x.min > 0 ? x.min : x.max) : x; };
const one = (x) => (Array.isArray(x) ? x[0] : x);
/** The first wish that must be met and is not. */
const unmet = (c, set) => {
  for (const [k, x] of Object.entries(c)) {
    if (typeof x !== "object" || !x || Array.isArray(x) || k === "advanced" || k === "deviceId") continue;
    const v = set[k];
    if (x.exact !== undefined && !(Array.isArray(x.exact) ? x.exact : [x.exact]).some((y) => y === v || (k === "frameRate" && Math.abs(y - v) < 1))) return k;
    if (typeof v === "number" && (x.min > v || x.max < v)) return k;
  }
  return null;
};
const devices = () => new Promise((ok) => { const id = S.list(); if (id) lists.set(id, ok); else ok([]); });
const DENIED = { denied: ["NotAllowedError", "Permission denied"], off: ["NotAllowedError", "Permission denied by system"], none: ["NotFoundError", "Requested device not found"], busy: ["NotReadableError", "Could not start the source"] };
const WHY = ["given", "denied", "none", "busy", "off", "stopped"];
let turn = Promise.resolve();
const getMedia = (c = {}) => {
  const a = c.audio === true ? {} : c.audio || null, v = c.video === true ? {} : c.video || null;
  if (!a && !v) return Promise.reject(new TypeError("Failed to execute 'getUserMedia' on 'MediaDevices': At least one of audio and video must be requested"));
  // One question after the other
  const p = turn.then(() => ask(a, v));
  turn = p.catch(() => {});
  return p;
};
const ask = async (a, v) => {
  for (const [x, camera] of [[a, false], [v, true]]) {
    const id = one(exact(x, "deviceId"));
    if (id !== undefined && !(await devices()).some((d) => d[0] === camera && d[1] === id)) throw new OverconstrainedError("deviceId");
  }
  const size = (k) => { const n = Math.round(+one(wish(v, k))); return n > 0 ? n : 0; };
  const id = S.ask(!!a, !!v, size("width"), size("height"), size("frameRate"), str(one(wish(a, "deviceId")) ?? ""), str(one(wish(v, "deviceId")) ?? ""));
  if (!id) { missing("The microphone and the camera"); throw bad(...DENIED.none); }
  const g = await new Promise((ok) => asked.set(id, ok));
  if (a) may.microphone = g.why; if (v) may.camera = g.why;
  if (g.why !== "given") throw bad(...(DENIED[g.why] ?? DENIED.busy));
  const l = [], names = await devices(), idOf = (camera, name) => names.find((d) => d[0] === camera && d[2] === name)?.[1] ?? "";
  if (g.mic) l.push([a, { kind: "audio", id: g.mic, slot: S.slot(g.mic), name: g.micName, set: { deviceId: idOf(false, g.micName), groupId: "", echoCancellation: false, autoGainControl: false, noiseSuppression: false, sampleRate: 48000, sampleSize: 16, channelCount: 1 } }]);
  if (g.camera) l.push([v, { kind: "video", id: g.camera, slot: -1, name: g.cameraName, set: { deviceId: idOf(true, g.cameraName), groupId: "", width: g.w, height: g.h, frameRate: g.fps, aspectRatio: g.w / g.h, resizeMode: "none" } }]);
  const lost = l.length < !!a + !!v ? "" : l.map(([x, s]) => unmet(x, s.set)).find((x) => x);
  if (lost !== undefined) { for (const [, s] of l) S.drop(s.id); throw lost ? new OverconstrainedError(lost) : bad(...DENIED.none); }
  return new MediaStream(l.map(([x, s]) => { s.uses = new Set(); if (g.gone.has(s.id)) s.dead = true; sources.set(s.id, s); const t = new MediaStreamTrack(s); t[K].c = x; if (s.dead) later(() => ended(s.id)); return t; }));
};
const early = new Set();
const given = (id, why, mic, camera, w, h, fps, micName, cameraName) => {
  const ok = asked.get(id);
  if (!ok) return false;
  asked.delete(id);
  early.clear();
  ok({ why: WHY[why], mic, camera, w, h, fps, micName, cameraName, gone: early });
  return true;
};
/** A stream that the app ended; also one that no script has yet. */
const ended = (id) => { const s = sources.get(id); if (!s) { early.add(id); return; } sources.delete(id); for (const t of [...s.uses]) over(t, true); };
class MediaDeviceInfo { constructor(d) { if (!d) throw new TypeError("Illegal constructor"); this.deviceId = d[1]; this.kind = d[0] ? "videoinput" : "audioinput"; this.label = d[2]; this.groupId = ""; } toJSON() { return { ...this }; } }
class MediaDevices extends EventTarget {
  getUserMedia(c) { return getMedia(c); }
  async enumerateDevices() { return (await devices()).map((d) => new MediaDeviceInfo(d)); }
  getSupportedConstraints() { return { deviceId: true, width: true, height: true, frameRate: true, aspectRatio: true, sampleRate: true, sampleSize: true, channelCount: true, echoCancellation: true, autoGainControl: true, noiseSuppression: true, facingMode: true }; }
  getDisplayMedia() { missing("Showing the screen"); return Promise.reject(bad("NotAllowedError", "Permission denied")); }
}
handlers(MediaDevices.prototype, ["devicechange"]);

// ── Recording ──
const BlobEvent = kind("BlobEvent", Event, { data: null, timecode: 0 });
const WAV = /^\s*audio\/(wav|wave|x-wav)\s*(;\s*codecs\s*=\s*"?(1|pcm)"?\s*)?$/i;
const recorders = new Set();
const header = (ch, n) => {
  const b = new DataView(new ArrayBuffer(44)), w = (i, s) => { for (let k = 0; k < 4; k++) b.setUint8(i + k, s.charCodeAt(k)); };
  w(0, "RIFF"); b.setUint32(4, Math.min(0xffffffff, n + 36), true); w(8, "WAVE"); w(12, "fmt "); b.setUint32(16, 16, true); b.setUint16(20, 1, true); b.setUint16(22, ch, true); b.setUint32(24, 48000, true); b.setUint32(28, 96000 * ch, true); b.setUint16(32, 2 * ch, true); b.setUint16(34, 16, true); w(36, "data"); b.setUint32(40, n, true);
  return b.buffer;
};
/** What was recorded since the last time, as a part of one file. */
const hand = (r, last) => {
  const k = r[K], b = S.recorded(k.tape);
  const l = b ? [b] : [];
  // The length is only known when all comes in one piece.
  if (!k.led) { k.led = true; l.unshift(header(k.ch, last ? b?.length ?? 0 : 0xffffffff)); }
  fire(r, BlobEvent, "dataavailable", { data: new Blob(l, { type: r.mimeType }), timecode: performance.now() });
};
const halt = (r) => {
  const k = r[K];
  if (k.state === "inactive") return;
  k.state = "inactive";
  recorders.delete(r);
  if (k.clock) $.untimer(k.clock);
  S.rest(k.tape, true);
  later(() => { hand(r, true); S.unrecord(k.tape); simple(r, "stop"); });
};
class MediaRecorder extends EventTarget {
  constructor(s, o = {}) {
    super();
    if (!(s instanceof MediaStream)) throw new TypeError("Failed to construct 'MediaRecorder': parameter 1 is not of type 'MediaStream'.");
    if (o.mimeType && !WAV.test(o.mimeType)) throw bad("NotSupportedError", `Failed to construct 'MediaRecorder': Failed to initialize native MediaRecorder the type provided (${o.mimeType}) is not supported.`);
    def(this, { [K]: { s, state: "inactive", of: [] } });
  }
  static isTypeSupported(t) { return t === "" || WAV.test(str(t)); }
  get stream() { return this[K].s; } get state() { return this[K].state; } get mimeType() { return "audio/wav"; } get audioBitsPerSecond() { return 768000 * (this[K].ch ?? 1); } get videoBitsPerSecond() { return 0; }
  start(ms) {
    const k = this[K];
    if (k.state !== "inactive") throw bad("InvalidStateError", `Failed to execute 'start' on 'MediaRecorder': The MediaRecorder's state is '${k.state}'.`);
    const l = k.s.getTracks().filter((t) => t.readyState === "live"), a = l.filter((t) => t.kind === "audio");
    if (l.length !== a.length) { missing("Recording video"); throw bad("NotSupportedError", "Video cannot be recorded in this viewer."); }
    if (!a.length) throw bad("NotSupportedError", "The stream has nothing to record.");
    if (a.length > 1) missing("Recording more than one sound at once");
    const t = S.record(a[0][K].src.slot);
    if (!t) throw bad("NotSupportedError", "There are too many recordings.");
    [k.tape, k.ch] = t;
    Object.assign(k, { state: "recording", led: false, of: [a[0]], clock: 0 });
    recorders.add(this);
    if (ms > 0) { const go = () => { k.clock = later(() => { if (k.state === "recording") hand(this, false); go(); }, Math.max(10, +ms)); }; go(); }
    later(() => simple(this, "start"));
  }
  stop() { halt(this); }
  pause() { this.#must(); if (this[K].state === "recording") { this[K].state = "paused"; S.rest(this[K].tape, true); later(() => simple(this, "pause")); } }
  resume() { this.#must(); if (this[K].state === "paused") { this[K].state = "recording"; S.rest(this[K].tape, false); later(() => simple(this, "resume")); } }
  requestData() { this.#must(); later(() => { if (this[K].state !== "inactive") hand(this, false); }); }
  #must() { if (this[K].state === "inactive") throw bad("InvalidStateError", "The MediaRecorder's state is 'inactive'."); }
}
handlers(MediaRecorder.prototype, ["start", "stop", "pause", "resume", "dataavailable", "error"]);

const rang = () => { for (const i of S.news()) { const n = playing.get(i); if (!n) continue; playing.delete(i); if (n instanceof AudioNode) simple(n, "ended"); else finished(n); } };
return {
  media, states,
  /** What a page finds only when nobody could have changed it on its way. */
  devices: S.secure() ? new MediaDevices() : undefined,
  permission: (name) => ({ given: "granted", denied: "denied", off: "denied" })[may[name]] ?? "prompt",
  secure: S.secure(),
  classes: {
    AudioParam, AudioNode, AudioDestinationNode, AudioScheduledSourceNode, GainNode, DelayNode, StereoPannerNode, PannerNode, BiquadFilterNode, DynamicsCompressorNode, WaveShaperNode, ConvolverNode, AnalyserNode, ChannelSplitterNode, ChannelMergerNode, OscillatorNode, ConstantSourceNode, AudioBufferSourceNode, MediaElementAudioSourceNode, MediaStreamAudioSourceNode, MediaStreamAudioDestinationNode, AudioBuffer, PeriodicWave, AudioListener, BaseAudioContext, AudioContext, webkitAudioContext: AudioContext, OfflineAudioContext, OfflineAudioCompletionEvent,
    MediaError, TimeRanges, MediaStream, MediaStreamTrack, MediaStreamTrackEvent, BlobEvent, MediaRecorder, ...(S.secure() ? { MediaDevices, MediaDeviceInfo, OverconstrainedError } : {}),
  },
  hooks: {
    loads(el, anew) { if (anew || M(el).net === 0) choose(el); },
    given, gone: ended,
    devices(id, l) { const ok = lists.get(id); lists.delete(id); ok?.(l); },
    film(id) { for (const el of [...filming]) { const m = M(el); if (m.cam !== id || m.ready) continue; readied(el, Infinity); if (m.paused) S.film(el, id, true); } },
    heard(on) { for (const f of ears.splice(0)) f(on); for (const c of [...contexts]) settle(c); },
    rang,
    /** On the strip of <audio controls>. what: 0 the first sign, 1 the line, 2 the last. */
    pressed(el, what, k) { if (what === 0) { if (el.paused) el.play().catch(() => {}); else el.pause(); } else if (what === 1) { if (el.duration > 0) el.currentTime = k * el.duration; } else el.muted = !el.muted; },
  },
};
})

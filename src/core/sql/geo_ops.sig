//! geo_ops.c's operators and their support functions (Layer 0) over the
//! geometric types: point and box (geometric.sig cells) and lseg, line,
//! path, polygon and circle (geometry.sig bytes).
//!
//! Every function is a port of the PostgreSQL 18 function of the same
//! name, with float8_pl / float8_mi / float8_mul / float8_div overflow,
//! underflow (22003) and division-by-zero (22012) checks, the NaN-aware
//! float8_lt / float8_gt / float8_min / float8_max, and the FPeq / FPlt /
//! ... comparisons with EPSILON 1.0E-06 exactly as geo_decls.h writes
//! them. A polygon's bounding box is computed when needed
//! (make_bound_box). `operators` lists pg_operator's geometric entries;
//! `Fn` names the support functions, which are also callable by name.
const std = @import("std");
const types = @import("types.sig");
const ast = @import("ast.sig");
const geometry = @import("geometry.sig");
const Error = types.Error;
pub const Point = geometry.Point;
pub const Box = geometry.Box;
pub const Lseg = geometry.Lseg;
pub const Line = geometry.Line;
pub const Circle = geometry.Circle;

/// Whether the last 22003 raised here was float_underflow_error ("value
/// out of range: underflow") rather than float_overflow_error.
pub threadlocal var underflow: bool = false;

const epsilon: f64 = 1.0e-06;
const pi: f64 = 3.14159265358979323846;

fn infinity() f64 {
    return @as(f64, 1.0) / @as(f64, 0.0);
}
fn notANumber() f64 {
    const zero: f64 = 0.0;
    return zero / zero;
}
fn isInf(a: f64) bool {
    return a == a and (a - a) != (a - a);
}
fn isNan(a: f64) bool {
    return a != a;
}

fn overflowError() Error {
    underflow = false;
    return error.NumericValueOutOfRange;
}
fn underflowError() Error {
    underflow = true;
    return error.NumericValueOutOfRange;
}

// ---- float.h ---------------------------------------------------------------------

pub fn pl(a: f64, b: f64) Error!f64 {
    const r = a + b;
    if (isInf(r) and !isInf(a) and !isInf(b)) return overflowError();
    return r;
}
pub fn mi(a: f64, b: f64) Error!f64 {
    const r = a - b;
    if (isInf(r) and !isInf(a) and !isInf(b)) return overflowError();
    return r;
}
pub fn mul(a: f64, b: f64) Error!f64 {
    const r = a * b;
    if (isInf(r) and !isInf(a) and !isInf(b)) return overflowError();
    if (r == 0.0 and a != 0.0 and b != 0.0) return underflowError();
    return r;
}
pub fn div(a: f64, b: f64) Error!f64 {
    if (b == 0.0 and !isNan(a)) return error.DivisionByZero;
    const r = a / b;
    if (isInf(r) and !isInf(a)) return overflowError();
    if (r == 0.0 and a != 0.0 and !isInf(b)) return underflowError();
    return r;
}
fn floatLt(a: f64, b: f64) bool {
    return !isNan(a) and (isNan(b) or a < b);
}
fn floatGt(a: f64, b: f64) bool {
    return !isNan(b) and (isNan(a) or a > b);
}
fn floatEq(a: f64, b: f64) bool {
    return if (isNan(a)) isNan(b) else !isNan(b) and a == b;
}
fn floatMin(a: f64, b: f64) f64 {
    return if (floatLt(a, b)) a else b;
}
fn floatMax(a: f64, b: f64) f64 {
    return if (floatGt(a, b)) a else b;
}

// ---- geo_decls.h -----------------------------------------------------------------

pub fn fpZero(a: f64) bool {
    return @abs(a) <= epsilon;
}
pub fn fpEq(a: f64, b: f64) bool {
    return a == b or @abs(a - b) <= epsilon;
}
pub fn fpNe(a: f64, b: f64) bool {
    return a != b and @abs(a - b) > epsilon;
}
pub fn fpLt(a: f64, b: f64) bool {
    return a + epsilon < b;
}
pub fn fpLe(a: f64, b: f64) bool {
    return a <= b + epsilon;
}
pub fn fpGt(a: f64, b: f64) bool {
    return a > b + epsilon;
}
pub fn fpGe(a: f64, b: f64) bool {
    return a + epsilon >= b;
}

/// pg_hypot.
pub fn hypot(x_in: f64, y_in: f64) Error!f64 {
    if (isInf(x_in) or isInf(y_in)) return infinity();
    if (isNan(x_in) or isNan(y_in)) return notANumber();
    var x = @abs(x_in);
    var y = @abs(y_in);
    if (x < y) {
        const t = x;
        x = y;
        y = t;
    }
    if (y == 0.0) return x;
    const yx = y / x;
    const r = x * @sqrt(1.0 + yx * yx);
    if (isInf(r)) return overflowError();
    if (r == 0.0) return underflowError();
    return r;
}

// ---- points ----------------------------------------------------------------------

/// point_eq_point: NaNs compare exactly.
pub fn pointEq(a: Point, b: Point) bool {
    if (isNan(a.x) or isNan(a.y) or isNan(b.x) or isNan(b.y)) return floatEq(a.x, b.x) and floatEq(a.y, b.y);
    return fpEq(a.x, b.x) and fpEq(a.y, b.y);
}

/// point_dt.
pub fn pointDt(a: Point, b: Point) Error!f64 {
    return hypot(try mi(a.x, b.x), try mi(a.y, b.y));
}

/// point_sl: Inf for equal points.
pub fn pointSl(a: Point, b: Point) Error!f64 {
    if (fpEq(a.x, b.x)) return infinity();
    if (fpEq(a.y, b.y)) return 0.0;
    return div(try mi(a.y, b.y), try mi(a.x, b.x));
}

/// point_invsl: 0 for equal points.
fn pointInvsl(a: Point, b: Point) Error!f64 {
    if (fpEq(a.x, b.x)) return 0.0;
    if (fpEq(a.y, b.y)) return infinity();
    return div(try mi(a.x, b.x), try mi(b.y, a.y));
}

pub fn pointAdd(a: Point, b: Point) Error!Point {
    return .{ .x = try pl(a.x, b.x), .y = try pl(a.y, b.y) };
}
pub fn pointSub(a: Point, b: Point) Error!Point {
    return .{ .x = try mi(a.x, b.x), .y = try mi(a.y, b.y) };
}
pub fn pointMul(a: Point, b: Point) Error!Point {
    return .{ .x = try mi(try mul(a.x, b.x), try mul(a.y, b.y)), .y = try pl(try mul(a.x, b.y), try mul(a.y, b.x)) };
}
pub fn pointDiv(a: Point, b: Point) Error!Point {
    const d = try pl(try mul(b.x, b.x), try mul(b.y, b.y));
    return .{ .x = try div(try pl(try mul(a.x, b.x), try mul(a.y, b.y)), d), .y = try div(try mi(try mul(a.y, b.x), try mul(a.x, b.y)), d) };
}

// ---- lines -----------------------------------------------------------------------

/// line_construct: the line through `p` with slope `m`.
pub fn lineConstruct(p: Point, m: f64) Error!Line {
    if (isInf(m)) return .{ .a = -1.0, .b = 0.0, .c = p.x };
    if (m == 0) return .{ .a = 0.0, .b = -1.0, .c = p.y };
    var c = try mi(p.y, try mul(m, p.x));
    if (c == 0.0) c = 0.0;
    return .{ .a = m, .b = -1.0, .c = c };
}

fn lineSl(l: Line) Error!f64 {
    if (fpZero(l.a)) return 0.0;
    if (fpZero(l.b)) return infinity();
    return div(l.a, -l.b);
}

fn lineInvsl(l: Line) Error!f64 {
    if (fpZero(l.a)) return infinity();
    if (fpZero(l.b)) return 0.0;
    return div(l.b, l.a);
}

/// line_interpt_line.
fn lineInterptLine(result: ?*Point, l1: Line, l2: Line) Error!bool {
    var x: f64 = undefined;
    var y: f64 = undefined;
    if (!fpZero(l1.b)) {
        if (fpEq(l2.a, try mul(l1.a, try div(l2.b, l1.b)))) return false;
        x = try div(try mi(try mul(l1.b, l2.c), try mul(l2.b, l1.c)), try mi(try mul(l1.a, l2.b), try mul(l2.a, l1.b)));
        y = try div(-(try pl(try mul(l1.a, x), l1.c)), l1.b);
    } else if (!fpZero(l2.b)) {
        if (fpEq(l1.a, try mul(l2.a, try div(l1.b, l2.b)))) return false;
        x = try div(try mi(try mul(l2.b, l1.c), try mul(l1.b, l2.c)), try mi(try mul(l2.a, l1.b), try mul(l1.a, l2.b)));
        y = try div(-(try pl(try mul(l2.a, x), l2.c)), l2.b);
    } else return false;
    if (x == 0.0) x = 0.0;
    if (y == 0.0) y = 0.0;
    if (result) |out| out.* = .{ .x = x, .y = y };
    return true;
}

/// line_contain_point.
fn lineContainPoint(l: Line, p: Point) Error!bool {
    return fpZero(try pl(try pl(try mul(l.a, p.x), try mul(l.b, p.y)), l.c));
}

/// line_closept_point: NaN when no perpendicular meets the line.
fn lineCloseptPoint(result: ?*Point, l: Line, p: Point) Error!f64 {
    var closept: Point = undefined;
    const perpendicular = try lineConstruct(p, try lineInvsl(l));
    if (!try lineInterptLine(&closept, perpendicular, l)) {
        if (result) |out| out.* = p;
        return notANumber();
    }
    if (result) |out| out.* = closept;
    return pointDt(closept, p);
}

/// line_eq.
pub fn lineEq(l1: Line, l2: Line) Error!bool {
    if (isNan(l1.a) or isNan(l1.b) or isNan(l1.c) or isNan(l2.a) or isNan(l2.b) or isNan(l2.c))
        return floatEq(l1.a, l2.a) and floatEq(l1.b, l2.b) and floatEq(l1.c, l2.c);
    var ratio: f64 = 1.0;
    if (!fpZero(l2.a)) {
        ratio = try div(l1.a, l2.a);
    } else if (!fpZero(l2.b)) {
        ratio = try div(l1.b, l2.b);
    } else if (!fpZero(l2.c)) ratio = try div(l1.c, l2.c);
    return fpEq(l1.a, try mul(ratio, l2.a)) and fpEq(l1.b, try mul(ratio, l2.b)) and fpEq(l1.c, try mul(ratio, l2.c));
}

/// line_perp.
pub fn linePerp(l1: Line, l2: Line) Error!bool {
    if (fpZero(l1.a)) return fpZero(l2.b);
    if (fpZero(l2.a)) return fpZero(l1.b);
    if (fpZero(l1.b)) return fpZero(l2.a);
    if (fpZero(l2.b)) return fpZero(l1.a);
    return fpEq(try div(try mul(l1.a, l2.a), try mul(l1.b, l2.b)), -1.0);
}

/// line_distance.
fn lineDistance(l1: Line, l2: Line) Error!f64 {
    if (try lineInterptLine(null, l1, l2)) return 0.0;
    var ratio: f64 = 1.0;
    if (!fpZero(l1.a) and !isNan(l1.a) and !fpZero(l2.a) and !isNan(l2.a)) {
        ratio = try div(l1.a, l2.a);
    } else if (!fpZero(l1.b) and !isNan(l1.b) and !fpZero(l2.b) and !isNan(l2.b)) ratio = try div(l1.b, l2.b);
    return div(@abs(try mi(l1.c, try mul(ratio, l2.c))), try hypot(l1.a, l1.b));
}

// ---- line segments ---------------------------------------------------------------

fn lsegSl(s: Lseg) Error!f64 {
    return pointSl(s.a, s.b);
}
fn lsegInvsl(s: Lseg) Error!f64 {
    return pointInvsl(s.a, s.b);
}

/// lseg_contain_point: the triangle inequality (a plain sum, as there).
fn lsegContainPoint(s: Lseg, p: Point) Error!bool {
    return fpEq(try pointDt(p, s.a) + try pointDt(p, s.b), try pointDt(s.a, s.b));
}

/// lseg_interpt_line.
fn lsegInterptLine(result: ?*Point, s: Lseg, l: Line) Error!bool {
    var interpt: Point = undefined;
    const through = try lineConstruct(s.a, try lsegSl(s));
    if (!try lineInterptLine(&interpt, through, l)) return false;
    if (!try lsegContainPoint(s, interpt)) return false;
    if (result) |out| {
        out.* = if (pointEq(s.a, interpt)) s.a else if (pointEq(s.b, interpt)) s.b else interpt;
    }
    return true;
}

/// lseg_interpt_lseg (public for the regression helpers' interpt_pp).
pub fn lsegInterptLseg(result: ?*Point, l1: Lseg, l2: Lseg) Error!bool {
    var interpt: Point = undefined;
    const through = try lineConstruct(l2.a, try lsegSl(l2));
    if (!try lsegInterptLine(&interpt, l1, through)) return false;
    if (!try lsegContainPoint(l2, interpt)) return false;
    if (result) |out| out.* = interpt;
    return true;
}

/// lseg_closept_point.
fn lsegCloseptPoint(result: ?*Point, s: Lseg, p: Point) Error!f64 {
    var closept: Point = undefined;
    const perpendicular = try lineConstruct(p, try pointInvsl(s.a, s.b));
    _ = try lsegCloseptLine(&closept, s, perpendicular);
    if (result) |out| out.* = closept;
    return pointDt(closept, p);
}

/// lseg_closept_line.
fn lsegCloseptLine(result: ?*Point, s: Lseg, l: Line) Error!f64 {
    if (try lsegInterptLine(result, s, l)) return 0.0;
    const dist1 = try lineCloseptPoint(null, l, s.a);
    const dist2 = try lineCloseptPoint(null, l, s.b);
    if (dist1 < dist2) {
        if (result) |out| out.* = s.a;
        return dist1;
    }
    if (result) |out| out.* = s.b;
    return dist2;
}

/// lseg_closept_lseg.
fn lsegCloseptLseg(result: ?*Point, on: Lseg, to: Lseg) Error!f64 {
    var point: Point = undefined;
    if (try lsegInterptLseg(result, on, to)) return 0.0;
    var dist = try lsegCloseptPoint(result, on, to.a);
    var d = try lsegCloseptPoint(&point, on, to.b);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = point;
    }
    d = try lsegCloseptPoint(null, to, on.a);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = on.a;
    }
    d = try lsegCloseptPoint(null, to, on.b);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = on.b;
    }
    return dist;
}

pub fn lsegCenter(s: Lseg) Error!Point {
    return .{ .x = try div(try pl(s.a.x, s.b.x), 2.0), .y = try div(try pl(s.a.y, s.b.y), 2.0) };
}

// ---- boxes -----------------------------------------------------------------------

/// box_construct: the corners reordered high/low (float8_gt).
pub fn boxConstruct(p1: Point, p2: Point) Box {
    var out: Box = .{};
    if (floatGt(p1.x, p2.x)) {
        out.high.x = p1.x;
        out.low.x = p2.x;
    } else {
        out.high.x = p2.x;
        out.low.x = p1.x;
    }
    if (floatGt(p1.y, p2.y)) {
        out.high.y = p1.y;
        out.low.y = p2.y;
    } else {
        out.high.y = p2.y;
        out.low.y = p1.y;
    }
    return out;
}

fn boxOv(b1: Box, b2: Box) bool {
    return fpLe(b1.low.x, b2.high.x) and fpLe(b2.low.x, b1.high.x) and fpLe(b1.low.y, b2.high.y) and fpLe(b2.low.y, b1.high.y);
}

fn boxContainBox(outer: Box, inner: Box) bool {
    return fpGe(outer.high.x, inner.high.x) and fpLe(outer.low.x, inner.low.x) and fpGe(outer.high.y, inner.high.y) and fpLe(outer.low.y, inner.low.y);
}

fn boxContainPoint(b: Box, p: Point) bool {
    return b.high.x >= p.x and b.low.x <= p.x and b.high.y >= p.y and b.low.y <= p.y;
}

/// box_cn.
pub fn boxCn(b: Box) Error!Point {
    return .{ .x = try div(try pl(b.high.x, b.low.x), 2.0), .y = try div(try pl(b.high.y, b.low.y), 2.0) };
}

/// box_ar.
pub fn boxAr(b: Box) Error!f64 {
    return mul(try mi(b.high.x, b.low.x), try mi(b.high.y, b.low.y));
}

/// box_closept_point.
fn boxCloseptPoint(result: ?*Point, b: Box, p: Point) Error!f64 {
    if (boxContainPoint(b, p)) {
        if (result) |out| out.* = p;
        return 0.0;
    }
    var closept: Point = undefined;
    var corner: Point = .{ .x = b.low.x, .y = b.high.y };
    var dist = try lsegCloseptPoint(result, .{ .a = b.low, .b = corner }, p);
    var d = try lsegCloseptPoint(&closept, .{ .a = b.high, .b = corner }, p);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = closept;
    }
    corner = .{ .x = b.high.x, .y = b.low.y };
    d = try lsegCloseptPoint(&closept, .{ .a = b.low, .b = corner }, p);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = closept;
    }
    d = try lsegCloseptPoint(&closept, .{ .a = b.high, .b = corner }, p);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = closept;
    }
    return dist;
}

/// box_interpt_lseg.
fn boxInterptLseg(result: ?*Point, b: Box, s: Lseg) Error!bool {
    const lbox: Box = .{
        .low = .{ .x = floatMin(s.a.x, s.b.x), .y = floatMin(s.a.y, s.b.y) },
        .high = .{ .x = floatMax(s.a.x, s.b.x), .y = floatMax(s.a.y, s.b.y) },
    };
    if (!boxOv(lbox, b)) return false;
    if (result) |out| _ = try lsegCloseptPoint(out, s, try boxCn(b));
    if (boxContainPoint(b, s.a) or boxContainPoint(b, s.b)) return true;
    var corner: Point = .{ .x = b.low.x, .y = b.high.y };
    if (try lsegInterptLseg(null, .{ .a = b.low, .b = corner }, s)) return true;
    if (try lsegInterptLseg(null, .{ .a = b.high, .b = corner }, s)) return true;
    corner = .{ .x = b.high.x, .y = b.low.y };
    if (try lsegInterptLseg(null, .{ .a = b.low, .b = corner }, s)) return true;
    if (try lsegInterptLseg(null, .{ .a = b.high, .b = corner }, s)) return true;
    return false;
}

/// box_closept_lseg.
fn boxCloseptLseg(result: ?*Point, b: Box, s: Lseg) Error!f64 {
    if (try boxInterptLseg(result, b, s)) return 0.0;
    var closept: Point = undefined;
    var corner: Point = .{ .x = b.low.x, .y = b.high.y };
    var dist = try lsegCloseptLseg(result, .{ .a = b.low, .b = corner }, s);
    var d = try lsegCloseptLseg(&closept, .{ .a = b.high, .b = corner }, s);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = closept;
    }
    corner = .{ .x = b.high.x, .y = b.low.y };
    d = try lsegCloseptLseg(&closept, .{ .a = b.low, .b = corner }, s);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = closept;
    }
    d = try lsegCloseptLseg(&closept, .{ .a = b.high, .b = corner }, s);
    if (floatLt(d, dist)) {
        dist = d;
        if (result) |out| out.* = closept;
    }
    return dist;
}

/// inter_lb.
fn interLb(l: Line, b: Box) Error!bool {
    var p1: Point = .{ .x = b.low.x, .y = b.low.y };
    var p2: Point = .{ .x = b.low.x, .y = b.high.y };
    if (try lsegInterptLine(null, .{ .a = p1, .b = p2 }, l)) return true;
    p1 = .{ .x = b.high.x, .y = b.high.y };
    if (try lsegInterptLine(null, .{ .a = p1, .b = p2 }, l)) return true;
    p2 = .{ .x = b.high.x, .y = b.low.y };
    if (try lsegInterptLine(null, .{ .a = p1, .b = p2 }, l)) return true;
    p1 = .{ .x = b.low.x, .y = b.low.y };
    if (try lsegInterptLine(null, .{ .a = p1, .b = p2 }, l)) return true;
    return false;
}

// ---- paths and polygons ----------------------------------------------------------

/// The points of a path or polygon value.
const Points = struct {
    bytes: []const u8,

    fn len(self: Points) usize {
        return geometry.count(self.bytes);
    }
    fn at(self: Points, index: usize) Point {
        return geometry.pointAt(self.bytes, index);
    }
    fn closed(self: Points) bool {
        return geometry.kindOf(self.bytes) == .polygon or geometry.closed(self.bytes);
    }
    /// The segment ending at point `i` (from the previous point; for
    /// i = 0 the closure segment from the last point).
    fn segment(self: Points, i: usize) Lseg {
        return .{ .a = self.at(if (i > 0) i - 1 else self.len() - 1), .b = self.at(i) };
    }
};

/// make_bound_box.
pub fn boundBox(bytes: []const u8) Box {
    const points: Points = .{ .bytes = bytes };
    const first = points.at(0);
    var x1 = first.x;
    var x2 = first.x;
    var y1 = first.y;
    var y2 = first.y;
    for (1..points.len()) |i| {
        const p = points.at(i);
        if (floatLt(p.x, x1)) x1 = p.x;
        if (floatGt(p.x, x2)) x2 = p.x;
        if (floatLt(p.y, y1)) y1 = p.y;
        if (floatGt(p.y, y2)) y2 = p.y;
    }
    return .{ .low = .{ .x = x1, .y = y1 }, .high = .{ .x = x2, .y = y2 } };
}

const on_polygon: i32 = 2147483647;

/// lseg_crossing.
fn lsegCrossing(x: f64, y: f64, prev_x: f64, prev_y: f64) Error!i32 {
    if (fpZero(y)) {
        if (fpZero(x)) return on_polygon;
        if (fpGt(x, 0)) {
            if (fpZero(prev_y)) return if (fpGt(prev_x, 0.0)) 0 else on_polygon;
            return if (fpLt(prev_y, 0.0)) 1 else -1;
        }
        if (fpZero(prev_y)) return if (fpLt(prev_x, 0.0)) 0 else on_polygon;
        return 0;
    }
    const y_sign: i32 = if (fpGt(y, 0.0)) 1 else -1;
    if (fpZero(prev_y)) return if (fpLt(prev_x, 0.0)) 0 else y_sign;
    if ((y_sign < 0 and fpLt(prev_y, 0.0)) or (y_sign > 0 and fpGt(prev_y, 0.0))) return 0;
    if (fpGe(x, 0.0) and fpGt(prev_x, 0.0)) return 2 * y_sign;
    if (fpLt(x, 0.0) and fpLe(prev_x, 0.0)) return 0;
    const z = try mi(try mul(try mi(x, prev_x), y), try mul(try mi(y, prev_y), x));
    if (fpZero(z)) return on_polygon;
    if ((y_sign < 0 and fpLt(z, 0.0)) or (y_sign > 0 and fpGt(z, 0.0))) return 0;
    return 2 * y_sign;
}

/// point_inside: 0 outside, 1 inside, 2 on the boundary.
fn pointInside(p: Point, points: Points) Error!u8 {
    const n = points.len();
    const x0 = try mi(points.at(0).x, p.x);
    const y0 = try mi(points.at(0).y, p.y);
    var prev_x = x0;
    var prev_y = y0;
    var total: i64 = 0;
    for (1..n) |i| {
        const x = try mi(points.at(i).x, p.x);
        const y = try mi(points.at(i).y, p.y);
        const cross = try lsegCrossing(x, y, prev_x, prev_y);
        if (cross == on_polygon) return 2;
        total += cross;
        prev_x = x;
        prev_y = y;
    }
    const cross = try lsegCrossing(x0, y0, prev_x, prev_y);
    if (cross == on_polygon) return 2;
    total += cross;
    return if (total != 0) 1 else 0;
}

/// plist_same.
fn plistSame(a: Points, b: Points) bool {
    const n = a.len();
    for (0..n) |i| {
        if (!pointEq(b.at(i), a.at(0))) continue;
        var ii: usize = 1;
        var j: usize = i + 1;
        while (ii < n) : ({
            ii += 1;
            j += 1;
        }) {
            if (j >= n) j = 0;
            if (!pointEq(b.at(j), a.at(ii))) break;
        }
        if (ii == n) return true;
        ii = 1;
        var k: isize = @as(isize, @intCast(i)) - 1;
        while (ii < n) : ({
            ii += 1;
            k -= 1;
        }) {
            if (k < 0) k = @intCast(n - 1);
            if (!pointEq(b.at(@intCast(k)), a.at(ii))) break;
        }
        if (ii == n) return true;
    }
    return false;
}

/// dist_ppath_internal.
fn distPpath(p: Point, path: Points) Error!f64 {
    var result: f64 = 0.0;
    var have = false;
    for (0..path.len()) |i| {
        if (i == 0 and !path.closed()) continue;
        const d = try lsegCloseptPoint(null, path.segment(i), p);
        if (!have or floatLt(d, result)) {
            result = d;
            have = true;
        }
    }
    return result;
}

/// dist_ppoly_internal.
fn distPpoly(p: Point, poly: Points) Error!f64 {
    if (try pointInside(p, poly) != 0) return 0.0;
    const n = poly.len();
    var result = try lsegCloseptPoint(null, .{ .a = poly.at(0), .b = poly.at(n - 1) }, p);
    for (0..n - 1) |i| {
        const d = try lsegCloseptPoint(null, .{ .a = poly.at(i), .b = poly.at(i + 1) }, p);
        if (floatLt(d, result)) result = d;
    }
    return result;
}

/// on_ppath.
fn onPpath(p: Point, path: Points) Error!bool {
    if (!path.closed()) {
        var a = try pointDt(p, path.at(0));
        for (0..path.len() - 1) |i| {
            const b = try pointDt(p, path.at(i + 1));
            if (fpEq(try pl(a, b), try pointDt(path.at(i), path.at(i + 1)))) return true;
            a = b;
        }
        return false;
    }
    return try pointInside(p, path) != 0;
}

/// path_inter.
fn pathInter(p1: Points, p2: Points) Error!bool {
    if (!boxOv(boundBoxMinMax(p1), boundBoxMinMax(p2))) return false;
    for (0..p1.len()) |i| {
        if (i == 0 and !p1.closed()) continue;
        for (0..p2.len()) |j| {
            if (j == 0 and !p2.closed()) continue;
            if (try lsegInterptLseg(null, p1.segment(i), p2.segment(j))) return true;
        }
    }
    return false;
}

/// path_inter's bounding box (float8_max / float8_min, first point last).
fn boundBoxMinMax(points: Points) Box {
    const first = points.at(0);
    var b: Box = .{ .high = first, .low = first };
    for (1..points.len()) |i| {
        const p = points.at(i);
        b.high.x = floatMax(p.x, b.high.x);
        b.high.y = floatMax(p.y, b.high.y);
        b.low.x = floatMin(p.x, b.low.x);
        b.low.y = floatMin(p.y, b.low.y);
    }
    return b;
}

/// path_distance / the segment part of poly_distance: null when no
/// pair of segments exists.
fn segmentsDistance(p1: Points, p2: Points) Error!?f64 {
    var min: f64 = 0.0;
    var have = false;
    for (0..p1.len()) |i| {
        if (i == 0 and !p1.closed()) continue;
        for (0..p2.len()) |j| {
            if (j == 0 and !p2.closed()) continue;
            const d = try lsegCloseptLseg(null, p1.segment(i), p2.segment(j));
            if (!have or floatLt(d, min)) {
                min = d;
                have = true;
            }
        }
    }
    return if (have) min else null;
}

/// path_length.
pub fn pathLength(path: []const u8) Error!f64 {
    const points: Points = .{ .bytes = path };
    var result: f64 = 0.0;
    for (0..points.len()) |i| {
        if (i == 0 and !points.closed()) continue;
        const s = points.segment(i);
        result = try pl(result, try pointDt(s.a, s.b));
    }
    return result;
}

/// poly_overlap_internal.
fn polyOverlap(a: Points, b: Points) Error!bool {
    if (!boxOv(boundBox(a.bytes), boundBox(b.bytes))) return false;
    var sa: Lseg = .{ .a = a.at(a.len() - 1), .b = undefined };
    for (0..a.len()) |ia| {
        sa.b = a.at(ia);
        var sb: Lseg = .{ .a = b.at(b.len() - 1), .b = undefined };
        for (0..b.len()) |ib| {
            sb.b = b.at(ib);
            if (try lsegInterptLseg(null, sa, sb)) return true;
            sb.a = sb.b;
        }
        sa.a = sa.b;
    }
    return try pointInside(a.at(0), b) != 0 or try pointInside(b.at(0), a) != 0;
}

/// touched_lseg_inside_poly: `a` is on `s`, `b` is not.
fn touchedLsegInsidePoly(a: Point, b: Point, s: Lseg, poly: Points, start: usize) Error!bool {
    const t: Lseg = .{ .a = a, .b = b };
    if (pointEq(a, s.a)) {
        if (try lsegContainPoint(t, s.b)) return lsegInsidePoly(b, s.b, poly, start);
    } else if (pointEq(a, s.b)) {
        if (try lsegContainPoint(t, s.a)) return lsegInsidePoly(b, s.a, poly, start);
    } else if (try lsegContainPoint(t, s.a)) {
        return lsegInsidePoly(b, s.a, poly, start);
    } else if (try lsegContainPoint(t, s.b)) {
        return lsegInsidePoly(b, s.b, poly, start);
    }
    return true;
}

/// lseg_inside_poly: whether segment (a, b) lies in the polygon,
/// checking its edges from `start`.
fn lsegInsidePoly(a: Point, b: Point, poly: Points, start: usize) Error!bool {
    const t: Lseg = .{ .a = a, .b = b };
    var s: Lseg = .{ .a = poly.at(if (start == 0) poly.len() - 1 else start - 1), .b = undefined };
    var res = true;
    var intersection = false;
    var i = start;
    while (i < poly.len() and res) : (i += 1) {
        s.b = poly.at(i);
        var interpt: Point = undefined;
        if (try lsegContainPoint(s, t.a)) {
            if (try lsegContainPoint(s, t.b)) return true;
            res = try touchedLsegInsidePoly(t.a, t.b, s, poly, i + 1);
        } else if (try lsegContainPoint(s, t.b)) {
            res = try touchedLsegInsidePoly(t.b, t.a, s, poly, i + 1);
        } else if (try lsegInterptLseg(&interpt, t, s)) {
            intersection = true;
            res = try lsegInsidePoly(t.a, interpt, poly, i + 1);
            if (res) res = try lsegInsidePoly(t.b, interpt, poly, i + 1);
        }
        s.a = s.b;
    }
    if (res and !intersection) {
        const p: Point = .{ .x = try div(try pl(t.a.x, t.b.x), 2.0), .y = try div(try pl(t.a.y, t.b.y), 2.0) };
        res = try pointInside(p, poly) != 0;
    }
    return res;
}

/// poly_contain_poly.
fn polyContainPoly(outer: Points, inner: Points) Error!bool {
    if (!boxContainBox(boundBox(outer.bytes), boundBox(inner.bytes))) return false;
    var s: Lseg = .{ .a = inner.at(inner.len() - 1), .b = undefined };
    for (0..inner.len()) |i| {
        s.b = inner.at(i);
        if (!try lsegInsidePoly(s.a, s.b, outer, 0)) return false;
        s.a = s.b;
    }
    return true;
}

/// poly_to_circle.
pub fn polyToCircle(bytes: []const u8) Error!Circle {
    const points: Points = .{ .bytes = bytes };
    const n: f64 = @floatFromInt(points.len());
    var center: Point = .{};
    for (0..points.len()) |i| center = try pointAdd(center, points.at(i));
    center = .{ .x = try div(center.x, n), .y = try div(center.y, n) };
    var radius: f64 = 0.0;
    for (0..points.len()) |i| radius = try pl(radius, try pointDt(points.at(i), center));
    return .{ .center = center, .radius = try div(radius, n) };
}

// ---- circles ---------------------------------------------------------------------

/// circle_ar.
pub fn circleAr(c: Circle) Error!f64 {
    return mul(try mul(c.radius, c.radius), pi);
}

/// dist_pc / dist_cpoint.
fn distPc(p: Point, c: Circle) Error!f64 {
    const d = try mi(try pointDt(p, c.center), c.radius);
    return if (d < 0.0) 0.0 else d;
}

// ---- functions -------------------------------------------------------------------

/// geo_ops.c's support functions (pg_proc names) reachable as operators
/// and, by name, as functions.
pub const Fn = enum(u8) {
    point_left, point_right, point_above, point_below, point_vert, point_horiz, point_eq, point_ne, point_distance,
    point_add, point_sub, point_mul, point_div, on_pb, box_contain_pt, on_ppath, path_contain_pt, on_pl, on_ps, on_sl, on_sb,
    box_same, box_overlap, box_left, box_overleft, box_right, box_overright, box_below, box_overbelow, box_above, box_overabove,
    box_contained, box_contain, box_below_eq, box_above_eq, box_lt, box_gt, box_eq, box_le, box_ge, box_distance, box_center,
    box_intersect, box_add, box_sub, box_mul, box_div,
    line_intersect, line_parallel, line_perp, line_vertical, line_horizontal, line_eq, line_distance, line_interpt,
    path_n_lt, path_n_gt, path_n_eq, path_n_le, path_n_ge, path_npoints, path_inter, path_distance, path_length,
    path_add, path_add_pt, path_sub_pt, path_mul_pt, path_div_pt,
    lseg_length, lseg_intersect, lseg_parallel, lseg_perp, lseg_vertical, lseg_horizontal, lseg_eq, lseg_ne, lseg_lt, lseg_le,
    lseg_gt, lseg_ge, lseg_distance, lseg_center, lseg_interpt,
    dist_pl, dist_lp, dist_ps, dist_sp, dist_ppath, dist_pathp, dist_pb, dist_bp, dist_sl, dist_ls, dist_sb, dist_bs,
    dist_cpoly, dist_polyc, dist_ppoly, dist_polyp, dist_pc, dist_cpoint,
    close_pl, close_ps, close_lseg, close_pb, close_ls, close_sb, inter_sl, inter_sb, inter_lb,
    poly_left, poly_overleft, poly_right, poly_overright, poly_below, poly_overbelow, poly_above, poly_overabove, poly_same,
    poly_overlap, poly_contain, poly_contained, poly_contain_pt, pt_contained_poly, poly_distance, poly_npoints, poly_center,
    circle_same, circle_overlap, circle_overleft, circle_left, circle_right, circle_overright, circle_contained, circle_contain,
    circle_below, circle_above, circle_overbelow, circle_overabove, circle_eq, circle_ne, circle_lt, circle_gt, circle_le, circle_ge,
    circle_add_pt, circle_sub_pt, circle_mul_pt, circle_div_pt, circle_distance, circle_contain_pt, pt_contained_circle, circle_center,
};

pub const Signature = struct { args: [2]ast.Type = .{ .unknown, .unknown }, arity: u8 = 2, result: ast.Type };

/// pg_proc's argument and result types of a support function.
pub fn signature(f: Fn) Signature {
    const T = ast.Type;
    const name = @tagName(f);
    const result: T = switch (f) {
        .point_distance, .box_distance, .line_distance, .path_distance, .path_length, .lseg_length, .lseg_distance,
        .poly_distance, .circle_distance, .dist_pl, .dist_lp, .dist_ps, .dist_sp, .dist_ppath, .dist_pathp, .dist_pb,
        .dist_bp, .dist_sl, .dist_ls, .dist_sb, .dist_bs, .dist_cpoly, .dist_polyc, .dist_ppoly, .dist_polyp, .dist_pc,
        .dist_cpoint => .float8,
        .point_add, .point_sub, .point_mul, .point_div, .box_center, .line_interpt, .lseg_center, .lseg_interpt, .close_pl,
        .close_ps, .close_lseg, .close_pb, .close_ls, .close_sb, .poly_center, .circle_center => .point,
        .box_intersect, .box_add, .box_sub, .box_mul, .box_div => .box,
        .path_add, .path_add_pt, .path_sub_pt, .path_mul_pt, .path_div_pt => .path,
        .circle_add_pt, .circle_sub_pt, .circle_mul_pt, .circle_div_pt => .circle,
        .path_npoints, .poly_npoints => .int4,
        else => .boolean,
    };
    const args: [2]T = switch (f) {
        .on_pb, .dist_pb, .close_pb => .{ T.point, T.box },
        .box_contain_pt, .dist_bp, .box_add, .box_sub, .box_mul, .box_div => .{ T.box, T.point },
        .on_ppath, .dist_ppath => .{ T.point, T.path },
        .path_contain_pt, .dist_pathp, .path_add_pt, .path_sub_pt, .path_mul_pt, .path_div_pt => .{ T.path, T.point },
        .on_pl, .dist_pl, .close_pl => .{ T.point, T.line },
        .dist_lp => .{ T.line, T.point },
        .on_ps, .dist_ps, .close_ps => .{ T.point, T.lseg },
        .dist_sp => .{ T.lseg, T.point },
        .on_sl, .dist_sl, .inter_sl => .{ T.lseg, T.line },
        .dist_ls, .close_ls => .{ T.line, T.lseg },
        .on_sb, .dist_sb, .close_sb, .inter_sb => .{ T.lseg, T.box },
        .dist_bs => .{ T.box, T.lseg },
        .inter_lb => .{ T.line, T.box },
        .dist_cpoly => .{ T.circle, T.polygon },
        .dist_polyc => .{ T.polygon, T.circle },
        .dist_ppoly, .pt_contained_poly => .{ T.point, T.polygon },
        .dist_polyp, .poly_contain_pt => .{ T.polygon, T.point },
        .dist_pc, .pt_contained_circle => .{ T.point, T.circle },
        .dist_cpoint, .circle_contain_pt, .circle_add_pt, .circle_sub_pt, .circle_mul_pt, .circle_div_pt => .{ T.circle, T.point },
        else => blk: {
            // The rest take their own type, named by the prefix.
            const own: T = if (starts(name, "point")) T.point else if (starts(name, "box")) T.box else if (starts(name, "line")) T.line else if (starts(name, "path")) T.path else if (starts(name, "lseg") or starts(name, "close_lseg")) T.lseg else if (starts(name, "poly")) T.polygon else T.circle;
            break :blk .{ own, own };
        },
    };
    const arity: u8 = switch (f) {
        .box_center, .path_npoints, .path_length, .line_vertical, .line_horizontal, .lseg_length, .lseg_vertical,
        .lseg_horizontal, .lseg_center, .poly_npoints, .poly_center, .circle_center => 1,
        else => 2,
    };
    return .{ .args = args, .arity = arity, .result = result };
}

fn starts(name: []const u8, prefix: []const u8) bool {
    if (name.len < prefix.len) return false;
    for (prefix, name[0..prefix.len]) |a, b| if (a != b) return false;
    return true;
}

/// The support function named `name` (lower case), if any.
pub fn byName(name: []const u8) ?Fn {
    var lower: [32]u8 = undefined;
    if (name.len > lower.len) return null;
    for (name, 0..) |c, i| lower[i] = if (c >= 'A' and c <= 'Z') c + 32 else c;
    return std.meta.stringToEnum(Fn, lower[0..name.len]);
}

/// One pg_operator entry: `op` with the function's argument types (one
/// argument: a prefix operator).
pub const Operator = struct { op: ast.Op, func: Fn };

pub const operators = [_]Operator{
    .{ .op = .shift_left, .func = .point_left },        .{ .op = .shift_left, .func = .box_left },
    .{ .op = .shift_left, .func = .poly_left },         .{ .op = .shift_left, .func = .circle_left },
    .{ .op = .shift_right, .func = .point_right },      .{ .op = .shift_right, .func = .box_right },
    .{ .op = .shift_right, .func = .poly_right },       .{ .op = .shift_right, .func = .circle_right },
    .{ .op = .over_left, .func = .box_overleft },       .{ .op = .over_left, .func = .poly_overleft },
    .{ .op = .over_left, .func = .circle_overleft },    .{ .op = .over_right, .func = .box_overright },
    .{ .op = .over_right, .func = .poly_overright },    .{ .op = .over_right, .func = .circle_overright },
    .{ .op = .strict_below, .func = .point_below },     .{ .op = .strict_below, .func = .box_below },
    .{ .op = .strict_below, .func = .poly_below },      .{ .op = .strict_below, .func = .circle_below },
    .{ .op = .strict_above, .func = .point_above },     .{ .op = .strict_above, .func = .box_above },
    .{ .op = .strict_above, .func = .poly_above },      .{ .op = .strict_above, .func = .circle_above },
    .{ .op = .over_below, .func = .box_overbelow },     .{ .op = .over_below, .func = .poly_overbelow },
    .{ .op = .over_below, .func = .circle_overbelow },  .{ .op = .over_above, .func = .box_overabove },
    .{ .op = .over_above, .func = .poly_overabove },    .{ .op = .over_above, .func = .circle_overabove },
    .{ .op = .below, .func = .point_below },            .{ .op = .below, .func = .box_below_eq },
    .{ .op = .above, .func = .point_above },            .{ .op = .above, .func = .box_above_eq },
    .{ .op = .contained, .func = .on_pb },              .{ .op = .contained, .func = .on_ppath },
    .{ .op = .contained, .func = .pt_contained_poly },  .{ .op = .contained, .func = .pt_contained_circle },
    .{ .op = .contained, .func = .on_pl },              .{ .op = .contained, .func = .on_ps },
    .{ .op = .contained, .func = .on_sl },              .{ .op = .contained, .func = .on_sb },
    .{ .op = .contained, .func = .box_contained },      .{ .op = .contained, .func = .poly_contained },
    .{ .op = .contained, .func = .circle_contained },   .{ .op = .contains, .func = .box_contain_pt },
    .{ .op = .contains, .func = .path_contain_pt },     .{ .op = .contains, .func = .poly_contain_pt },
    .{ .op = .contains, .func = .circle_contain_pt },   .{ .op = .contains, .func = .box_contain },
    .{ .op = .contains, .func = .poly_contain },        .{ .op = .contains, .func = .circle_contain },
    .{ .op = .same, .func = .point_eq },                .{ .op = .same, .func = .box_same },
    .{ .op = .same, .func = .poly_same },               .{ .op = .same, .func = .circle_same },
    .{ .op = .overlap, .func = .box_overlap },          .{ .op = .overlap, .func = .poly_overlap },
    .{ .op = .overlap, .func = .circle_overlap },       .{ .op = .ne, .func = .point_ne },
    .{ .op = .eq, .func = .box_eq },                    .{ .op = .lt, .func = .box_lt },
    .{ .op = .gt, .func = .box_gt },                    .{ .op = .le, .func = .box_le },
    .{ .op = .ge, .func = .box_ge },                    .{ .op = .eq, .func = .path_n_eq },
    .{ .op = .lt, .func = .path_n_lt },                 .{ .op = .gt, .func = .path_n_gt },
    .{ .op = .le, .func = .path_n_le },                 .{ .op = .ge, .func = .path_n_ge },
    .{ .op = .eq, .func = .lseg_eq },                   .{ .op = .ne, .func = .lseg_ne },
    .{ .op = .lt, .func = .lseg_lt },                   .{ .op = .gt, .func = .lseg_gt },
    .{ .op = .le, .func = .lseg_le },                   .{ .op = .ge, .func = .lseg_ge },
    .{ .op = .eq, .func = .circle_eq },                 .{ .op = .ne, .func = .circle_ne },
    .{ .op = .lt, .func = .circle_lt },                 .{ .op = .gt, .func = .circle_gt },
    .{ .op = .le, .func = .circle_le },                 .{ .op = .ge, .func = .circle_ge },
    .{ .op = .eq, .func = .line_eq },                   .{ .op = .distance, .func = .point_distance },
    .{ .op = .distance, .func = .dist_pl },             .{ .op = .distance, .func = .dist_lp },
    .{ .op = .distance, .func = .dist_ps },             .{ .op = .distance, .func = .dist_sp },
    .{ .op = .distance, .func = .dist_pb },             .{ .op = .distance, .func = .dist_bp },
    .{ .op = .distance, .func = .dist_sl },             .{ .op = .distance, .func = .dist_ls },
    .{ .op = .distance, .func = .dist_sb },             .{ .op = .distance, .func = .dist_bs },
    .{ .op = .distance, .func = .dist_ppath },          .{ .op = .distance, .func = .dist_pathp },
    .{ .op = .distance, .func = .box_distance },        .{ .op = .distance, .func = .path_distance },
    .{ .op = .distance, .func = .line_distance },       .{ .op = .distance, .func = .lseg_distance },
    .{ .op = .distance, .func = .poly_distance },       .{ .op = .distance, .func = .circle_distance },
    .{ .op = .distance, .func = .dist_pc },             .{ .op = .distance, .func = .dist_cpoint },
    .{ .op = .distance, .func = .dist_ppoly },          .{ .op = .distance, .func = .dist_polyp },
    .{ .op = .distance, .func = .dist_cpoly },          .{ .op = .distance, .func = .dist_polyc },
    .{ .op = .add, .func = .point_add },                .{ .op = .sub, .func = .point_sub },
    .{ .op = .mul, .func = .point_mul },                .{ .op = .div, .func = .point_div },
    .{ .op = .add, .func = .path_add },                 .{ .op = .add, .func = .path_add_pt },
    .{ .op = .sub, .func = .path_sub_pt },              .{ .op = .mul, .func = .path_mul_pt },
    .{ .op = .div, .func = .path_div_pt },              .{ .op = .add, .func = .box_add },
    .{ .op = .sub, .func = .box_sub },                  .{ .op = .mul, .func = .box_mul },
    .{ .op = .div, .func = .box_div },                  .{ .op = .add, .func = .circle_add_pt },
    .{ .op = .sub, .func = .circle_sub_pt },            .{ .op = .mul, .func = .circle_mul_pt },
    .{ .op = .div, .func = .circle_div_pt },            .{ .op = .bit_xor, .func = .box_intersect },
    .{ .op = .bit_xor, .func = .lseg_interpt },         .{ .op = .bit_xor, .func = .line_interpt },
    .{ .op = .bit_xor, .func = .path_npoints },         .{ .op = .bit_xor, .func = .poly_npoints },
    .{ .op = .intersects, .func = .path_inter },        .{ .op = .intersects, .func = .box_overlap },
    .{ .op = .intersects, .func = .lseg_intersect },    .{ .op = .intersects, .func = .inter_sl },
    .{ .op = .intersects, .func = .inter_sb },          .{ .op = .intersects, .func = .inter_lb },
    .{ .op = .intersects, .func = .line_intersect },    .{ .op = .length, .func = .path_length },
    .{ .op = .length, .func = .lseg_length },           .{ .op = .horizontal, .func = .point_horiz },
    .{ .op = .horizontal, .func = .lseg_horizontal },   .{ .op = .horizontal, .func = .line_horizontal },
    .{ .op = .exists_any, .func = .point_vert },        .{ .op = .exists_any, .func = .lseg_vertical },
    .{ .op = .exists_any, .func = .line_vertical },     .{ .op = .parallel, .func = .lseg_parallel },
    .{ .op = .parallel, .func = .line_parallel },       .{ .op = .perpendicular, .func = .lseg_perp },
    .{ .op = .perpendicular, .func = .line_perp },      .{ .op = .closest, .func = .close_pl },
    .{ .op = .closest, .func = .close_ps },             .{ .op = .closest, .func = .close_pb },
    .{ .op = .closest, .func = .close_sb },             .{ .op = .closest, .func = .close_ls },
    .{ .op = .closest, .func = .close_lseg },           .{ .op = .path_match, .func = .box_center },
    .{ .op = .path_match, .func = .lseg_center },       .{ .op = .path_match, .func = .poly_center },
    .{ .op = .path_match, .func = .circle_center },
};

/// Whether `op` names a geometric operator (binary or, `prefix`, unary).
pub fn hasOperator(op: ast.Op, prefix: bool) bool {
    for (operators) |entry| if (entry.op == op and (signature(entry.func).arity == 1) == prefix) return true;
    return false;
}

/// ext_op / geo_call's `integer` of a support function: above the Op.
pub fn encode(f: Fn) i64 {
    return (@as(i64, @intFromEnum(f)) + 1) << 16;
}
pub fn decode(integer: i64) ?Fn {
    if (integer < 1 << 16) return null;
    return @enumFromInt((integer >> 16) - 1);
}

pub const Arg = union(enum) { point: Point, box: Box, geo: []const u8, float8: f64, int4: i64 };
pub const Result = union(enum) { null_value, boolean: bool, float8: f64, int4: i32, point: Point, box: Box, written };

fn lsegOf(arg: Arg) Lseg {
    return geometry.lseg(arg.geo);
}
fn lineOf(arg: Arg) Line {
    return geometry.line(arg.geo);
}
fn circleOf(arg: Arg) Circle {
    return geometry.circle(arg.geo);
}
fn pointsOf(arg: Arg) Points {
    return .{ .bytes = arg.geo };
}

fn closeResult(p: Point, distance: f64) Result {
    return if (isNan(distance)) .null_value else .{ .point = p };
}

/// A copy of a path whose points each pass through `op` with `p`.
fn mapPath(path: []const u8, p: Point, comptime op: fn (Point, Point) Error!Point, out: *geometry.Writer) Error!Result {
    const points: Points = .{ .bytes = path };
    try out.beginPoints(.path, geometry.closed(path), points.len());
    for (0..points.len()) |i| try out.point(try op(points.at(i), p));
    return .written;
}

fn circleWith(c: Circle, center: Point, radius: f64, out: *geometry.Writer) Error!Result {
    _ = c;
    try geometry.writeCircle(out, .{ .center = center, .radius = radius });
    return .written;
}

/// Evaluates a support function over non-NULL arguments of its
/// signature; a path, polygon or circle result is written to `out`.
pub fn evaluate(f: Fn, args: []const Arg, out: *geometry.Writer) Error!Result {
    const a = args[0];
    const b = if (args.len > 1) args[1] else a;
    return switch (f) {
        .point_left => .{ .boolean = fpLt(a.point.x, b.point.x) },
        .point_right => .{ .boolean = fpGt(a.point.x, b.point.x) },
        .point_above => .{ .boolean = fpGt(a.point.y, b.point.y) },
        .point_below => .{ .boolean = fpLt(a.point.y, b.point.y) },
        .point_vert => .{ .boolean = fpEq(a.point.x, b.point.x) },
        .point_horiz => .{ .boolean = fpEq(a.point.y, b.point.y) },
        .point_eq => .{ .boolean = pointEq(a.point, b.point) },
        .point_ne => .{ .boolean = !pointEq(a.point, b.point) },
        .point_distance => .{ .float8 = try pointDt(a.point, b.point) },
        .point_add => .{ .point = try pointAdd(a.point, b.point) },
        .point_sub => .{ .point = try pointSub(a.point, b.point) },
        .point_mul => .{ .point = try pointMul(a.point, b.point) },
        .point_div => .{ .point = try pointDiv(a.point, b.point) },
        .on_pb => .{ .boolean = boxContainPoint(b.box, a.point) },
        .box_contain_pt => .{ .boolean = boxContainPoint(a.box, b.point) },
        .on_ppath => .{ .boolean = try onPpath(a.point, pointsOf(b)) },
        .path_contain_pt => .{ .boolean = try onPpath(b.point, pointsOf(a)) },
        .on_pl => .{ .boolean = try lineContainPoint(lineOf(b), a.point) },
        .on_ps => .{ .boolean = try lsegContainPoint(lsegOf(b), a.point) },
        .on_sl => blk: {
            const s = lsegOf(a);
            const l = lineOf(b);
            break :blk .{ .boolean = try lineContainPoint(l, s.a) and try lineContainPoint(l, s.b) };
        },
        .on_sb => blk: {
            const s = lsegOf(a);
            break :blk .{ .boolean = boxContainPoint(b.box, s.a) and boxContainPoint(b.box, s.b) };
        },
        .box_same => .{ .boolean = pointEq(a.box.high, b.box.high) and pointEq(a.box.low, b.box.low) },
        .box_overlap => .{ .boolean = boxOv(a.box, b.box) },
        .box_left => .{ .boolean = fpLt(a.box.high.x, b.box.low.x) },
        .box_overleft => .{ .boolean = fpLe(a.box.high.x, b.box.high.x) },
        .box_right => .{ .boolean = fpGt(a.box.low.x, b.box.high.x) },
        .box_overright => .{ .boolean = fpGe(a.box.low.x, b.box.low.x) },
        .box_below => .{ .boolean = fpLt(a.box.high.y, b.box.low.y) },
        .box_overbelow => .{ .boolean = fpLe(a.box.high.y, b.box.high.y) },
        .box_above => .{ .boolean = fpGt(a.box.low.y, b.box.high.y) },
        .box_overabove => .{ .boolean = fpGe(a.box.low.y, b.box.low.y) },
        .box_contained => .{ .boolean = boxContainBox(b.box, a.box) },
        .box_contain => .{ .boolean = boxContainBox(a.box, b.box) },
        .box_below_eq => .{ .boolean = fpLe(a.box.high.y, b.box.low.y) },
        .box_above_eq => .{ .boolean = fpGe(a.box.low.y, b.box.high.y) },
        .box_lt => .{ .boolean = fpLt(try boxAr(a.box), try boxAr(b.box)) },
        .box_gt => .{ .boolean = fpGt(try boxAr(a.box), try boxAr(b.box)) },
        .box_eq => .{ .boolean = fpEq(try boxAr(a.box), try boxAr(b.box)) },
        .box_le => .{ .boolean = fpLe(try boxAr(a.box), try boxAr(b.box)) },
        .box_ge => .{ .boolean = fpGe(try boxAr(a.box), try boxAr(b.box)) },
        .box_distance => .{ .float8 = try pointDt(try boxCn(a.box), try boxCn(b.box)) },
        .box_center => .{ .point = try boxCn(a.box) },
        .box_intersect => blk: {
            if (!boxOv(a.box, b.box)) break :blk .null_value;
            break :blk .{ .box = .{
                .high = .{ .x = floatMin(a.box.high.x, b.box.high.x), .y = floatMin(a.box.high.y, b.box.high.y) },
                .low = .{ .x = floatMax(a.box.low.x, b.box.low.x), .y = floatMax(a.box.low.y, b.box.low.y) },
            } };
        },
        .box_add => .{ .box = .{ .high = try pointAdd(a.box.high, b.point), .low = try pointAdd(a.box.low, b.point) } },
        .box_sub => .{ .box = .{ .high = try pointSub(a.box.high, b.point), .low = try pointSub(a.box.low, b.point) } },
        .box_mul => .{ .box = boxConstruct(try pointMul(a.box.high, b.point), try pointMul(a.box.low, b.point)) },
        .box_div => .{ .box = boxConstruct(try pointDiv(a.box.high, b.point), try pointDiv(a.box.low, b.point)) },
        .line_intersect => .{ .boolean = try lineInterptLine(null, lineOf(a), lineOf(b)) },
        .line_parallel => .{ .boolean = !try lineInterptLine(null, lineOf(a), lineOf(b)) },
        .line_perp => .{ .boolean = try linePerp(lineOf(a), lineOf(b)) },
        .line_vertical => .{ .boolean = fpZero(lineOf(a).b) },
        .line_horizontal => .{ .boolean = fpZero(lineOf(a).a) },
        .line_eq => .{ .boolean = try lineEq(lineOf(a), lineOf(b)) },
        .line_distance => .{ .float8 = try lineDistance(lineOf(a), lineOf(b)) },
        .line_interpt => blk: {
            var p: Point = undefined;
            break :blk if (try lineInterptLine(&p, lineOf(a), lineOf(b))) .{ .point = p } else .null_value;
        },
        .path_n_lt => .{ .boolean = pointsOf(a).len() < pointsOf(b).len() },
        .path_n_gt => .{ .boolean = pointsOf(a).len() > pointsOf(b).len() },
        .path_n_eq => .{ .boolean = pointsOf(a).len() == pointsOf(b).len() },
        .path_n_le => .{ .boolean = pointsOf(a).len() <= pointsOf(b).len() },
        .path_n_ge => .{ .boolean = pointsOf(a).len() >= pointsOf(b).len() },
        .path_npoints, .poly_npoints => .{ .int4 = @intCast(pointsOf(a).len()) },
        .path_inter => .{ .boolean = try pathInter(pointsOf(a), pointsOf(b)) },
        .path_distance => if (try segmentsDistance(pointsOf(a), pointsOf(b))) |d| .{ .float8 = d } else .null_value,
        .path_length => .{ .float8 = try pathLength(a.geo) },
        .path_add => blk: {
            if (geometry.closed(a.geo) or geometry.closed(b.geo)) break :blk .null_value;
            const p1 = pointsOf(a);
            const p2 = pointsOf(b);
            try out.beginPoints(.path, false, p1.len() + p2.len());
            for (0..p1.len()) |i| try out.point(p1.at(i));
            for (0..p2.len()) |i| try out.point(p2.at(i));
            break :blk .written;
        },
        .path_add_pt => mapPath(a.geo, b.point, pointAdd, out),
        .path_sub_pt => mapPath(a.geo, b.point, pointSub, out),
        .path_mul_pt => mapPath(a.geo, b.point, pointMul, out),
        .path_div_pt => mapPath(a.geo, b.point, pointDiv, out),
        .lseg_length => blk: {
            const s = lsegOf(a);
            break :blk .{ .float8 = try pointDt(s.a, s.b) };
        },
        .lseg_intersect => .{ .boolean = try lsegInterptLseg(null, lsegOf(a), lsegOf(b)) },
        .lseg_parallel => .{ .boolean = fpEq(try lsegSl(lsegOf(a)), try lsegSl(lsegOf(b))) },
        .lseg_perp => .{ .boolean = fpEq(try lsegSl(lsegOf(a)), try lsegInvsl(lsegOf(b))) },
        .lseg_vertical => blk: {
            const s = lsegOf(a);
            break :blk .{ .boolean = fpEq(s.a.x, s.b.x) };
        },
        .lseg_horizontal => blk: {
            const s = lsegOf(a);
            break :blk .{ .boolean = fpEq(s.a.y, s.b.y) };
        },
        .lseg_eq, .lseg_ne => blk: {
            const s = lsegOf(a);
            const t = lsegOf(b);
            const same = pointEq(s.a, t.a) and pointEq(s.b, t.b);
            break :blk .{ .boolean = if (f == .lseg_eq) same else !same };
        },
        .lseg_lt, .lseg_le, .lseg_gt, .lseg_ge => blk: {
            const s = lsegOf(a);
            const t = lsegOf(b);
            const x = try pointDt(s.a, s.b);
            const y = try pointDt(t.a, t.b);
            break :blk .{ .boolean = switch (f) {
                .lseg_lt => fpLt(x, y),
                .lseg_le => fpLe(x, y),
                .lseg_gt => fpGt(x, y),
                else => fpGe(x, y),
            } };
        },
        .lseg_distance => .{ .float8 = try lsegCloseptLseg(null, lsegOf(a), lsegOf(b)) },
        .lseg_center => .{ .point = try lsegCenter(lsegOf(a)) },
        .lseg_interpt => blk: {
            var p: Point = undefined;
            break :blk if (try lsegInterptLseg(&p, lsegOf(a), lsegOf(b))) .{ .point = p } else .null_value;
        },
        .dist_pl => .{ .float8 = try lineCloseptPoint(null, lineOf(b), a.point) },
        .dist_lp => .{ .float8 = try lineCloseptPoint(null, lineOf(a), b.point) },
        .dist_ps => .{ .float8 = try lsegCloseptPoint(null, lsegOf(b), a.point) },
        .dist_sp => .{ .float8 = try lsegCloseptPoint(null, lsegOf(a), b.point) },
        .dist_ppath => .{ .float8 = try distPpath(a.point, pointsOf(b)) },
        .dist_pathp => .{ .float8 = try distPpath(b.point, pointsOf(a)) },
        .dist_pb => .{ .float8 = try boxCloseptPoint(null, b.box, a.point) },
        .dist_bp => .{ .float8 = try boxCloseptPoint(null, a.box, b.point) },
        .dist_sl => .{ .float8 = try lsegCloseptLine(null, lsegOf(a), lineOf(b)) },
        .dist_ls => .{ .float8 = try lsegCloseptLine(null, lsegOf(b), lineOf(a)) },
        .dist_sb => .{ .float8 = try boxCloseptLseg(null, b.box, lsegOf(a)) },
        .dist_bs => .{ .float8 = try boxCloseptLseg(null, a.box, lsegOf(b)) },
        .dist_cpoly, .dist_polyc => blk: {
            const c = circleOf(if (f == .dist_cpoly) a else b);
            const poly = pointsOf(if (f == .dist_cpoly) b else a);
            const d = try mi(try distPpoly(c.center, poly), c.radius);
            break :blk .{ .float8 = if (d < 0.0) 0.0 else d };
        },
        .dist_ppoly => .{ .float8 = try distPpoly(a.point, pointsOf(b)) },
        .dist_polyp => .{ .float8 = try distPpoly(b.point, pointsOf(a)) },
        .dist_pc => .{ .float8 = try distPc(a.point, circleOf(b)) },
        .dist_cpoint => .{ .float8 = try distPc(b.point, circleOf(a)) },
        .close_pl => blk: {
            var p: Point = undefined;
            const d = try lineCloseptPoint(&p, lineOf(b), a.point);
            break :blk closeResult(p, d);
        },
        .close_ps => blk: {
            var p: Point = undefined;
            const d = try lsegCloseptPoint(&p, lsegOf(b), a.point);
            break :blk closeResult(p, d);
        },
        .close_lseg => blk: {
            const l1 = lsegOf(a);
            const l2 = lsegOf(b);
            if (try lsegSl(l1) == try lsegSl(l2)) break :blk .null_value;
            var p: Point = undefined;
            const d = try lsegCloseptLseg(&p, l2, l1);
            break :blk closeResult(p, d);
        },
        .close_pb => blk: {
            var p: Point = undefined;
            const d = try boxCloseptPoint(&p, b.box, a.point);
            break :blk closeResult(p, d);
        },
        .close_ls => blk: {
            const l = lineOf(a);
            const s = lsegOf(b);
            if (try lsegSl(s) == try lineSl(l)) break :blk .null_value;
            var p: Point = undefined;
            const d = try lsegCloseptLine(&p, s, l);
            break :blk closeResult(p, d);
        },
        .close_sb => blk: {
            var p: Point = undefined;
            const d = try boxCloseptLseg(&p, b.box, lsegOf(a));
            break :blk closeResult(p, d);
        },
        .inter_sl => .{ .boolean = try lsegInterptLine(null, lsegOf(a), lineOf(b)) },
        .inter_sb => .{ .boolean = try boxInterptLseg(null, b.box, lsegOf(a)) },
        .inter_lb => .{ .boolean = try interLb(lineOf(a), b.box) },
        .poly_left => .{ .boolean = boundBox(a.geo).high.x < boundBox(b.geo).low.x },
        .poly_overleft => .{ .boolean = boundBox(a.geo).high.x <= boundBox(b.geo).high.x },
        .poly_right => .{ .boolean = boundBox(a.geo).low.x > boundBox(b.geo).high.x },
        .poly_overright => .{ .boolean = boundBox(a.geo).low.x >= boundBox(b.geo).low.x },
        .poly_below => .{ .boolean = boundBox(a.geo).high.y < boundBox(b.geo).low.y },
        .poly_overbelow => .{ .boolean = boundBox(a.geo).high.y <= boundBox(b.geo).high.y },
        .poly_above => .{ .boolean = boundBox(a.geo).low.y > boundBox(b.geo).high.y },
        .poly_overabove => .{ .boolean = boundBox(a.geo).low.y >= boundBox(b.geo).low.y },
        .poly_same => .{ .boolean = pointsOf(a).len() == pointsOf(b).len() and plistSame(pointsOf(a), pointsOf(b)) },
        .poly_overlap => .{ .boolean = try polyOverlap(pointsOf(a), pointsOf(b)) },
        .poly_contain => .{ .boolean = try polyContainPoly(pointsOf(a), pointsOf(b)) },
        .poly_contained => .{ .boolean = try polyContainPoly(pointsOf(b), pointsOf(a)) },
        .poly_contain_pt => .{ .boolean = try pointInside(b.point, pointsOf(a)) != 0 },
        .pt_contained_poly => .{ .boolean = try pointInside(a.point, pointsOf(b)) != 0 },
        .poly_distance => blk: {
            if (try polyOverlap(pointsOf(a), pointsOf(b))) break :blk .{ .float8 = 0.0 };
            break :blk if (try segmentsDistance(pointsOf(a), pointsOf(b))) |d| .{ .float8 = d } else .null_value;
        },
        .poly_center => .{ .point = (try polyToCircle(a.geo)).center },
        .circle_same => blk: {
            const c1 = circleOf(a);
            const c2 = circleOf(b);
            break :blk .{ .boolean = ((isNan(c1.radius) and isNan(c2.radius)) or fpEq(c1.radius, c2.radius)) and pointEq(c1.center, c2.center) };
        },
        .circle_overlap => .{ .boolean = fpLe(try pointDt(circleOf(a).center, circleOf(b).center), try pl(circleOf(a).radius, circleOf(b).radius)) },
        .circle_overleft => .{ .boolean = fpLe(try pl(circleOf(a).center.x, circleOf(a).radius), try pl(circleOf(b).center.x, circleOf(b).radius)) },
        .circle_left => .{ .boolean = fpLt(try pl(circleOf(a).center.x, circleOf(a).radius), try mi(circleOf(b).center.x, circleOf(b).radius)) },
        .circle_right => .{ .boolean = fpGt(try mi(circleOf(a).center.x, circleOf(a).radius), try pl(circleOf(b).center.x, circleOf(b).radius)) },
        .circle_overright => .{ .boolean = fpGe(try mi(circleOf(a).center.x, circleOf(a).radius), try mi(circleOf(b).center.x, circleOf(b).radius)) },
        .circle_contained => .{ .boolean = fpLe(try pointDt(circleOf(a).center, circleOf(b).center), try mi(circleOf(b).radius, circleOf(a).radius)) },
        .circle_contain => .{ .boolean = fpLe(try pointDt(circleOf(a).center, circleOf(b).center), try mi(circleOf(a).radius, circleOf(b).radius)) },
        .circle_below => .{ .boolean = fpLt(try pl(circleOf(a).center.y, circleOf(a).radius), try mi(circleOf(b).center.y, circleOf(b).radius)) },
        .circle_above => .{ .boolean = fpGt(try mi(circleOf(a).center.y, circleOf(a).radius), try pl(circleOf(b).center.y, circleOf(b).radius)) },
        .circle_overbelow => .{ .boolean = fpLe(try pl(circleOf(a).center.y, circleOf(a).radius), try pl(circleOf(b).center.y, circleOf(b).radius)) },
        .circle_overabove => .{ .boolean = fpGe(try mi(circleOf(a).center.y, circleOf(a).radius), try mi(circleOf(b).center.y, circleOf(b).radius)) },
        .circle_eq => .{ .boolean = fpEq(try circleAr(circleOf(a)), try circleAr(circleOf(b))) },
        .circle_ne => .{ .boolean = fpNe(try circleAr(circleOf(a)), try circleAr(circleOf(b))) },
        .circle_lt => .{ .boolean = fpLt(try circleAr(circleOf(a)), try circleAr(circleOf(b))) },
        .circle_gt => .{ .boolean = fpGt(try circleAr(circleOf(a)), try circleAr(circleOf(b))) },
        .circle_le => .{ .boolean = fpLe(try circleAr(circleOf(a)), try circleAr(circleOf(b))) },
        .circle_ge => .{ .boolean = fpGe(try circleAr(circleOf(a)), try circleAr(circleOf(b))) },
        .circle_add_pt => circleWith(circleOf(a), try pointAdd(circleOf(a).center, b.point), circleOf(a).radius, out),
        .circle_sub_pt => circleWith(circleOf(a), try pointSub(circleOf(a).center, b.point), circleOf(a).radius, out),
        .circle_mul_pt => circleWith(circleOf(a), try pointMul(circleOf(a).center, b.point), try mul(circleOf(a).radius, try hypot(b.point.x, b.point.y)), out),
        .circle_div_pt => circleWith(circleOf(a), try pointDiv(circleOf(a).center, b.point), try div(circleOf(a).radius, try hypot(b.point.x, b.point.y)), out),
        .circle_distance => blk: {
            const d = try mi(try pointDt(circleOf(a).center, circleOf(b).center), try pl(circleOf(a).radius, circleOf(b).radius));
            break :blk .{ .float8 = if (d < 0.0) 0.0 else d };
        },
        .circle_contain_pt => .{ .boolean = try pointDt(circleOf(a).center, b.point) <= circleOf(a).radius },
        .pt_contained_circle => .{ .boolean = try pointDt(circleOf(b).center, a.point) <= circleOf(b).radius },
        .circle_center => .{ .point = circleOf(a).center },
    };
}

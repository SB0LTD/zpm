//! The canvas's OpenGL back end: replays a display list with one shader that
//! computes the formulas of canvas_soft.sig for every pixel, so both give
//! the same picture (a step or two of 255 apart from rounding).
//!
//! A `Backend` belongs to one GL context: make it, draw with it and `deinit`
//! it while that context is current. It needs OpenGL 2 (GLSL 1.20 or later).
//! Without that (remote sessions, missing drivers) and with a `fallback`
//! buffer it draws in software and shows the result.

const std = @import("std");
const canvas = @import("canvas.sig");
const soft = @import("canvas_soft.sig");
const space = canvas.space;
const gl = @import("gl");

const Cmd = canvas.Cmd;
const Rect = canvas.Rect;

pub const Error = soft.Error || error{
    /// No shaders here and no fallback buffer of at least w * h * 4 bytes.
    NoShaders,
    /// An image is larger than this graphics card takes.
    ImageTooLarge,
    /// OpenGL reported an error (`last_error`), usually out of memory.
    GlFailed,
};

const V4 = [4]f32;

/// What the shader gets per vertex; the same for all four of a quad but pos.
const Vertex = extern struct {
    /// Position in pixels, kind, alpha.
    pos: V4,
    box: V4,
    radii: V4,
    c0: V4,
    c1: V4,
    axis: V4,
    /// The rounded clip box.
    round: V4,
    /// width, soft, the round clip's radius, a flag.
    param: V4,
};
const ATTRIBUTES = [_][*:0]const u8{ "a_pos", "a_box", "a_radii", "a_c0", "a_c1", "a_axis", "a_round", "a_param" };

const QUADS = 2048;

/// Of a side of a beam, or of the light round one.
const Spot = extern struct {
    /// In clip space.
    p: V4,
    c: V4,
    /// Along and across the light, its length and its reach (0: a side).
    at: V4,
};
const SPOT_ATTRIBUTES = [_][*:0]const u8{ "a_p", "a_c", "a_at" };
const SIDES = 2048;

/// Where scenes are drawn before they are put into the window: several
/// points of each pixel, then their mean in a texture.
const Room = struct { w: i32 = 0, h: i32 = 0, many: u32 = 0, color: u32 = 0, depth: u32 = 0, one: u32 = 0, texture: u32 = 0 };

const Texture = struct { name: u32 = 0, w: u32 = 0, h: u32 = 0, gen: u16 = 0, version: u32 = 0 };

pub const Backend = struct {
    program: u32,
    u_size: i32,
    f: Functions,
    pages: [canvas.MASK_PAGES + canvas.COLOR_PAGES]Page,
    textures: [canvas.MAX_IMAGES]Texture,
    max_texture: i32,
    vertices: [QUADS * 4]Vertex,
    n: usize,
    /// For scenes; without `rooms` or `lamp` they are drawn in software.
    rooms: ?Rooms,
    lamp: u32,
    room: Room,
    spots: [SIDES * 4]Spot,
    n_spots: usize,
    bound: u32,
    width: u32,
    height: u32,
    /// Software drawing when there are no shaders; at least the window's
    /// w * h * 4 bytes.
    fallback: []u8,
    /// Set after `init` instead of a buffer: asked for one the first time
    /// something has to be drawn in software.
    more: ?*const fn () []u8,
    last_error: u32,
    /// Of the last render: draw calls and quads.
    draws: u32,
    quads: u32,
    /// The driver's complaint when the shader did not build.
    log: [512]u8,
    log_len: usize,

    const Page = struct { name: u32 = 0, seen: u64 = 0 };

    /// The context must be current. Never fails: without shaders `render`
    /// uses `fallback`, or says NoShaders.
    pub fn init(b: *Backend, fallback: []u8) void {
        b.program = 0;
        b.u_size = 0;
        b.pages = @splat(.{});
        b.textures = @splat(.{});
        b.n = 0;
        b.rooms = null;
        b.lamp = 0;
        b.room = .{};
        b.n_spots = 0;
        b.bound = 0;
        b.width = 0;
        b.height = 0;
        b.fallback = fallback;
        b.more = null;
        b.last_error = 0;
        b.draws = 0;
        b.quads = 0;
        b.log_len = 0;
        b.max_texture = 0;
        glGetIntegerv(0x0D33, @ptrCast(&b.max_texture));
        b.f = found(Functions) orelse return;
        for ([_][2][]const u8{ .{ head130v, head130f }, .{ head120v, head120f } }) |heads| {
            b.program = b.build(heads[0], vertex_body, heads[1], fragment_body, &ATTRIBUTES);
            if (b.program == 0) continue;
            b.lamp = b.build(heads[0], spot_vertex, heads[1], spot_fragment, &SPOT_ATTRIBUTES);
            break;
        }
        if (b.program == 0) return;
        b.u_size = b.f.glGetUniformLocation(b.program, "u_size");
        b.f.glUseProgram(b.program);
        b.f.glUniform1i(b.f.glGetUniformLocation(b.program, "u_tex"), 0);
        b.f.glUseProgram(0);
        b.rooms = found(Rooms);
    }

    pub fn accelerated(b: *const Backend) bool {
        return b.program != 0;
    }

    /// Free the context's objects; it must be current.
    pub fn deinit(b: *Backend) void {
        for (&b.pages) |*p| {
            if (p.name != 0) gl.glDeleteTextures(1, &p.name);
            p.* = .{};
        }
        for (&b.textures) |*t| {
            if (t.name != 0) gl.glDeleteTextures(1, &t.name);
            t.* = .{};
        }
        b.leaveRoom();
        if (b.lamp != 0) b.f.glDeleteProgram(b.lamp);
        b.lamp = 0;
        if (b.program != 0) b.f.glDeleteProgram(b.program);
        b.program = 0;
    }

    fn build(b: *Backend, vertex_head: []const u8, vertex: []const u8, fragment_head: []const u8, fragment: []const u8, names: []const [*:0]const u8) u32 {
        const f = &b.f;
        const v = b.shader(0x8B31, vertex_head, vertex);
        const p = b.shader(0x8B30, fragment_head, fragment);
        defer {
            if (v != 0) f.glDeleteShader(v);
            if (p != 0) f.glDeleteShader(p);
        }
        if (v == 0 or p == 0) return 0;
        const program = f.glCreateProgram();
        f.glAttachShader(program, v);
        f.glAttachShader(program, p);
        for (names, 0..) |name, i| f.glBindAttribLocation(program, @intCast(i), name);
        f.glLinkProgram(program);
        var ok: i32 = 0;
        f.glGetProgramiv(program, 0x8B82, &ok);
        if (ok != 0) return program;
        var len: i32 = 0;
        f.glGetProgramInfoLog(program, b.log.len, &len, &b.log);
        b.log_len = @intCast(std.math.clamp(len, 0, b.log.len));
        f.glDeleteProgram(program);
        return 0;
    }

    fn shader(b: *Backend, kind: u32, head: []const u8, body: []const u8) u32 {
        const f = &b.f;
        const s = f.glCreateShader(kind);
        const parts = [_][*]const u8{ head.ptr, body.ptr };
        const lens = [_]i32{ @intCast(head.len), @intCast(body.len) };
        f.glShaderSource(s, 2, &parts, &lens);
        f.glCompileShader(s);
        var ok: i32 = 0;
        f.glGetShaderiv(s, 0x8B81, &ok);
        if (ok != 0) return s;
        var len: i32 = 0;
        f.glGetShaderInfoLog(s, b.log.len, &len, &b.log);
        b.log_len = @intCast(std.math.clamp(len, 0, b.log.len));
        f.glDeleteShader(s);
        return 0;
    }

    /// Clear the target to `background` and draw `l` (whose size must be the
    /// framebuffer's). Swapping buffers is the caller's.
    pub fn render(b: *Backend, l: *const canvas.List, images: *const canvas.Images, atlas: *const canvas.Atlas, background: canvas.Color) Error!void {
        // Errors left by others; a lost context reports them for ever.
        for (0..64) |_| {
            if (glGetError() == 0) break;
        } else return error.GlFailed;
        b.last_error = 0;
        b.width = l.width;
        b.height = l.height;
        b.draws = 0;
        b.quads = 0;
        gl.glViewport(0, 0, @intCast(l.width), @intCast(l.height));
        gl.glDisable(gl.SCISSOR_TEST);
        gl.glDisable(gl.DEPTH_TEST);
        gl.glDisable(0x0B44); // face culling
        if (b.program == 0) return b.inSoftware(l, images, atlas, background);

        const bg = soft.premul(background);
        gl.glClearColor(bg[0], bg[1], bg[2], bg[3]);
        gl.glClear(gl.COLOR_BUFFER_BIT);
        const f = &b.f;
        f.glActiveTexture(0x84C0);
        try b.uploadAtlas(atlas);
        // Pictures that were removed give their memory back.
        for (&b.textures, &images.slots) |*t, *slot| {
            if (t.name == 0 or slot.used) continue;
            gl.glDeleteTextures(1, &t.name);
            t.* = .{};
        }
        gl.glEnable(gl.BLEND);
        gl.glBlendFunc(1, gl.ONE_MINUS_SRC_ALPHA);
        f.glBindBuffer(0x8892, 0);
        b.forQuads();
        defer {
            for (0..ATTRIBUTES.len) |i| f.glDisableVertexAttribArray(@intCast(i));
            f.glUseProgram(0);
            gl.glBindTexture(gl.TEXTURE_2D, 0);
        }
        b.n = 0;
        b.bound = 0;
        for (l.commands()) |*cmd| try b.command(l, images, atlas, cmd);
        b.flush();
        const e = glGetError();
        if (e != 0) {
            b.last_error = e;
            return error.GlFailed;
        }
    }

    fn inSoftware(b: *Backend, l: *const canvas.List, images: *const canvas.Images, atlas: *const canvas.Atlas, background: canvas.Color) Error!void {
        const need = @as(usize, l.width) * l.height * 4;
        if (b.fallback.len < need) if (b.more) |ask| {
            b.fallback = ask();
        };
        if (b.fallback.len < need) return error.NoShaders;
        const t = try soft.Target.init(b.fallback[0..need], l.width, l.height);
        t.clear(background);
        try soft.render(l, images, atlas, t);
        gl.glDisable(gl.BLEND);
        gl.glDisable(gl.TEXTURE_2D);
        gl.glMatrixMode(gl.PROJECTION);
        gl.glLoadIdentity();
        gl.glMatrixMode(gl.MODELVIEW);
        gl.glLoadIdentity();
        gl.glPixelStorei(gl.UNPACK_ALIGNMENT, 4);
        glRasterPos2f(-1, 1);
        glPixelZoom(1, -1);
        glDrawPixels(@intCast(l.width), @intCast(l.height), gl.RGBA, gl.UNSIGNED_BYTE, t.pixels.ptr);
    }

    /// The back buffer's pixels, rows top to bottom. `out`: w * h * 4 bytes
    /// of the last render's size.
    pub fn readPixels(b: *Backend, out: []u8) Error!void {
        const row = @as(usize, b.width) * 4;
        if (out.len != row * b.height or out.len == 0) return error.BadTarget;
        gl.glPixelStorei(gl.PACK_ALIGNMENT, 4);
        gl.glReadPixels(0, 0, @intCast(b.width), @intCast(b.height), gl.RGBA, gl.UNSIGNED_BYTE, out.ptr);
        for (0..b.height / 2) |y| {
            const a = out[y * row ..][0..row];
            const z = out[(b.height - 1 - y) * row ..][0..row];
            for (a, z) |*p, *q| std.mem.swap(u8, p, q);
        }
    }

    fn forQuads(b: *Backend) void {
        const f = &b.f;
        f.glUseProgram(b.program);
        f.glUniform2f(b.u_size, @floatFromInt(b.width), @floatFromInt(b.height));
        for (0..ATTRIBUTES.len) |i| {
            f.glEnableVertexAttribArray(@intCast(i));
            f.glVertexAttribPointer(@intCast(i), 4, 0x1406, 0, @sizeOf(Vertex), @as([*]const u8, @ptrCast(&b.vertices)) + i * 16);
        }
    }

    // ── Things in space ─────────────────────────────────────────────────────

    fn leaveRoom(b: *Backend) void {
        const f = b.rooms orelse return;
        const r = &b.room;
        if (r.many != 0) f.glDeleteFramebuffers(1, &r.many);
        if (r.one != 0) f.glDeleteFramebuffers(1, &r.one);
        if (r.color != 0) f.glDeleteRenderbuffers(1, &r.color);
        if (r.depth != 0) f.glDeleteRenderbuffers(1, &r.depth);
        if (r.texture != 0) gl.glDeleteTextures(1, &r.texture);
        r.* = .{};
    }

    /// False: this card can not draw scenes of this size.
    fn enterRoom(b: *Backend, w: i32, h: i32) bool {
        const f = b.rooms orelse return false;
        if (b.lamp == 0 or w > b.max_texture or h > b.max_texture) return false;
        const r = &b.room;
        if (r.many != 0 and r.w == w and r.h == h) {
            f.glBindFramebuffer(0x8D40, r.many);
            return true;
        }
        b.leaveRoom();
        r.w = w;
        r.h = h;
        var most: i32 = 0;
        glGetIntegerv(0x8D57, @ptrCast(&most));
        const each = std.math.clamp(most, 0, 4);
        r.texture = newTexture();
        gl.glTexImage2D(gl.TEXTURE_2D, 0, 0x8058, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
        f.glGenFramebuffers(1, &r.one);
        f.glBindFramebuffer(0x8D40, r.one);
        f.glFramebufferTexture2D(0x8D40, 0x8CE0, gl.TEXTURE_2D, r.texture, 0);
        const first = f.glCheckFramebufferStatus(0x8D40) == 0x8CD5;
        f.glGenFramebuffers(1, &r.many);
        f.glBindFramebuffer(0x8D40, r.many);
        f.glGenRenderbuffers(1, &r.color);
        f.glBindRenderbuffer(0x8D41, r.color);
        f.glRenderbufferStorageMultisample(0x8D41, each, 0x8058, w, h);
        f.glFramebufferRenderbuffer(0x8D40, 0x8CE0, 0x8D41, r.color);
        f.glGenRenderbuffers(1, &r.depth);
        f.glBindRenderbuffer(0x8D41, r.depth);
        f.glRenderbufferStorageMultisample(0x8D41, each, 0x81A6, w, h);
        f.glFramebufferRenderbuffer(0x8D40, 0x8D00, 0x8D41, r.depth);
        f.glBindRenderbuffer(0x8D41, 0);
        if (first and f.glCheckFramebufferStatus(0x8D40) == 0x8CD5 and glGetError() == 0) return true;
        f.glBindFramebuffer(0x8D40, 0);
        b.leaveRoom();
        // (it would fail for every frame)
        b.rooms = null;
        return false;
    }

    fn scene(b: *Backend, l: *const canvas.List, cmd: *const Cmd, v_: Vertex) Error!void {
        const s = &l.scenes[cmd.first];
        const w: i32 = @intFromFloat(cmd.box.w);
        const h: i32 = @intFromFloat(cmd.box.h);
        b.flush();
        b.bound = 0;
        if (!b.enterRoom(w, h)) return b.softScene(l, cmd, s, v_);
        const rooms = b.rooms.?;
        const f = &b.f;
        gl.glViewport(0, 0, w, h);
        gl.glClearColor(s.ground[0], s.ground[1], s.ground[2], 1);
        gl.glDisable(gl.BLEND);
        gl.glEnable(gl.DEPTH_TEST);
        glDepthFunc(0x0201);
        glDepthMask(1);
        gl.glClear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
        f.glUseProgram(b.lamp);
        for (0..ATTRIBUTES.len) |i| f.glDisableVertexAttribArray(@intCast(i));
        for (0..SPOT_ATTRIBUTES.len) |i| {
            f.glEnableVertexAttribArray(@intCast(i));
            f.glVertexAttribPointer(@intCast(i), 4, 0x1406, 0, @sizeOf(Spot), @as([*]const u8, @ptrCast(&b.spots)) + i * 16);
        }
        const mine = l.beams[s.first..][0..s.count];
        for (mine) |*one| {
            var sides: [3]space.Face = undefined;
            for (sides[0..space.faces(s, one, &sides)]) |*side| {
                const out = b.fourSpots();
                for (out, side.p, side.c) |*o, p, c| o.* = .{ .p = p, .c = .{ c[0], c[1], c[2], 1 }, .at = .{ 0, 0, 0, 0 } };
            }
        }
        b.flushSpots();
        // The light is added, and hidden by what is in front of it.
        glDepthMask(0);
        gl.glEnable(gl.BLEND);
        for (mine) |*one| {
            const x = space.halo(s, one, cmd.box.w, cmd.box.h) orelse continue;
            const out = b.fourSpots();
            for (out, x.p, x.at) |*o, p, at| o.* = .{ .p = p, .c = .{ x.c[0], x.c[1], x.c[2], 0 }, .at = .{ at[0], at[1], x.long, x.reach } };
        }
        b.flushSpots();
        glDepthMask(1);
        gl.glDisable(gl.DEPTH_TEST);
        rooms.glBindFramebuffer(0x8CA9, b.room.one);
        rooms.glBlitFramebuffer(0, 0, w, h, 0, 0, w, h, gl.COLOR_BUFFER_BIT, 0x2600);
        rooms.glBindFramebuffer(0x8D40, 0);
        gl.glViewport(0, 0, @intCast(b.width), @intCast(b.height));
        b.forQuads();
        // (its first row is the lowest one)
        b.picture(cmd, b.room.texture, .{ 0, 1, 1, 0 }, v_, l);
    }

    fn picture(b: *Backend, cmd: *const Cmd, texture: u32, part: V4, v_: Vertex, l: *const canvas.List) void {
        var v = v_;
        v.pos[2] = @floatFromInt(@intFromEnum(canvas.Kind.image));
        v.axis = part;
        v.c1 = .{ cmd.box.w, cmd.box.h, 1, 0 };
        v.param[3] = 0;
        b.use(texture);
        b.quad(soft.area(b.width, b.height, l.clips[cmd.clip], cmd.box, 1), v);
        b.flush();
        b.bound = 0;
    }

    /// Drawn on the processor and shown as a picture.
    fn softScene(b: *Backend, l: *const canvas.List, cmd: *const Cmd, s: *const space.Scene, v: Vertex) Error!void {
        const w: u32 = @intFromFloat(cmd.box.w);
        const h: u32 = @intFromFloat(cmd.box.h);
        const need = @as(usize, w) * h * 4;
        if (b.fallback.len < need) if (b.more) |ask| {
            b.fallback = ask();
        };
        if (b.fallback.len < need) return error.NoShaders;
        const t = try soft.Target.init(b.fallback[0..need], w, h);
        t.clear(.{ 0, 0, 0, 1 });
        var alone = cmd.*;
        alone.box.x = 0;
        alone.box.y = 0;
        alone.radii = @splat(0);
        alone.alpha = 1;
        soft.scene(t, .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) }, &alone, s, l.beams);
        const name = newTexture();
        defer gl.glDeleteTextures(1, &name);
        gl.glPixelStorei(gl.UNPACK_ALIGNMENT, 1);
        gl.glTexImage2D(gl.TEXTURE_2D, 0, 0x8058, @intCast(w), @intCast(h), 0, gl.RGBA, gl.UNSIGNED_BYTE, t.pixels.ptr);
        b.picture(cmd, name, .{ 0, 0, 1, 1 }, v, l);
    }

    fn fourSpots(b: *Backend) *[4]Spot {
        if (b.n_spots == SIDES) b.flushSpots();
        b.n_spots += 1;
        return b.spots[(b.n_spots - 1) * 4 ..][0..4];
    }
    fn flushSpots(b: *Backend) void {
        if (b.n_spots == 0) return;
        glDrawArrays(gl.QUADS, 0, @intCast(b.n_spots * 4));
        b.draws += 1;
        b.quads += @intCast(b.n_spots);
        b.n_spots = 0;
    }

    // ── Textures ────────────────────────────────────────────────────────────

    fn newTexture() u32 {
        var name: u32 = 0;
        gl.glGenTextures(1, &name);
        gl.glBindTexture(gl.TEXTURE_2D, name);
        // (the shader mixes texels itself, so that both back ends agree)
        gl.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, 0x2600);
        gl.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, 0x2600);
        gl.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.glTexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        return name;
    }

    /// Bring the atlas's pages up to date, in bands of rows.
    fn uploadAtlas(b: *Backend, atlas: *const canvas.Atlas) Error!void {
        gl.glPixelStorei(gl.UNPACK_ALIGNMENT, 1);
        for (&b.pages, 0..) |*p, i| {
            const color = i >= canvas.MASK_PAGES;
            const page = if (color) &atlas.color_pages[i - canvas.MASK_PAGES] else &atlas.mask_pages[i];
            const px: [*]const u8 = if (color) &atlas.color[i - canvas.MASK_PAGES] else &atlas.mask[i];
            const size: usize = if (color) 4 else 1;
            const format: u32 = if (color) gl.RGBA else gl.ALPHA;
            var newest = p.seen;
            for (page.band_version, 0..) |v, band| {
                if (v <= p.seen) continue;
                newest = @max(newest, v);
                if (p.name == 0) {
                    p.name = newTexture();
                    gl.glTexImage2D(gl.TEXTURE_2D, 0, if (color) 0x8058 else 0x803C, canvas.PAGE, canvas.PAGE, 0, format, gl.UNSIGNED_BYTE, null);
                }
                gl.glBindTexture(gl.TEXTURE_2D, p.name);
                const y = band * canvas.BAND;
                glTexSubImage2D(gl.TEXTURE_2D, 0, 0, @intCast(y), canvas.PAGE, canvas.BAND, format, gl.UNSIGNED_BYTE, px + y * canvas.PAGE * size);
            }
            p.seen = newest;
        }
    }

    fn imageTexture(b: *Backend, images: *const canvas.Images, id: canvas.ImageId) Error!u32 {
        const im = try images.get(id);
        const t = &b.textures[try images.slotOf(id)];
        if (t.name != 0 and t.gen == im.gen and t.version == im.version) return t.name;
        // (quads waiting to be drawn may use the texture being replaced)
        b.flush();
        b.bound = 0;
        if (im.w > b.max_texture or im.h > b.max_texture) return error.ImageTooLarge;
        if (t.name == 0) t.name = newTexture() else gl.glBindTexture(gl.TEXTURE_2D, t.name);
        gl.glPixelStorei(gl.UNPACK_ALIGNMENT, 1);
        if (t.w == im.w and t.h == im.h) {
            glTexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, @intCast(im.w), @intCast(im.h), gl.RGBA, gl.UNSIGNED_BYTE, im.pixels.ptr);
        } else gl.glTexImage2D(gl.TEXTURE_2D, 0, 0x8058, @intCast(im.w), @intCast(im.h), 0, gl.RGBA, gl.UNSIGNED_BYTE, im.pixels.ptr);
        t.* = .{ .name = t.name, .w = im.w, .h = im.h, .gen = im.gen, .version = im.version };
        return t.name;
    }

    // ── Quads ───────────────────────────────────────────────────────────────

    fn command(b: *Backend, l: *const canvas.List, images: *const canvas.Images, atlas: *const canvas.Atlas, cmd: *const Cmd) Error!void {
        const clip = l.clips[cmd.clip];
        var v = Vertex{
            .pos = .{ 0, 0, @floatFromInt(@intFromEnum(cmd.kind)), cmd.alpha },
            .box = .{ cmd.box.x, cmd.box.y, cmd.box.w, cmd.box.h },
            .radii = cmd.radii,
            .c0 = soft.premul(cmd.c0),
            .c1 = soft.premul(cmd.c1),
            .axis = cmd.axis,
            .round = .{ clip.round.x, clip.round.y, clip.round.w, clip.round.h },
            .param = .{ cmd.width, cmd.soft, clip.radius, @floatFromInt(@intFromBool(cmd.gradient)) },
        };
        switch (cmd.kind) {
            .glyphs => for (l.glyphs[cmd.first..][0..cmd.count]) |g| {
                if (!atlas.alive(g.color, g.page, g.gen)) return error.StaleGlyphs;
                b.use(b.pages[if (g.color) canvas.MASK_PAGES + @as(usize, g.page) else g.page].name);
                v.axis = .{ @floatFromInt(@as(i32, g.u) - g.x), @floatFromInt(@as(i32, g.v) - g.y), canvas.PAGE, 0 };
                v.param[3] = @floatFromInt(@intFromBool(g.color));
                b.quad(.{ .x0 = @max(clip.x0, g.x), .y0 = @max(clip.y0, g.y), .x1 = @min(clip.x1, g.x + g.w), .y1 = @min(clip.y1, g.y + g.h) }, v);
            },
            .polyline => {
                const pts = l.points[cmd.first..][0..cmd.count];
                for (0..pts.len - 1) |i| {
                    const p = pts[i];
                    const q = pts[i + 1];
                    const before = if (i > 0) pts[i - 1] else p;
                    const after = if (i + 2 < pts.len) pts[i + 2] else q;
                    v.axis = .{ p.x, p.y, q.x, q.y };
                    v.box = .{ before.x, before.y, after.x, after.y };
                    v.radii = .{ @floatFromInt(@intFromBool(i > 0)), @floatFromInt(@intFromBool(i + 2 < pts.len)), 0, 0 };
                    const r = Rect{ .x = @min(p.x, q.x), .y = @min(p.y, q.y), .w = @abs(p.x - q.x), .h = @abs(p.y - q.y) };
                    b.quad(soft.area(b.width, b.height, clip, r, cmd.width / 2 + 1), v);
                }
            },
            .triangle => {
                const p = l.points[cmd.first..][0..3];
                v.axis = .{ p[0].x, p[0].y, p[1].x, p[1].y };
                v.box = .{ p[2].x, p[2].y, 0, 0 };
                b.quad(soft.area(b.width, b.height, clip, cmd.box, 1), v);
            },
            .image => {
                const im = try images.get(cmd.image);
                b.use(try b.imageTexture(images, cmd.image));
                v.c1 = .{ @floatFromInt(im.w), @floatFromInt(im.h), @floatFromInt(@intFromBool(im.premultiplied)), 0 };
                b.quad(soft.area(b.width, b.height, clip, cmd.box, 1), v);
            },
            .scene => try b.scene(l, cmd, v),
            .shadow, .glow => b.quad(soft.area(b.width, b.height, clip, cmd.box, cmd.soft + 1), v),
            else => b.quad(soft.area(b.width, b.height, clip, cmd.box, 1), v),
        }
    }

    fn use(b: *Backend, texture: u32) void {
        if (b.bound == texture) return;
        // (quads before the first texture do not look at it)
        if (b.bound != 0) b.flush();
        gl.glBindTexture(gl.TEXTURE_2D, texture);
        b.bound = texture;
    }

    fn quad(b: *Backend, a: soft.Area, v: Vertex) void {
        if (a.x1 <= a.x0 or a.y1 <= a.y0) return;
        if (b.n == QUADS) b.flush();
        const xs = [2]f32{ @floatFromInt(a.x0), @floatFromInt(a.x1) };
        const ys = [2]f32{ @floatFromInt(a.y0), @floatFromInt(a.y1) };
        const out = b.vertices[b.n * 4 ..][0..4];
        for (out, 0..) |*o, i| {
            o.* = v;
            o.pos[0] = xs[if (i == 1 or i == 2) 1 else 0];
            o.pos[1] = ys[if (i >= 2) 1 else 0];
        }
        b.n += 1;
    }

    fn flush(b: *Backend) void {
        if (b.n == 0) return;
        glDrawArrays(gl.QUADS, 0, @intCast(b.n * 4));
        b.draws += 1;
        b.quads += @intCast(b.n);
        b.n = 0;
    }
};

// ── The shader ──────────────────────────────────────────────────────────────

const head130v =
    \\#version 130
    \\#define IN in
    \\#define PASS flat out
    \\#define MOVE out
    \\
;
const head130f =
    \\#version 130
    \\#define PASS flat in
    \\#define MOVE in
    \\#define SAMPLE texture
    \\#define OUT color
    \\out vec4 color;
    \\
;
const head120v =
    \\#version 120
    \\#define IN attribute
    \\#define PASS varying
    \\#define MOVE varying
    \\
;
const head120f =
    \\#version 120
    \\#define PASS varying
    \\#define MOVE varying
    \\#define SAMPLE texture2D
    \\#define OUT gl_FragColor
    \\
;

const vertex_body =
    \\IN vec4 a_pos, a_box, a_radii, a_c0, a_c1, a_axis, a_round, a_param;
    \\PASS vec4 v_kind, v_box, v_radii, v_c0, v_c1, v_axis, v_round, v_param;
    \\uniform vec2 u_size;
    \\void main() {
    \\  v_kind = a_pos; v_box = a_box; v_radii = a_radii; v_c0 = a_c0; v_c1 = a_c1;
    \\  v_axis = a_axis; v_round = a_round; v_param = a_param;
    \\  gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, 1.0 - a_pos.y / u_size.y * 2.0, 0.0, 1.0);
    \\}
    \\
;

const fragment_body =
    \\PASS vec4 v_kind, v_box, v_radii, v_c0, v_c1, v_axis, v_round, v_param;
    \\uniform vec2 u_size;
    \\uniform sampler2D u_tex;
    \\float s(float v) { float t = clamp(v, 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
    \\float dist(vec2 p, vec4 b, vec4 r4) {
    \\  vec2 h = b.zw * 0.5;
    \\  vec2 q = p - (b.xy + h);
    \\  float r = q.y < 0.0 ? (q.x < 0.0 ? r4.x : r4.y) : (q.x < 0.0 ? r4.w : r4.z);
    \\  q = abs(q) - h + r;
    \\  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\float cover(vec2 p, vec4 b, vec4 r4) {
    \\  vec2 o = clamp(min(p + 0.5, b.xy + b.zw) - max(p - 0.5, b.xy), 0.0, 1.0);
    \\  float plain = o.x * o.y;
    \\  if (r4.x + r4.y + r4.z + r4.w <= 0.0) return plain;
    \\  return min(plain, clamp(0.5 - dist(p, b, r4), 0.0, 1.0));
    \\}
    \\float seg(vec2 p, vec2 a, vec2 b) {
    \\  vec2 d = b - a;
    \\  float k = clamp(dot(p - a, d) / max(dot(d, d), 1e-6), 0.0, 1.0);
    \\  return length(p - (a + d * k));
    \\}
    \\float edge(vec2 p, vec2 a, vec2 b, float turn) {
    \\  vec2 d = b - a;
    \\  float side = turn * (d.x * (p.y - a.y) - d.y * (p.x - a.x)) / max(length(d), 1e-3);
    \\  return clamp(side + 0.5, 0.0, 1.0);
    \\}
    \\vec4 texel(vec2 at) {
    \\  vec2 size = v_c1.xy;
    \\  vec4 t = SAMPLE(u_tex, (clamp(at, vec2(0.0), size - 1.0) + 0.5) / size);
    \\  return v_c1.z > 0.5 ? t : vec4(t.rgb * t.a, t.a);
    \\}
    \\void main() {
    \\  vec2 p = vec2(gl_FragCoord.x, u_size.y - gl_FragCoord.y);
    \\  int kind = int(v_kind.z + 0.5);
    \\  vec4 c = v_c0;
    \\  float cov = 0.0;
    \\  float noise = (mod(floor(p.x) * 49.0 + floor(p.y) * 37.0, 64.0) - 31.5) / (64.0 * 255.0);
    \\  if (kind == 8) {
    \\    vec4 t = SAMPLE(u_tex, (floor(p) + v_axis.xy + 0.5) / v_axis.z);
    \\    c = v_param.w > 0.5 ? t * v_c0.a : v_c0 * t.a;
    \\    cov = 1.0; noise = 0.0;
    \\  } else if (kind == 0) {
    \\    cov = cover(p, v_box, v_radii);
    \\    if (v_param.w > 0.5) {
    \\      vec2 d = v_axis.zw - v_axis.xy;
    \\      c = mix(v_c0, v_c1, clamp(dot(p - v_axis.xy, d) / max(dot(d, d), 1e-6), 0.0, 1.0));
    \\    } else noise = 0.0;
    \\  } else if (kind == 1) {
    \\    float w = v_param.x;
    \\    vec4 inner = vec4(v_box.xy + w, v_box.zw - 2.0 * w);
    \\    cov = cover(p, v_box, v_radii);
    \\    if (inner.z > 0.0 && inner.w > 0.0) cov -= cover(p, inner, max(v_radii - w, 0.0));
    \\    noise = 0.0;
    \\  } else if (kind == 2) {
    \\    vec4 caster = vec4(v_axis.xy, v_axis.zw - v_axis.xy);
    \\    cov = s(0.5 - dist(p, v_box, v_radii) / (2.0 * v_param.y)) * (1.0 - cover(p, caster, vec4(v_param.x)));
    \\  } else if (kind == 3) {
    \\    float d = dist(p, v_box, v_radii);
    \\    float k = clamp(1.0 - d / v_param.y, 0.0, 1.0);
    \\    cov = k * k * clamp(d + 0.5, 0.0, 1.0);
    \\  } else if (kind == 4) {
    \\    vec2 h = max(v_box.zw * 0.5, 1e-3);
    \\    float len = length((p - (v_box.xy + h)) / h);
    \\    cov = clamp((1.0 - len) * min(h.x, h.y) + 0.5, 0.0, 1.0);
    \\    c = mix(v_c0, v_c1, s(len));
    \\  } else if (kind == 5) {
    \\    float d = seg(p, v_axis.xy, v_axis.zw);
    \\    cov = clamp(v_param.x * 0.5 + 0.5 - d, 0.0, 1.0);
    \\    if (v_radii.x > 0.5 && seg(p, v_box.xy, v_axis.xy) <= d) cov = 0.0;
    \\    if (v_radii.y > 0.5 && seg(p, v_axis.zw, v_box.zw) < d) cov = 0.0;
    \\    noise = 0.0;
    \\  } else if (kind == 6) {
    \\    vec2 a = v_axis.xy, b = v_axis.zw, q = v_box.xy;
    \\    float turn = (b.x - a.x) * (q.y - a.y) - (b.y - a.y) * (q.x - a.x) < 0.0 ? -1.0 : 1.0;
    \\    cov = min(edge(p, a, b, turn), min(edge(p, b, q, turn), edge(p, q, a, turn)));
    \\    noise = 0.0;
    \\  } else {
    \\    cov = cover(p, v_box, v_radii);
    \\    vec2 k = clamp((p - v_box.xy) / max(v_box.zw, 1e-3), 0.0, 1.0);
    \\    vec2 at = mix(v_axis.xy, v_axis.zw, k) * v_c1.xy - 0.5;
    \\    vec2 f = fract(at);
    \\    at = floor(at);
    \\    c = v_c0 * mix(mix(texel(at), texel(at + vec2(1.0, 0.0)), f.x),
    \\                   mix(texel(at + vec2(0.0, 1.0)), texel(at + vec2(1.0, 1.0)), f.x), f.y);
    \\    noise = 0.0;
    \\  }
    \\  if (v_param.z > 0.0) cov *= cover(p, v_round, vec4(v_param.z));
    \\  cov = max(cov, 0.0) * v_kind.w;
    \\  if (cov <= 0.0) discard;
    \\  c *= cov;
    \\  OUT = vec4(c.rgb + noise * min(c.rgb * 510.0, 1.0), c.a);
    \\}
    \\
;

const spot_vertex =
    \\IN vec4 a_p, a_c, a_at;
    \\MOVE vec4 v_c, v_at;
    \\void main() { v_c = a_c; v_at = a_at; gl_Position = a_p; }
    \\
;
const spot_fragment =
    \\MOVE vec4 v_c, v_at;
    \\void main() {
    \\  vec4 c = v_c;
    \\  if (v_at.w > 0.0) {
    \\    float k = clamp(1.0 - length(vec2(max(max(-v_at.x, v_at.x - v_at.z), 0.0), v_at.y)) / v_at.w, 0.0, 1.0);
    \\    c = vec4(v_c.rgb * (k * k), 0.0);
    \\  }
    \\  OUT = c;
    \\}
    \\
;

// ── OpenGL beyond gl.sig ────────────────────────────────────────────────────

const on_mac = @import("builtin").os.tag == .macos;
const from = if (on_mac) gl.macos else linked;
const glGetError = from.glGetError;
const glGetIntegerv = from.glGetIntegerv;
const glTexSubImage2D = from.glTexSubImage2D;
const glDrawArrays = from.glDrawArrays;
const glDepthFunc = from.glDepthFunc;
const glDepthMask = from.glDepthMask;
const glDrawPixels = from.glDrawPixels;
const glRasterPos2f = from.glRasterPos2f;
const glPixelZoom = from.glPixelZoom;
const linked = struct {
    extern "opengl32" fn glGetError() callconv(.c) u32;
    extern "opengl32" fn glGetIntegerv(u32, *i32) callconv(.c) void;
    extern "opengl32" fn glTexSubImage2D(u32, i32, i32, i32, i32, i32, u32, u32, ?*const anyopaque) callconv(.c) void;
    extern "opengl32" fn glDrawArrays(u32, i32, i32) callconv(.c) void;
    extern "opengl32" fn glDepthFunc(u32) callconv(.c) void;
    extern "opengl32" fn glDepthMask(u8) callconv(.c) void;
    extern "opengl32" fn glDrawPixels(i32, i32, u32, u32, ?*const anyopaque) callconv(.c) void;
    extern "opengl32" fn glRasterPos2f(f32, f32) callconv(.c) void;
    extern "opengl32" fn glPixelZoom(f32, f32) callconv(.c) void;
};
extern "opengl32" fn wglGetProcAddress([*:0]const u8) callconv(.c) ?*const anyopaque;

/// OpenGL 2 functions, found by name; null when one is missing.
const Functions = struct {
    glActiveTexture: *const fn (u32) callconv(.c) void,
    glCreateShader: *const fn (u32) callconv(.c) u32,
    glShaderSource: *const fn (u32, i32, [*]const [*]const u8, [*]const i32) callconv(.c) void,
    glCompileShader: *const fn (u32) callconv(.c) void,
    glGetShaderiv: *const fn (u32, u32, *i32) callconv(.c) void,
    glGetShaderInfoLog: *const fn (u32, i32, *i32, [*]u8) callconv(.c) void,
    glDeleteShader: *const fn (u32) callconv(.c) void,
    glCreateProgram: *const fn () callconv(.c) u32,
    glAttachShader: *const fn (u32, u32) callconv(.c) void,
    glBindAttribLocation: *const fn (u32, u32, [*:0]const u8) callconv(.c) void,
    glLinkProgram: *const fn (u32) callconv(.c) void,
    glGetProgramiv: *const fn (u32, u32, *i32) callconv(.c) void,
    glGetProgramInfoLog: *const fn (u32, i32, *i32, [*]u8) callconv(.c) void,
    glDeleteProgram: *const fn (u32) callconv(.c) void,
    glUseProgram: *const fn (u32) callconv(.c) void,
    glGetUniformLocation: *const fn (u32, [*:0]const u8) callconv(.c) i32,
    glUniform1i: *const fn (i32, i32) callconv(.c) void,
    glUniform2f: *const fn (i32, f32, f32) callconv(.c) void,
    glBindBuffer: *const fn (u32, u32) callconv(.c) void,
    glEnableVertexAttribArray: *const fn (u32) callconv(.c) void,
    glDisableVertexAttribArray: *const fn (u32) callconv(.c) void,
    glVertexAttribPointer: *const fn (u32, i32, u32, u8, i32, ?*const anyopaque) callconv(.c) void,
};

/// OpenGL 3: drawing into a picture.
const Rooms = struct {
    glGenFramebuffers: *const fn (i32, *u32) callconv(.c) void,
    glDeleteFramebuffers: *const fn (i32, *const u32) callconv(.c) void,
    glBindFramebuffer: *const fn (u32, u32) callconv(.c) void,
    glCheckFramebufferStatus: *const fn (u32) callconv(.c) u32,
    glFramebufferTexture2D: *const fn (u32, u32, u32, u32, i32) callconv(.c) void,
    glFramebufferRenderbuffer: *const fn (u32, u32, u32, u32) callconv(.c) void,
    glGenRenderbuffers: *const fn (i32, *u32) callconv(.c) void,
    glDeleteRenderbuffers: *const fn (i32, *const u32) callconv(.c) void,
    glBindRenderbuffer: *const fn (u32, u32) callconv(.c) void,
    glRenderbufferStorageMultisample: *const fn (u32, i32, u32, i32, i32) callconv(.c) void,
    glBlitFramebuffer: *const fn (i32, i32, i32, i32, i32, i32, i32, i32, u32, u32) callconv(.c) void,
};

fn found(comptime Set: type) ?Set {
    var f: Set = undefined;
    inline for (@typeInfo(Set).@"struct".field_names) |name| {
        const p = (if (on_mac) gl.macos.find(*const anyopaque, name) else wglGetProcAddress(name)) orelse return null;
        // (some drivers answer with small numbers instead of null)
        if (@intFromPtr(p) <= 3 or @intFromPtr(p) == std.math.maxInt(usize)) return null;
        @field(f, name) = @ptrCast(@alignCast(p));
    }
    return f;
}

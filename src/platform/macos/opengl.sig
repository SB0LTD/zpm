//! macOS' OpenGL (2.1, as long as no newer profile is asked for), each
//! function looked up when it is first called: nothing is linked.

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;

/// Any function by name; null when this macOS has none.
pub fn find(comptime F: type, comptime name: [:0]const u8) ?F {
    const S = struct {
        // (named here, or all names would share one place)
        const of = name;
        var at: usize = 0;
    };
    if (S.at == 0) {
        const lib = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", 1) orelse return null;
        S.at = @intFromPtr(dlsym(lib, name) orelse return null);
    }
    return @ptrFromInt(S.at);
}
fn at(comptime name: [:0]const u8, comptime F: type) F {
    return find(F, name) orelse @panic("macOS' OpenGL has no " ++ name);
}

pub fn glClearColor(a0: f32, a1: f32, a2: f32, a3: f32) void {
    return at("glClearColor", *const fn (f32, f32, f32, f32) callconv(.c) void)(a0, a1, a2, a3);
}
pub fn glClear(a0: u32) void {
    return at("glClear", *const fn (u32) callconv(.c) void)(a0);
}
pub fn glViewport(a0: i32, a1: i32, a2: i32, a3: i32) void {
    return at("glViewport", *const fn (i32, i32, i32, i32) callconv(.c) void)(a0, a1, a2, a3);
}
pub fn glBegin(a0: u32) void {
    return at("glBegin", *const fn (u32) callconv(.c) void)(a0);
}
pub fn glEnd() void {
    return at("glEnd", *const fn () callconv(.c) void)();
}
pub fn glVertex2f(a0: f32, a1: f32) void {
    return at("glVertex2f", *const fn (f32, f32) callconv(.c) void)(a0, a1);
}
pub fn glVertex3f(a0: f32, a1: f32, a2: f32) void {
    return at("glVertex3f", *const fn (f32, f32, f32) callconv(.c) void)(a0, a1, a2);
}
pub fn glFrustum(a0: f64, a1: f64, a2: f64, a3: f64, a4: f64, a5: f64) void {
    return at("glFrustum", *const fn (f64, f64, f64, f64, f64, f64) callconv(.c) void)(a0, a1, a2, a3, a4, a5);
}
pub fn glRotatef(a0: f32, a1: f32, a2: f32, a3: f32) void {
    return at("glRotatef", *const fn (f32, f32, f32, f32) callconv(.c) void)(a0, a1, a2, a3);
}
pub fn glTranslatef(a0: f32, a1: f32, a2: f32) void {
    return at("glTranslatef", *const fn (f32, f32, f32) callconv(.c) void)(a0, a1, a2);
}
pub fn glColor4f(a0: f32, a1: f32, a2: f32, a3: f32) void {
    return at("glColor4f", *const fn (f32, f32, f32, f32) callconv(.c) void)(a0, a1, a2, a3);
}
pub fn glColor3f(a0: f32, a1: f32, a2: f32) void {
    return at("glColor3f", *const fn (f32, f32, f32) callconv(.c) void)(a0, a1, a2);
}
pub fn glEnable(a0: u32) void {
    return at("glEnable", *const fn (u32) callconv(.c) void)(a0);
}
pub fn glBlendFunc(a0: u32, a1: u32) void {
    return at("glBlendFunc", *const fn (u32, u32) callconv(.c) void)(a0, a1);
}
pub fn glLineWidth(a0: f32) void {
    return at("glLineWidth", *const fn (f32) callconv(.c) void)(a0);
}
pub fn glMatrixMode(a0: u32) void {
    return at("glMatrixMode", *const fn (u32) callconv(.c) void)(a0);
}
pub fn glLoadIdentity() void {
    return at("glLoadIdentity", *const fn () callconv(.c) void)();
}
pub fn glOrtho(a0: f64, a1: f64, a2: f64, a3: f64, a4: f64, a5: f64) void {
    return at("glOrtho", *const fn (f64, f64, f64, f64, f64, f64) callconv(.c) void)(a0, a1, a2, a3, a4, a5);
}
pub fn glGenTextures(a0: i32, a1: *u32) void {
    return at("glGenTextures", *const fn (i32, *u32) callconv(.c) void)(a0, a1);
}
pub fn glBindTexture(a0: u32, a1: u32) void {
    return at("glBindTexture", *const fn (u32, u32) callconv(.c) void)(a0, a1);
}
pub fn glTexImage2D(a0: u32, a1: i32, a2: i32, a3: i32, a4: i32, a5: i32, a6: u32, a7: u32, a8: ?*const anyopaque) void {
    return at("glTexImage2D", *const fn (u32, i32, i32, i32, i32, i32, u32, u32, ?*const anyopaque) callconv(.c) void)(a0, a1, a2, a3, a4, a5, a6, a7, a8);
}
pub fn glTexParameteri(a0: u32, a1: u32, a2: i32) void {
    return at("glTexParameteri", *const fn (u32, u32, i32) callconv(.c) void)(a0, a1, a2);
}
pub fn glTexCoord2f(a0: f32, a1: f32) void {
    return at("glTexCoord2f", *const fn (f32, f32) callconv(.c) void)(a0, a1);
}
pub fn glDeleteTextures(a0: i32, a1: *const u32) void {
    return at("glDeleteTextures", *const fn (i32, *const u32) callconv(.c) void)(a0, a1);
}
pub fn glPixelStorei(a0: u32, a1: i32) void {
    return at("glPixelStorei", *const fn (u32, i32) callconv(.c) void)(a0, a1);
}
pub fn glDisable(a0: u32) void {
    return at("glDisable", *const fn (u32) callconv(.c) void)(a0);
}
pub fn glScissor(a0: i32, a1: i32, a2: i32, a3: i32) void {
    return at("glScissor", *const fn (i32, i32, i32, i32) callconv(.c) void)(a0, a1, a2, a3);
}
pub fn glReadPixels(a0: i32, a1: i32, a2: i32, a3: i32, a4: u32, a5: u32, a6: [*]u8) void {
    return at("glReadPixels", *const fn (i32, i32, i32, i32, u32, u32, [*]u8) callconv(.c) void)(a0, a1, a2, a3, a4, a5, a6);
}
pub fn glGetError() u32 {
    return at("glGetError", *const fn () callconv(.c) u32)();
}
pub fn glGetIntegerv(a0: u32, a1: *i32) void {
    return at("glGetIntegerv", *const fn (u32, *i32) callconv(.c) void)(a0, a1);
}
pub fn glTexSubImage2D(a0: u32, a1: i32, a2: i32, a3: i32, a4: i32, a5: i32, a6: u32, a7: u32, a8: ?*const anyopaque) void {
    return at("glTexSubImage2D", *const fn (u32, i32, i32, i32, i32, i32, u32, u32, ?*const anyopaque) callconv(.c) void)(a0, a1, a2, a3, a4, a5, a6, a7, a8);
}
pub fn glDrawArrays(a0: u32, a1: i32, a2: i32) void {
    return at("glDrawArrays", *const fn (u32, i32, i32) callconv(.c) void)(a0, a1, a2);
}
pub fn glDepthFunc(a0: u32) void {
    return at("glDepthFunc", *const fn (u32) callconv(.c) void)(a0);
}
pub fn glDepthMask(a0: u8) void {
    return at("glDepthMask", *const fn (u8) callconv(.c) void)(a0);
}
pub fn glDrawPixels(a0: i32, a1: i32, a2: u32, a3: u32, a4: ?*const anyopaque) void {
    return at("glDrawPixels", *const fn (i32, i32, u32, u32, ?*const anyopaque) callconv(.c) void)(a0, a1, a2, a3, a4);
}
pub fn glRasterPos2f(a0: f32, a1: f32) void {
    return at("glRasterPos2f", *const fn (f32, f32) callconv(.c) void)(a0, a1);
}
pub fn glPixelZoom(a0: f32, a1: f32) void {
    return at("glPixelZoom", *const fn (f32, f32) callconv(.c) void)(a0, a1);
}

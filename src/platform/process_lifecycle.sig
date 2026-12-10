//! Process lifecycle for hosted servers (Layer 1): shutdown requests from
//! POSIX signals, Windows console control events and the Windows Service
//! Control Manager, plus systemd readiness notification. No heap; every
//! handler only touches atomics, so it is async-signal-safe on POSIX.
//!
//! A server installs once, polls `requested()` from its event loops (a
//! bounded poll timeout is the wakeup: POSIX handlers do not restart poll,
//! and the loops' finite timeouts cover every other wait), shuts down
//! gracefully and exits. A second signal or console event while the first
//! is being handled ends the process at once with `Options.immediate_status`
//! (operators expect a second Ctrl-C to stop a wedged shutdown); a crash-safe
//! store recovers from that like from any other abrupt exit.
//!
//! Backends:
//! - Linux (raw syscalls, no libc) and macOS (libSystem): sigaction for
//!   SIGTERM and SIGINT with SA_RESTART, so file and futex system calls in
//!   progress are restarted rather than failed.
//! - Windows: SetConsoleCtrlHandler (Ctrl-C, Ctrl-Break, console close,
//!   logoff and system shutdown) and the Service Control Manager
//!   (`serviceRun`: StartServiceCtrlDispatcherW, RegisterServiceCtrlHandlerExW,
//!   SetServiceStatus; STOP, SHUTDOWN and PRESHUTDOWN request a shutdown).
//! - Native SB0: no signals or console events exist; `install` succeeds and
//!   `requested()` stays 0 (the kernel ends the process without a request).
//! - systemd `Type=notify`: `systemdNotify` sends one datagram to the
//!   NOTIFY_SOCKET path the caller read from its environment (Linux only).
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const darwin = std.c;
const os = builtin.os.tag;

pub const available = os == .windows or os == .linux or os == .macos;

pub const Error = error{ UnsupportedPlatform, AlreadyInstalled, InstallFailed, NotUnderServiceControlManager, ServiceDispatchFailed, InvalidName, NotifyFailed };

/// What asked for the shutdown (the first request; later ones only count).
pub const Event = enum(u8) {
    none = 0,
    /// SIGINT or Ctrl-C.
    interrupt,
    /// SIGTERM.
    terminate,
    /// Ctrl-Break (Windows).
    console_break,
    /// The console window was closed (Windows).
    console_close,
    /// The interactive user logged off (Windows, console processes only).
    logoff,
    /// The system is shutting down (Windows console event).
    system_shutdown,
    /// SERVICE_CONTROL_STOP.
    service_stop,
    /// SERVICE_CONTROL_SHUTDOWN or PRESHUTDOWN.
    service_shutdown,
    /// `request` by the application itself.
    application,
};

pub fn eventName(source: Event) []const u8 {
    return switch (source) {
        .none => "none",
        .interrupt => "SIGINT",
        .terminate => "SIGTERM",
        .console_break => "CTRL_BREAK_EVENT",
        .console_close => "CTRL_CLOSE_EVENT",
        .logoff => "CTRL_LOGOFF_EVENT",
        .system_shutdown => "CTRL_SHUTDOWN_EVENT",
        .service_stop => "SERVICE_CONTROL_STOP",
        .service_shutdown => "SERVICE_CONTROL_SHUTDOWN",
        .application => "application request",
    };
}

pub const Options = struct {
    /// Windows: console close, logoff and shutdown events request a
    /// shutdown. A service sets false: it outlives user logoffs and the
    /// Service Control Manager reports system shutdown itself.
    console_session_events: bool = true,
    /// Exit status of the immediate exit on a second request.
    immediate_status: u8 = 1,
    /// Written to standard error before that immediate exit (static bytes).
    immediate_notice: []const u8 = "",
};

var request_count: std.atomic.Value(u32) = .init(0);
var first_event: std.atomic.Value(u8) = .init(0);
var installed: bool = false;
var settings: Options = .{};

/// Install the handlers for this process (once).
pub fn install(options: Options) Error!void {
    if (installed) return error.AlreadyInstalled;
    settings = options;
    switch (os) {
        .linux, .macos => {
            var action: std.posix.Sigaction = .{
                .handler = .{ .handler = &posixHandler },
                .mask = std.posix.sigemptyset(),
                .flags = std.posix.SA.RESTART,
            };
            // Both are blocked while either handler runs.
            std.posix.sigaddset(&action.mask, .TERM);
            std.posix.sigaddset(&action.mask, .INT);
            std.posix.sigaction(.TERM, &action, null);
            std.posix.sigaction(.INT, &action, null);
        },
        .windows => {
            // A process started with CREATE_NEW_PROCESS_GROUP inherits
            // "ignore Ctrl-C"; take Ctrl-C back, then add the handler.
            _ = Win.SetConsoleCtrlHandler(null, 0);
            if (Win.SetConsoleCtrlHandler(&consoleHandler, 1) == 0) return error.InstallFailed;
        },
        // Native SB0 delivers no signals or console events: the kernel ends
        // the process (power-off, kill) without a request, which a
        // crash-safe store recovers from. There is nothing to install.
        .sb0 => {},
        else => return error.UnsupportedPlatform,
    }
    installed = true;
}

/// Shutdown requests so far (0: keep serving).
pub fn requests() u32 {
    return request_count.load(.acquire);
}

pub fn requested() bool {
    return requests() != 0;
}

/// The first request's source.
pub fn event() Event {
    return @enumFromInt(first_event.load(.acquire));
}

/// Ask for a graceful shutdown from inside the process (a service control,
/// an administrative command, a test). Never escalates to an immediate exit.
pub fn request(source: Event) void {
    _ = first_event.cmpxchgStrong(0, @intFromEnum(source), .acq_rel, .acquire);
    _ = request_count.fetchAdd(1, .acq_rel);
}

/// Restore the initial state (contracts that run several shutdowns).
pub fn resetForTesting() void {
    request_count.store(0, .release);
    first_event.store(0, .release);
}

/// A signal or console event: the first asks for a graceful shutdown, the
/// next ends the process now.
fn note(source: Event) void {
    if (first_event.cmpxchgStrong(0, @intFromEnum(source), .acq_rel, .acquire) == null) {
        _ = request_count.fetchAdd(1, .acq_rel);
        return;
    }
    _ = request_count.fetchAdd(1, .acq_rel);
    immediateExit();
}

fn immediateExit() noreturn {
    const notice = settings.immediate_notice;
    switch (os) {
        .linux => {
            if (notice.len != 0) _ = linux.write(2, notice.ptr, notice.len);
            linux.exit_group(settings.immediate_status);
        },
        .macos => {
            if (notice.len != 0) _ = darwin.write(2, notice.ptr, notice.len);
            darwin._exit(settings.immediate_status);
        },
        .windows => {
            if (notice.len != 0) writeStandardError(notice);
            // TerminateProcess, not ExitProcess: the loader lock and other
            // threads' state are not ours to run DLL detach under.
            _ = Win.TerminateProcess(@ptrFromInt(std.math.maxInt(usize)), settings.immediate_status);
            while (true) Win.Sleep(1000);
        },
        else => unreachable,
    }
}

fn posixHandler(signal: std.posix.SIG) callconv(.c) void {
    note(if (signal == .INT) .interrupt else .terminate);
}

const Win = struct {
    const HANDLE = *anyopaque;
    const HandlerRoutine = *const fn (u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(?HandlerRoutine, c_int) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateProcess(HANDLE, u32) callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
    extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetStdHandle(u32, HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(HANDLE, [*]const u8, u32, ?*u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

    const ServiceMain = *const fn (u32, ?[*]?[*:0]u16) callconv(.winapi) void;
    const TableEntry = extern struct { name: ?[*:0]const u16, main: ?ServiceMain };
    const HandlerEx = *const fn (u32, u32, ?*anyopaque, ?*anyopaque) callconv(.winapi) u32;
    const Status = extern struct {
        service_type: u32,
        current_state: u32,
        controls_accepted: u32,
        win32_exit_code: u32,
        service_specific_exit_code: u32,
        check_point: u32,
        wait_hint: u32,
    };
    extern "advapi32" fn StartServiceCtrlDispatcherW([*]const TableEntry) callconv(.winapi) c_int;
    extern "advapi32" fn RegisterServiceCtrlHandlerExW([*:0]const u16, HandlerEx, ?*anyopaque) callconv(.winapi) ?HANDLE;
    extern "advapi32" fn SetServiceStatus(HANDLE, *const Status) callconv(.winapi) c_int;
};

fn writeStandardError(bytes: []const u8) void {
    const handle = Win.GetStdHandle(@bitCast(@as(i32, -12))) orelse return;
    if (@intFromPtr(handle) == std.math.maxInt(usize)) return;
    _ = Win.WriteFile(handle, bytes.ptr, @intCast(bytes.len), null, null);
}

fn consoleHandler(control: u32) callconv(.winapi) c_int {
    switch (control) {
        0 => note(.interrupt), // CTRL_C_EVENT
        1 => note(.console_break), // CTRL_BREAK_EVENT
        2, 5, 6 => { // CTRL_CLOSE_EVENT, CTRL_LOGOFF_EVENT, CTRL_SHUTDOWN_EVENT
            // A service ignores these (handled: no default termination).
            if (!settings.console_session_events) return 1;
            note(if (control == 2) .console_close else if (control == 5) .logoff else .system_shutdown);
            // Returning lets Windows end the process: hold this thread while
            // the graceful shutdown finishes and exits the process itself.
            // Windows ends it anyway after its own timeout (about 5 s).
            Win.Sleep(30000);
            return 1;
        },
        else => return 0,
    }
    return 1;
}

/// This process's identifier (pid files, diagnostics).
pub fn processId() u64 {
    return switch (os) {
        .windows => Win.GetCurrentProcessId(),
        .linux => @intCast(linux.getpid()),
        .macos => @intCast(darwin.getpid()),
        else => 0,
    };
}

// ── Windows Service Control Manager ─────────────────────────────────────────

/// The service body: runs the server, returns its exit status. It must call
/// `serviceReady` once it accepts work and poll `requested()` like a console
/// server does.
pub const ServiceBody = *const fn () u8;

const service_win32_own_process: u32 = 0x10;
const state_stopped: u32 = 1;
const state_start_pending: u32 = 2;
const state_stop_pending: u32 = 3;
const state_running: u32 = 4;
const accept_stop: u32 = 0x1;
const accept_shutdown: u32 = 0x4;

var service_body: ?ServiceBody = null;
var service_status_handle: ?*anyopaque = null;
var service_state: std.atomic.Value(u32) = .init(0);
var service_check_point: std.atomic.Value(u32) = .init(0);
var service_exit: u8 = 0;
var service_name_wide: [257]u16 = undefined;

/// Run `body` as the Windows service this process was started as (blocks
/// until it stops). Returns the body's status. Outside the Service Control
/// Manager: error.NotUnderServiceControlManager (so a CLI can explain).
/// `name` is ASCII; an own-process service may be installed under any name.
pub fn serviceRun(name: []const u8, body: ServiceBody) Error!u8 {
    if (os != .windows) return error.UnsupportedPlatform;
    if (name.len == 0 or name.len >= service_name_wide.len) return error.InvalidName;
    for (name, 0..) |c, i| {
        if (c == 0 or c > 0x7f) return error.InvalidName;
        service_name_wide[i] = c;
    }
    service_name_wide[name.len] = 0;
    service_body = body;
    const table = [_]Win.TableEntry{
        .{ .name = @ptrCast(&service_name_wide), .main = &serviceMain },
        .{ .name = null, .main = null },
    };
    if (Win.StartServiceCtrlDispatcherW(&table) == 0) {
        // ERROR_FAILED_SERVICE_CONTROLLER_CONNECT.
        if (Win.GetLastError() == 1063) return error.NotUnderServiceControlManager;
        return error.ServiceDispatchFailed;
    }
    return service_exit;
}

fn reportService(state: u32, wait_hint_ms: u32) void {
    if (os != .windows) return;
    const handle = service_status_handle orelse return;
    service_state.store(state, .release);
    const pending = state == state_start_pending or state == state_stop_pending;
    const status: Win.Status = .{
        .service_type = service_win32_own_process,
        .current_state = state,
        .controls_accepted = if (state == state_running) accept_stop | accept_shutdown else 0,
        // ERROR_SERVICE_SPECIFIC_ERROR carries the body's status.
        .win32_exit_code = if (state == state_stopped and service_exit != 0) 1066 else 0,
        .service_specific_exit_code = if (state == state_stopped) service_exit else 0,
        .check_point = if (pending) service_check_point.fetchAdd(1, .acq_rel) + 1 else 0,
        .wait_hint = if (pending) wait_hint_ms else 0,
    };
    _ = Win.SetServiceStatus(handle, &status);
}

/// The service accepts work (SERVICE_RUNNING). No-op outside a service.
pub fn serviceReady() void {
    if (os != .windows) return;
    if (service_status_handle == null) return;
    if (service_state.load(.acquire) == state_start_pending) reportService(state_running, 0);
}

/// The service is stopping (SERVICE_STOP_PENDING, extends the wait hint).
pub fn serviceStopping(wait_hint_ms: u32) void {
    if (os != .windows) return;
    if (service_status_handle == null) return;
    reportService(state_stop_pending, wait_hint_ms);
}

fn serviceMain(_: u32, _: ?[*]?[*:0]u16) callconv(.winapi) void {
    service_status_handle = Win.RegisterServiceCtrlHandlerExW(@ptrCast(&service_name_wide), &serviceControl, null);
    if (service_status_handle == null) {
        service_exit = 1;
        return;
    }
    reportService(state_start_pending, 60000);
    service_exit = service_body.?();
    reportService(state_stopped, 0);
}

fn serviceControl(control: u32, _: u32, _: ?*anyopaque, _: ?*anyopaque) callconv(.winapi) u32 {
    switch (control) {
        1, 5, 0xf => { // STOP, SHUTDOWN, PRESHUTDOWN
            reportService(state_stop_pending, 30000);
            request(if (control == 1) .service_stop else .service_shutdown);
            return 0;
        },
        4 => { // INTERROGATE
            reportService(service_state.load(.acquire), 30000);
            return 0;
        },
        else => return 120, // ERROR_CALL_NOT_IMPLEMENTED
    }
}

/// A service has no console: point standard output and error at `path`
/// (UTF-8, appended, readable by others while open), or at NUL when null,
/// so writes to them succeed. Windows only; elsewhere a no-op.
pub fn redirectStandardStreams(path: ?[]const u8) Error!void {
    if (os != .windows) return;
    var wide: [1024]u16 = undefined;
    const target: []const u8 = path orelse "NUL";
    const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], target) catch return error.InvalidName;
    wide[len] = 0;
    // FILE_APPEND_DATA | SYNCHRONIZE, FILE_SHARE_READ | FILE_SHARE_WRITE,
    // OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL.
    const handle = Win.CreateFileW(@ptrCast(&wide), 0x00000004 | 0x00100000, 3, null, 4, 0x80, null);
    if (@intFromPtr(handle) == std.math.maxInt(usize)) return error.InstallFailed;
    if (Win.SetStdHandle(@bitCast(@as(i32, -11)), handle) == 0 or Win.SetStdHandle(@bitCast(@as(i32, -12)), handle) == 0) {
        _ = Win.CloseHandle(handle);
        return error.InstallFailed;
    }
}

// ── systemd ─────────────────────────────────────────────────────────────────

/// Send `state` (e.g. "READY=1", "STOPPING=1") to the systemd notification
/// socket at `socket_path` (the NOTIFY_SOCKET value; a leading '@' names an
/// abstract socket). Linux only; error.UnsupportedPlatform elsewhere.
pub fn systemdNotify(socket_path: []const u8, state: []const u8) Error!void {
    if (os != .linux) return error.UnsupportedPlatform;
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (socket_path.len == 0 or socket_path.len >= address.path.len) return error.NotifyFailed;
    if (socket_path[0] != '/' and socket_path[0] != '@') return error.NotifyFailed;
    @memcpy(address.path[0..socket_path.len], socket_path);
    if (socket_path[0] == '@') address.path[0] = 0;
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.NotifyFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const length: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + socket_path.len);
    const sent = linux.sendto(fd, state.ptr, state.len, linux.MSG.NOSIGNAL, @ptrCast(&address), length);
    if (linux.errno(sent) != .SUCCESS or sent != state.len) return error.NotifyFailed;
}

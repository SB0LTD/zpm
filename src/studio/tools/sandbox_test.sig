//! The sandbox against the probe and against real interpreters. Needs the
//! probe program: STUDIO_PROBE names it.
const std = @import("std");
const services = @import("studio_services");
const sandbox = @import("sandbox.sig");
const probe = @import("sandbox_probe.sig");
const support = @import("test_support.sig");
const sys = services.sys;
const testing = std.testing;
const mac = @import("builtin").os.tag == .macos;

var box: sandbox.Sandbox = .{};
var space: sandbox.Workspace = .{};

test "sandbox: nothing runs before the proof" {
    const s = struct {
        var fresh: sandbox.Sandbox = .{};
        var w: sandbox.Workspace = .{};
    };
    try testing.expectError(error.NotProven, s.fresh.run(&s.w, .{ .language = .command, .code = "echo hi" }));
    var tmp: support.Temp = .{};
    try tmp.init();
    defer tmp.deinit();
    // A probe that is not there proves nothing.
    const status = s.fresh.prove(tmp.path(), if (mac) "/no/such/probe" else "C:\\no\\such\\probe.exe", probe.flag);
    try testing.expect(!status.proven());
    var line: [200]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, status.describe(&line), "Code cannot run"));
    try testing.expectError(error.NotProven, s.fresh.run(&s.w, .{ .language = .command, .code = "echo hi" }));
}

fn has(r: sandbox.Result, want: []const u8) !void {
    if (std.mem.find(u8, r.output, want) != null) return;
    std.debug.print("wanted {s}; {s} code {d}\n{s}\n{s}\n", .{ want, @tagName(r.end), r.code, r.output, r.errors });
    return error.TestUnexpectedResult;
}

test "sandbox: on a Mac every limit holds, then code runs" {
    if (!mac) return error.SkipZigTest;
    var path: [sys.path_max]u8 = undefined;
    const exe = sys.env("STUDIO_PROBE", &path) orelse return error.SkipZigTest;
    for ([_]bool{ false, true }) |low| {
        var tmp: support.Temp = .{};
        try tmp.init();
        defer tmp.deinit();
        const status = if (low) box.proveLow(tmp.path(), exe, probe.flag) else box.prove(tmp.path(), exe, probe.flag);
        for (status.held, status.detail, 0..) |held, detail, i| std.debug.print("  {s}{s}: {} ({d})\n", .{ if (low) "low " else "", @tagName(@as(sandbox.Proof, @fromBackingInt(@intCast(i)))), held, detail });
        // What sandbox-exec says when it does not take the profile.
        if (!status.holds(.starts)) std.debug.print("  {s}\n", .{box.err_buf[0..300]});
        if (status.trouble) |err| std.debug.print("  trouble: {s}\n", .{@errorName(err)});
        try testing.expect(status.usable() and status.proven() == !low);

        space.low = low;
        try space.open(tmp.path(), "chat-1");
        defer space.close();
        try space.stage("data.txt", "granted");
        try tmp.write("private.txt", "secret");
        var r = try box.run(&space, .{ .language = .command, .code = "echo hello; cat ../in/data.txt; print -r -- $HOME; cat <<X\nhere\nX\necho gone > ../../private.txt; cat ../../private.txt" });
        for ([_][]const u8{ "hello", "granted", "/chat-1/work", "here" }) |want| try has(r, want);
        try testing.expect((std.mem.find(u8, r.output, "secret") != null) == low and std.mem.find(u8, r.output, "gone") == null);
        r = try box.run(&space, .{ .language = .command, .code = "mkdir deep && echo x > deep/a.txt && ls deep && sed -n 1p deep/a.txt | tr x y && rm -r deep && ls" });
        try testing.expectEqualStrings("a.txt\ny\n", r.output);
        r = try box.run(&space, .{ .language = .command, .code = "rm ../in/data.txt" });
        try testing.expect(r.code != 0);
        // The app's environment does not come along.
        r = try box.run(&space, .{ .language = .command, .code = "env" });
        try testing.expect(std.mem.find(u8, r.output, "STUDIO_PROBE") == null);
        // Keys and other programs stay closed on both levels. (A program's
        // name alone is read from its folder, without asking the program.)
        r = try box.run(&space, .{ .language = .command, .code = "ls \"/Users/$(id -un)/Library/Keychains\"; security find-generic-password -s x; osascript -e 'tell application \"Finder\" to count items of desktop'; exit 0" });
        try testing.expectEqualStrings("", r.output);
        // Children end with the run, and cancel ends it early.
        r = try box.run(&space, .{ .language = .command, .code = "sleep 60 & exit 0" });
        try testing.expect(r.end == .exited and r.elapsed_ms < 10_000);
        var cancel: sandbox.Cancel = .{};
        cancel.request();
        r = try box.run(&space, .{ .language = .command, .code = "sleep 30", .cancel = &cancel });
        try testing.expectEqual(sandbox.End.cancelled, r.end);

        box.python_choices = &.{};
        const found = box.findPython(&space);
        std.debug.print("  python: {s} {s}\n", .{ @tagName(found), box.python_buf[0..box.python_len] });
        if (found == .not_readable) std.debug.print("  it said: {s}\n", .{std.mem.sliceTo(&box.err_buf, 0)[0..@min(800, std.mem.sliceTo(&box.err_buf, 0).len)]});
        if (found == .ready) {
            r = try box.run(&space, .{ .language = .python, .code = "import json\nprint(json.dumps({'x': 2**10}))\nopen('p.txt','w').write('ok')" });
            try has(r, "{\"x\": 1024}");
        }
    }
}

test "sandbox: every limit holds on this machine, then code runs" {
    if (mac) return error.SkipZigTest;
    var path: [sys.path_max]u8 = undefined;
    const exe = sys.env("STUDIO_PROBE", &path) orelse return error.SkipZigTest;
    var tmp: support.Temp = .{};
    try tmp.init();
    defer tmp.deinit();
    const status = box.prove(tmp.path(), exe, probe.flag);
    for (status.held, status.detail, 0..) |held, detail, i| std.debug.print("  {s}: {} ({d})\n", .{ @tagName(@as(sandbox.Proof, @fromBackingInt(@intCast(i)))), held, detail });
    if (status.trouble) |err| std.debug.print("  trouble: {s}\n", .{@errorName(err)});
    try testing.expect(status.proven());

    try space.open(tmp.path(), "chat-1");
    defer space.close();
    try space.stage("data.txt", "granted");
    try tmp.write("private.txt", "secret");
    var r = try box.run(&space, .{ .language = .command, .code = "echo hello & type ..\\in\\data.txt & type ..\\..\\private.txt" });
    try has(r, "hello");
    try has(r, "granted");
    try testing.expect(std.mem.find(u8, r.output, "secret") == null);

    // `dir`, which cmd itself can not do in a container.
    r = try box.run(&space, .{ .language = .command, .code = "echo x>one.txt & echo y>two.csv & mkdir deep & echo z>deep\\three.txt & dir /b" });
    for ([_][]const u8{ "one.txt", "two.csv", "deep" }) |want| try has(r, want);
    try testing.expect(std.mem.find(u8, r.output, "three.txt") == null and std.mem.find(u8, r.errors, "denied") == null);
    r = try box.run(&space, .{ .language = .command, .code = "dir" });
    for ([_][]const u8{ "Directory of", "<DIR>", "one.txt" }) |want| try has(r, want);
    r = try box.run(&space, .{ .language = .command, .code = "dir /s /b *.txt" });
    for ([_][]const u8{ "\\one.txt", "deep\\three.txt" }) |want| try has(r, want);
    try testing.expect(std.mem.find(u8, r.output, "two.csv") == null);
    r = try box.run(&space, .{ .language = .command, .code = "dir /b deep & dir /ad/b" });
    try testing.expectEqualStrings("three.txt\r\ndeep\r\n", r.output);
    r = try box.run(&space, .{ .language = .command, .code = "mkdir empty & cd empty & dir" });
    try has(r, "\\empty");
    try has(r, " 0 File(s)");
    try testing.expect(r.end == .exited and r.code == 0 and r.errors.len == 0);
    r = try box.run(&space, .{ .language = .command, .code = "dir /b empty & rd empty" });
    try testing.expect(r.code == 0 and r.output.len == 0);
    r = try box.run(&space, .{ .language = .command, .code = "dir none.txt" });
    try testing.expect(r.code != 0 and std.mem.find(u8, r.errors, "Not Found") != null);

    // Only told: whether others of cmd's own commands ask for the root too.
    for ([_][]const u8{ "echo a>a.txt", "copy a.txt b.txt", "ren b.txt c.txt", "move c.txt deep", "mkdir gone", "rd gone", "attrib a.txt", "del a.txt" }) |line| {
        r = try box.run(&space, .{ .language = .command, .code = line });
        std.debug.print("  {s}: {s} code {d} {s}{s}\n", .{ line, @tagName(r.end), r.code, r.output, r.errors });
    }
    // `del`, which fails in the same way, and what comes before it.
    r = try box.run(&space, .{ .language = .command, .code = "findstr x one.txt & del one.txt" });
    if (r.code != 0 or r.end != .exited) std.debug.print("  del: {s} code {d}\n{s}\n{s}\n", .{ @tagName(r.end), r.code, r.output, r.errors });
    try has(r, "x");
    try testing.expect(r.end == .exited and r.code == 0);
    r = try box.run(&space, .{ .language = .command, .code = "del /q *.csv \"deep\\three.txt\" & dir /s /b" });
    for ([_][]const u8{ "one.txt", "two.csv", "three.txt" }) |gone| try testing.expect(std.mem.find(u8, r.output, gone) == null);
    r = try box.run(&space, .{ .language = .command, .code = "del none.txt" });
    try testing.expect(r.code == 0 and std.mem.find(u8, r.errors, "Could Not Find") != null);
    // Files granted to it stay.
    r = try box.run(&space, .{ .language = .command, .code = "del ..\\in\\data.txt" });
    try testing.expect(r.code == 1 and std.mem.find(u8, r.errors, "denied") != null);
    r = try box.run(&space, .{ .language = .command, .code = "type ..\\in\\data.txt" });
    try has(r, "granted");
    // Without the studio's program nothing is deleted, and it is said.
    const helper_len = box.status.helper_len;
    box.status.helper_len = 0;
    r = try box.run(&space, .{ .language = .command, .code = "echo a>stays.txt & del stays.txt" });
    box.status.helper_len = helper_len;
    try testing.expect(r.code == 1 and std.mem.find(u8, r.errors, "is not there") != null);
    r = try box.run(&space, .{ .language = .command, .code = "del stays.txt & dir /b" });
    try testing.expect(std.mem.find(u8, r.output, "stays.txt") == null);
    // The app's environment does not come along.
    r = try box.run(&space, .{ .language = .command, .code = "set" });
    try testing.expect(std.mem.find(u8, r.output, "STUDIO_PROBE") == null);

    r = try box.run(&space, .{ .language = .powershell, .code =
        \\$ErrorActionPreference = 'Continue'
        \\"sum $((1..10 | Measure-Object -Sum).Sum)"
        \\Set-Content made.txt 'made'; "file $(Get-Content made.txt)"
        \\try { [IO.File]::ReadAllText("$PSScriptRoot\..\..\private.txt") } catch { 'refused' }
        \\try { $c = New-Object Net.Sockets.TcpClient; $c.Connect('192.0.2.1', 9); 'connected' } catch { 'offline' }
    });
    for ([_][]const u8{ "sum 55", "file made", "refused", "offline" }) |want| try has(r, want);

    // PowerShell that a line of cmd starts, and one that PowerShell starts:
    // it runs, in the folder it was started in, and can print.
    r = try box.run(&space, .{ .language = .command, .code = "mkdir ps & cd ps & powershell -Command \"'sum ' + (1+2); (Get-Location).Path; Write-Host shown -ForegroundColor Red; 'y' | Set-Content in.txt\" & type in.txt" });
    for ([_][]const u8{ "sum 3", "work:\\ps", "shown", "y\r\n" }) |want| try has(r, want);
    try testing.expect(r.code == 0 and r.errors.len == 0);
    r = try box.run(&space, .{ .language = .command, .code = "echo param($a,$n) Write-Host \"a=$a n=$n rest=$args\"; exit 7 > s.ps1 & powershell -ExecutionPolicy Bypass -File s.ps1 one -n two three" });
    try has(r, "a=one n=two rest=three");
    try testing.expectEqual(@as(u32, 7), r.code);
    r = try box.run(&space, .{ .language = .command, .code = "powershell -File none.ps1" });
    try testing.expect(r.code == 1 and std.mem.find(u8, r.errors, "no script none.ps1") != null);
    r = try box.run(&space, .{ .language = .powershell, .code =
        \\Write-Host one two -Separator '-'; 'three' | Write-Host
        \\powershell -Command "'inner ' + (1+1); (Get-Location).Path; Write-Host in"
        \\powershell { 'block ' + (2+2) }
        \\powershell.exe -NoProfile -File s.ps1 four
    });
    for ([_][]const u8{ "one-two", "three", "inner 2", "work:\\", "in\r\n", "block 4", "a=four" }) |want| try has(r, want);
    try testing.expect(r.code == 7 and r.errors.len == 0);
    // What starts it in another way meets the error that is explained.
    r = try box.run(&space, .{ .language = .command, .code = "echo powershell -Command 1 > b.bat & call b.bat" });
    try testing.expect(@import("nested.sig").crashed(r.code, r.errors));

    // Another chat's folder is as closed as the user's.
    const s = struct {
        var other: sandbox.Workspace = .{};
    };
    try s.other.open(tmp.path(), "chat-2");
    defer s.other.close();
    r = try box.run(&s.other, .{ .language = .command, .code = "type ..\\..\\chat-1\\work\\made.txt" });
    try testing.expect(r.code != 0 and std.mem.find(u8, r.output, "made") == null);

    // Children end with the run, and cancel ends it early.
    r = try box.run(&space, .{ .language = .command, .code = "start /b ping -n 30 127.0.0.1 >nul & exit 0" });
    try testing.expect(r.end == .exited and r.elapsed_ms < 10_000);
    var cancel: sandbox.Cancel = .{};
    cancel.request();
    r = try box.run(&space, .{ .language = .powershell, .code = "Start-Sleep 30", .cancel = &cancel });
    try testing.expectEqual(sandbox.End.cancelled, r.end);

    var python: [sys.path_max]u8 = undefined;
    const given = sys.env("STUDIO_PYTHON", &python);
    var choice: [1][]const u8 = undefined;
    if (given) |p| {
        choice[0] = p;
        box.python_choices = &choice;
    }
    const found = box.findPython(&space);
    std.debug.print("  python: {s}\n", .{@tagName(found)});
    if (found == .ready) {
        r = try box.run(&space, .{ .language = .python, .code = "import json\nprint(json.dumps({'x': 2**10}))\nopen('p.txt','w').write('ok')" });
        try has(r, "{\"x\": 1024}");
    } else try testing.expectError(if (found == .not_installed) error.NotInstalled else error.NotReadable, box.run(&space, .{ .language = .python, .code = "print(1)" }));
}

test "sandbox: the level Low writes only in its own folder" {
    if (mac) return error.SkipZigTest;
    var path: [sys.path_max]u8 = undefined;
    const exe = sys.env("STUDIO_PROBE", &path) orelse return error.SkipZigTest;
    var tmp: support.Temp = .{};
    try tmp.init();
    defer tmp.deinit();
    const S = struct {
        var low: sandbox.Sandbox = .{};
        var place: sandbox.Workspace = .{ .low = true };
        var closed: sandbox.Workspace = .{};
    };
    const status = S.low.proveLow(tmp.path(), exe, probe.flag);
    for (status.held, status.detail, 0..) |held, detail, i| std.debug.print("  low {s}: {} ({d})\n", .{ @tagName(@as(sandbox.Proof, @fromBackingInt(@intCast(i)))), held, detail });
    if (status.trouble) |err| std.debug.print("  trouble: {s}\n", .{@errorName(err)});
    try testing.expect(status.usable() and !status.proven());

    // A folder that a container used before, with a file of its own in it.
    try S.closed.open(tmp.path(), "chat-2");
    try S.closed.stage("data.txt", "granted");
    var work: [sys.path_max]u8 = undefined;
    var old: [sys.path_max]u8 = undefined;
    try sys.writeFileAtomic(try sys.join(&old, try S.closed.workPath(&work), "old.txt"), "old");
    // The levels do not mix.
    try testing.expectError(error.NotProven, S.low.run(&S.closed, .{ .language = .command, .code = "echo x" }));
    S.closed.close();
    try S.place.open(tmp.path(), "chat-2");
    defer S.place.close();
    try tmp.write("private.txt", "secret");
    var r = try S.low.run(&S.place, .{ .language = .command, .code = "echo new>old.txt & type old.txt & type ..\\in\\data.txt & dir /b & echo gone>..\\..\\private.txt & type ..\\..\\private.txt" });
    for ([_][]const u8{ "new", "granted", "old.txt", "secret" }) |want| try has(r, want);
    try testing.expect(std.mem.find(u8, r.output, "gone") == null);
    r = try S.low.run(&S.place, .{ .language = .powershell, .code = "'ok' | Set-Content one.txt; Get-Content one.txt" });
    try has(r, "ok");
}

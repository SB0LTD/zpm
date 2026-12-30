//! `dir` and `del` for a program in the container.
//!
//! cmd's own `dir` asks for the volume below the drive's root. Nobody but an
//! administrator can open the root to the container, so it ends with "Access
//! is denied" even in the program's own folder. What cmd does by itself with
//! `for` stays in the folder; `script` is `dir` made of that, and `rewrite`
//! puts it wherever a command line calls `dir`.
//!
//! `del` and `erase` fail in the same way, though the files may be deleted.
//! Nothing else in cmd deletes a file, so sandbox_delete.sig does it.
//!
//! PowerShell needs something added where a line calls it: see nested.sig.
const std = @import("std");
const nested = @import("nested.sig");

/// The files in the `in` folder of a workspace, which a program cannot change.
pub const files = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "~dir.cmd", .text = script },
    .{ .name = "~del.cmd", .text = del_script },
    .{ .name = nested.files[0].name, .text = nested.files[0].text },
    .{ .name = nested.files[1].name, .text = nested.files[1].text },
};

/// Switches: /b, /s, /ad, /a-d; others do nothing. Paths may have * and ?.
/// An empty folder is no error; a name or pattern without a match is one.
pub const script = crlf(
    \\@echo off
    \\setlocal EnableExtensions DisableDelayedExpansion
    \\set "bare="
    \\set "deep="
    \\set "kind="
    \\set "any="
    \\set "n=0"
    \\:next
    \\if "%~1"=="" goto run
    \\set "x=%~1"
    \\if "%x:~0,1%"=="/" goto switch
    \\set /a n+=1
    \\set "p%n%=%x:/=\%"
    \\shift
    \\goto next
    \\:switch
    \\set "y="
    \\set "z="
    \\for /f "tokens=1* delims=/" %%i in ("%x%") do (
    \\  set "y=%%i"
    \\  set "z=%%j"
    \\)
    \\if not defined y goto switched
    \\if /i "%y:~0,1%"=="b" set "bare=1"
    \\if /i "%y:~0,1%"=="s" set "deep=1"
    \\if /i "%y:~0,1%"=="a" set "kind=%y:~1%"
    \\if defined kind set "kind=%kind::=%"
    \\if not defined z goto switched
    \\set "x=/%z%"
    \\goto switch
    \\:switched
    \\shift
    \\goto next
    \\:run
    \\if "%n%"=="0" set "p1=*"
    \\if "%n%"=="0" set "n=1"
    \\set "i=0"
    \\:each
    \\set /a i+=1
    \\call set "m=%%p%i%%%"
    \\set "d="
    \\if "%m:~0,1%"=="\" set "d=\"
    \\if "%m%"=="." set "m=*"
    \\if "%m%"==".." set "m=..\*"
    \\if "%m:~-1%"=="\" set "m=%m%*"
    \\if exist "%m%\*" set "m=%m%\*"
    \\:cut
    \\set "h="
    \\set "r="
    \\for /f "tokens=1* delims=\" %%i in ("%m%") do (
    \\  set "h=%%i"
    \\  set "r=%%j"
    \\)
    \\if not defined r goto whole
    \\set "d=%d%%h%\"
    \\set "m=%r%"
    \\goto cut
    \\:whole
    \\set "whole="
    \\if "%m%"=="*" if exist "%d%*" set "whole=1"
    \\if "%m%"=="*.*" if exist "%d%*" set "whole=1"
    \\call :list
    \\if defined whole set "any=1"
    \\if not "%i%"=="%n%" goto each
    \\if defined any exit /b 0
    \\1>&2 echo File Not Found
    \\exit /b 1
    \\
    \\:list
    \\setlocal
    \\set "hit="
    \\set "c=0"
    \\if /i "%kind%"=="-d" goto files
    \\for /d %%q in ("%d%%m%") do if exist "%%~q\*" call :head & set "hit=1" & set "f=%%~q" & set "t=%%~tq" & set "s=<DIR>         " & call :line
    \\:files
    \\if /i "%kind%"=="d" goto below
    \\for %%q in ("%d%%m%") do if exist "%%~q" call :head & set "hit=1" & set "f=%%~q" & set "t=%%~tq" & set "s=              %%~zq" & set /a c+=1 & call :line
    \\:below
    \\call :foot
    \\if not defined deep goto done
    \\set "whole="
    \\for /d %%q in ("%d%*") do (
    \\  set "d=%%~q\"
    \\  call :list
    \\  if defined any set "hit=1"
    \\)
    \\:done
    \\endlocal & if "%hit%"=="1" set "any=1"
    \\exit /b 0
    \\
    \\:foot
    \\if defined bare exit /b 0
    \\if defined whole call :head
    \\if not defined whole if not defined hit exit /b 0
    \\set "s=                %c%"
    \\echo %s:~-16% File(s)
    \\exit /b 0
    \\
    \\:head
    \\if defined bare exit /b 0
    \\if defined hit exit /b 0
    \\setlocal EnableDelayedExpansion
    \\set "w=!cd!\!d!"
    \\if "!d:~1,1!"==":" set "w=!d!"
    \\echo(
    \\echo  Directory of !w!
    \\echo(
    \\endlocal
    \\exit /b 0
    \\
    \\:line
    \\setlocal EnableDelayedExpansion
    \\if defined d if not defined deep set "f=!f:%d%=!"
    \\if defined d if not defined bare set "f=!f:%d%=!"
    \\if defined bare if defined deep if not "!f:~1,1!"==":" set "f=!cd!\!f!"
    \\if defined bare echo(!f!
    \\if not defined bare echo(!t!    !s:~-14! !f!
    \\endlocal
    \\exit /b 0
    \\
);

/// Starts `helper`, which stands beside it. (%~0 is only the name it was
/// called by: cmd asks no folder for that, as it would for %~dp0.)
const del_script = crlf(
    \\@echo off
    \\setlocal EnableExtensions DisableDelayedExpansion
    \\set "me=%~0"
    \\set "me=%me:~0,-4%.exe"
    \\if not exist "%me%" goto missing
++ "\n\"%me%\" " ++ @import("sandbox_delete.sig").flag ++ " %*\n" ++
    \\if "%errorlevel%"=="0" exit /b 0
    \\if "%errorlevel%"=="1" exit /b 1
    \\1>&2 echo The program of the studio that deletes files ended with code %errorlevel%. The limit of memory may be too low for it.
    \\exit /b 1
    \\:missing
    \\1>&2 echo The program of the studio that deletes files is not there. Nothing was deleted.
    \\exit /b 1
    \\
);
/// A copy of the studio's own program, for `del`.
pub const helper = "~del.exe";
/// Whether a line that `rewrite` made calls for `helper`.
pub fn deletes(line: []const u8) bool {
    return std.mem.find(u8, line, "\\" ++ files[1].name ++ "\"") != null;
}

fn crlf(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var out: [text.len + std.mem.countScalar(u8, text, '\n')]u8 = undefined;
        var n: usize = 0;
        for (text) |c| {
            if (c == '\n') {
                out[n] = '\r';
                n += 1;
            }
            out[n] = c;
            n += 1;
        }
        const done = out;
        return &done;
    }
}

/// `line` with each call of `dir`, `del` and `erase` replaced by one of its
/// file in `folder`, and what PowerShell needs added where it is called; null
/// when there is none, or no room in `out`.
pub fn rewrite(line: []const u8, folder: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    var any = false;
    var quoted = false;
    // Whether a command can begin here.
    var begins = true;
    // Inside of for and if a command follows these words.
    var blocks = false;
    while (i < line.len) {
        const c = line[i];
        const letter = std.ascii.isAlphabetic(c);
        if (!quoted and letter) {
            var end = i;
            while (end < line.len and !ends(line[end])) end += 1;
            const word = line[i..end];
            const own: ?usize = if (!begins) null else if (std.ascii.eqlIgnoreCase(word, "dir")) 0 else if (std.ascii.eqlIgnoreCase(word, "del") or std.ascii.eqlIgnoreCase(word, "erase")) 1 else null;
            if (own) |k| {
                const put = std.fmt.bufPrint(out[n..], "call \"{s}\\{s}\"{s}", .{ folder, files[k].name, if (end < line.len and line[end] == '/') " " else "" }) catch return null;
                n += put.len;
                i = end;
                any = true;
                begins = false;
                continue;
            }
            if (begins and nested.isShell(word)) {
                if (n + word.len > out.len) return null;
                @memcpy(out[n..][0..word.len], word);
                n += word.len;
                const put = nested.rewrite(line[end..], folder, out[n..]) orelse return null;
                n += put.written;
                i = end + put.read;
                any = true;
                begins = false;
                continue;
            }
            const inner = blocks and (std.ascii.eqlIgnoreCase(word, "do") or std.ascii.eqlIgnoreCase(word, "else"));
            if (begins and (std.ascii.eqlIgnoreCase(word, "for") or std.ascii.eqlIgnoreCase(word, "if"))) blocks = true;
            begins = inner;
            if (n + word.len > out.len) return null;
            @memcpy(out[n..][0..word.len], word);
            n += word.len;
            i = end;
            continue;
        }
        var len: usize = 1;
        if (c == '"') quoted = !quoted;
        if (!quoted) switch (c) {
            '&', '|', '(' => begins = true,
            // ('…' of for /f holds a command of its own)
            ' ', '\t', '@', '\'', '`' => {},
            '^' => {
                len = @min(2, line.len - i);
                begins = false;
            },
            else => begins = false,
        };
        if (n + len > out.len) return null;
        @memcpy(out[n..][0..len], line[i..][0..len]);
        n += len;
        i += len;
    }
    return if (any) out[0..n] else null;
}
fn ends(c: u8) bool {
    return std.mem.findScalar(u8, " \t/&|<>()\"'`,;=^", c) != null;
}

const testing = std.testing;

test "listing: dir is replaced where it is a command, and nowhere else" {
    var out: [400]u8 = undefined;
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "dir", "call \"P\\~dir.cmd\"" },
        .{ "DIR/b", "call \"P\\~dir.cmd\" /b" },
        .{ "@dir /b *.txt", "@call \"P\\~dir.cmd\" /b *.txt" },
        .{ "echo a & dir /b | findstr x", "echo a & call \"P\\~dir.cmd\" /b | findstr x" },
        .{ "if exist a (dir) else dir b", "if exist a (call \"P\\~dir.cmd\") else call \"P\\~dir.cmd\" b" },
        .{ "for /f %i in ('dir /b') do @echo %i", "for /f %i in ('call \"P\\~dir.cmd\" /b') do @echo %i" },
        .{ "cd sub && dir > list.txt", "cd sub && call \"P\\~dir.cmd\" > list.txt" },
        .{ "findstr a, b.csv & del b.csv", "findstr a, b.csv & call \"P\\~del.cmd\" b.csv" },
        .{ "echo a & powershell -c \"dir | del\" & dir", "echo a & powershell -MTA -c \". 'P\\~start.ps1';\" \"dir | del\" & call \"P\\~dir.cmd\"" },
        .{ "if exist a (powershell.exe Get-Date)", "if exist a (powershell.exe -MTA -Command \". 'P\\~start.ps1';\" Get-Date)" },
        .{ "ERASE/q *.tmp", "call \"P\\~del.cmd\" /q *.tmp" },
    }) |x| try testing.expectEqualStrings(x[1], rewrite(x[0], "P", &out).?);
    for ([_][]const u8{ "echo dir", "echo powershell -c 1", "powershell_ise", "echo del", "delete a", "echo \"a & dir\"", "dir.exe", "mkdir a", "echo do dir", "echo a ^& dir", "type dir.txt", "" }) |x|
        try testing.expect(rewrite(x, "P", &out) == null);
    var small: [10]u8 = undefined;
    try testing.expect(rewrite("dir", "C:\\a\\in", &small) == null);
}

test "listing: the scripts have the line ends of Windows" {
    try testing.expect(std.mem.find(u8, del_script, "goto missing\r\n\"%me%\" --sandbox-delete %*\r\nif ") != null);
    try testing.expect(deletes("call \"P\\~del.cmd\" a") and !deletes("call \"P\\~dir.cmd\" ~del.cmd"));
    try testing.expectEqual(std.mem.countScalar(u8, del_script, '\n'), std.mem.countScalar(u8, del_script, '\r'));
    try testing.expect(std.mem.startsWith(u8, script, "@echo off\r\nsetlocal "));
    try testing.expectEqual(std.mem.countScalar(u8, script, '\n'), std.mem.countScalar(u8, script, '\r'));
}

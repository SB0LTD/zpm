//! A second look at a call that a permission level would let through: does
//! the command, script or path do something the person should see first? It
//! is a warning system, not a wall: text can always be disguised, and the
//! sandbox is what confines code. A hit makes the call ask; nothing here
//! ever makes a call ask less.
const std = @import("std");

pub const Risk = enum {
    none,
    /// Asks for more rights than the user's own.
    privileges,
    /// Deletes, formats or overwrites much at once.
    destructive,
    /// Shuts down, ends programs, changes services or permissions.
    system,
    /// Reaches other computers.
    remote,
    /// Names a place where keys and passwords are kept.
    credentials,
    /// Hides what it runs, or runs text made at run time.
    disguised,
    /// Leaves the working folder.
    outside,

    pub fn reason(self: Risk) []const u8 {
        return switch (self) {
            .none => "",
            .privileges => "It asks for administrator rights.",
            .destructive => "It deletes or overwrites things that may not come back.",
            .system => "It changes the system, its services, permissions or running programs.",
            .remote => "It reaches another computer.",
            .credentials => "It touches a place where keys or passwords are kept.",
            .disguised => "It hides what it really runs.",
            .outside => "It leaves the working folder.",
        };
    }
};

const Word = struct { []const u8, Risk };
/// Compared with each word of the command, without folder and extension.
const words = [_]Word{
    .{ "sudo", .privileges },       .{ "su", .privileges },               .{ "doas", .privileges },            .{ "pkexec", .privileges },        .{ "runas", .privileges },           .{ "psexec", .privileges },
    .{ "format", .destructive },    .{ "diskpart", .destructive },        .{ "mkfs", .destructive },           .{ "dd", .destructive },           .{ "rm", .destructive },             .{ "rmdir", .destructive },
    .{ "rd", .destructive },        .{ "del", .destructive },             .{ "erase", .destructive },          .{ "cipher", .destructive },       .{ "vssadmin", .destructive },       .{ "remove-item", .destructive },
    .{ "ri", .destructive },        .{ "clear-content", .destructive },   .{ "rmtree", .destructive },         .{ "unlink", .destructive },       .{ "removedirs", .destructive },     .{ "robocopy", .destructive },
    .{ "shutdown", .system },       .{ "reboot", .system },               .{ "restart-computer", .system },    .{ "stop-computer", .system },     .{ "logoff", .system },              .{ "taskkill", .system },
    .{ "kill", .system },           .{ "pkill", .system },                .{ "killall", .system },             .{ "stop-process", .system },      .{ "takeown", .system },             .{ "icacls", .system },
    .{ "cacls", .system },          .{ "attrib", .system },               .{ "chmod", .system },               .{ "chown", .system },             .{ "set-acl", .system },             .{ "reg", .system },
    .{ "regedit", .system },        .{ "sc", .system },                   .{ "net", .system },                 .{ "netsh", .system },             .{ "schtasks", .system },            .{ "bcdedit", .system },
    .{ "mount", .system },          .{ "umount", .system },               .{ "set-executionpolicy", .system }, .{ "new-service", .system },       .{ "wmic", .system },                .{ "mklink", .system },
    .{ "ssh", .remote },            .{ "scp", .remote },                  .{ "sftp", .remote },                .{ "rsync", .remote },             .{ "telnet", .remote },              .{ "ftp", .remote },
    .{ "nc", .remote },             .{ "ncat", .remote },                 .{ "netcat", .remote },              .{ "curl", .remote },              .{ "wget", .remote },                .{ "bitsadmin", .remote },
    .{ "certutil", .remote },       .{ "invoke-webrequest", .remote },    .{ "iwr", .remote },                 .{ "invoke-restmethod", .remote }, .{ "irm", .remote },                 .{ "enter-pssession", .remote },
    .{ "invoke-command", .remote }, .{ "requests", .remote },             .{ "urllib", .remote },              .{ "socket", .remote },            .{ "mstsc", .remote },               .{ "eval", .disguised },
    .{ "exec", .disguised },        .{ "invoke-expression", .disguised }, .{ "iex", .disguised },              .{ "encodedcommand", .disguised }, .{ "frombase64string", .disguised }, .{ "b64decode", .disguised },
    .{ "source", .disguised },      .{ "mshta", .disguised },             .{ "rundll32", .disguised },         .{ "regsvr32", .disguised },       .{ "add-type", .disguised },         .{ "powershell", .disguised },
    .{ "pwsh", .disguised },        .{ "wsl", .disguised },               .{ "ctypes", .disguised },
};

/// Anywhere in the text or a path, any case, either slash.
const places = [_][]const u8{
    "\\.ssh",                   "\\.aws",               "\\.azure",           "\\.gnupg",   "\\.kube",        "\\.docker\\config", "\\.git-credentials", "\\.netrc",
    "\\_netrc",                 "\\.npmrc",             "\\.pypirc",          "id_rsa",     "id_ed25519",     "id_ecdsa",          "\\credentials",      "\\.env",
    "\\microsoft\\credentials", "\\microsoft\\protect", "\\microsoft\\vault", "login data", "cookies.sqlite", "logins.json",       "key4.db",            "\\system32\\config",
    "\\user data\\",            "wallet.dat",           ".pfx",               ".p12",       ".kdbx",          ".ppk",              "\\.config\\gh",      "\\gcloud\\",
};

pub fn ofCommand(text: []const u8) Risk {
    if (sensitivePlace(text)) return .credentials;
    var found: Risk = .none;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n;&|()[]{}<>\"'`,=:$@+");
    while (it.next()) |token| {
        // A caret or backtick inside a word changes nothing for the shell.
        var clean_buf: [64]u8 = undefined;
        var n: usize = 0;
        for (token) |c| {
            if (c == '^') continue;
            if (n == clean_buf.len) break;
            clean_buf[n] = std.ascii.toLower(c);
            n += 1;
        }
        var word: []const u8 = clean_buf[0..n];
        if (std.mem.eql(u8, word, "..") or std.mem.startsWith(u8, word, "..\\") or std.mem.startsWith(u8, word, "../")) {
            // "..\in" is the run's own input folder.
            if (!std.mem.startsWith(u8, word[2..], "\\in\\") and !std.mem.startsWith(u8, word[2..], "/in/")) found = worst(found, .outside);
        }
        if (std.mem.findLastAny(u8, word, "\\/")) |at| word = word[at + 1 ..];
        for ([_][]const u8{ ".exe", ".cmd", ".bat", ".com", ".ps1" }) |ext| if (std.mem.endsWith(u8, word, ext)) {
            word = word[0 .. word.len - ext.len];
        };
        word = std.mem.trim(u8, word, "-");
        // "shutil.rmtree", "os.unlink": the last part, and the first.
        const last = if (std.mem.findScalarLast(u8, word, '.')) |at| word[at + 1 ..] else word;
        const first = word[0 .. std.mem.findScalar(u8, word, '.') orelse word.len];
        for (words) |w| if (std.mem.eql(u8, word, w[0]) or std.mem.eql(u8, last, w[0]) or std.mem.eql(u8, first, w[0])) {
            found = worst(found, w[1]);
        };
    }
    return found;
}

/// A path that has been resolved to its real name.
pub fn ofPath(path: []const u8) Risk {
    return if (sensitivePlace(path)) .credentials else .none;
}

fn sensitivePlace(text: []const u8) bool {
    for (places) |place| {
        if (place.len > text.len) continue;
        for (0..text.len - place.len + 1) |at| {
            for (place, text[at..][0..place.len]) |p, c| {
                if (p == '\\' and (c == '\\' or c == '/')) continue;
                if (p != std.ascii.toLower(c)) break;
            } else return true;
        }
    }
    return false;
}

fn worst(a: Risk, b: Risk) Risk {
    const order = [_]Risk{ .none, .outside, .remote, .system, .destructive, .disguised, .credentials, .privileges };
    return if (std.mem.findScalar(Risk, &order, a).? >= std.mem.findScalar(Risk, &order, b).?) a else b;
}

const testing = std.testing;

test "risk: commands that should be seen first" {
    const cases = [_]struct { []const u8, Risk }{
        .{ "dir /b", .none },
        .{ "echo formatted text > a.txt", .none },
        .{ "print(sum(range(10)))", .none },
        .{ "type ..\\in\\data.csv", .none },
        .{ "sudo ls", .privileges },
        .{ "C:\\Windows\\System32\\RUNAS.exe /user:x cmd", .privileges },
        .{ "del /s *", .destructive },
        .{ "de^l /s *", .destructive },
        .{ "echo a&rmdir /s /q b", .destructive },
        .{ "import shutil; shutil.rmtree('x')", .destructive },
        .{ "type ..\\..\\x", .outside },
        .{ "type %USERPROFILE%/.ssh/config", .credentials },
        .{ "Get-Content ~\\.AWS\\credentials", .credentials },
        .{ "powershell -enc AAAA", .disguised },
        .{ "IEX (Get-Content a)", .disguised },
        .{ "curl http://x", .remote },
        .{ "taskkill /im app.exe", .system },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectEqual(c[1], ofCommand(c[0]));
    }
    try testing.expectEqual(Risk.credentials, ofPath("C:\\Users\\a\\project\\.env"));
    try testing.expectEqual(Risk.none, ofPath("C:\\Users\\a\\project\\readme.md"));
}

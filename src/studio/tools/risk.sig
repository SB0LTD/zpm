//! A second look at a call that a permission level would let through: does
//! the command, script or path do something the person should see first?
//!
//! The text is read the way its interpreter reads it: quotes, carets and
//! backticks, chained commands, redirections, commands inside commands,
//! encoded PowerShell. Every command found is looked up by the name that
//! would run. What is harmless is a list; a name that is not on any list, or
//! one that is only made at run time, is `unknown` or `disguised` and asks.
//!
//! It is a warning system, not a wall: the sandbox is what confines code. A
//! hit makes the call ask; nothing here ever makes a call ask less.
const std = @import("std");
const mac = @import("risk_mac.sig");
const on_mac = @import("builtin").os.tag == .macos;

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
    /// A program, function or file that is on no list here.
    unknown,
    /// A file that git, an editor or Windows runs or obeys by itself.
    runs_later,
    /// Takes a key, or much text, along to somebody else.
    carries,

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
            .unknown => "It runs something the studio does not know.",
            .runs_later => "Other programs run or obey this file by themselves, outside the sandbox.",
            .carries => "What it sends looks like a key, or holds a lot of text.",
        };
    }
};

/// `zsh`: the shell of a Mac, and any other that reads like it.
pub const Shell = enum { command, powershell, python, zsh };
/// The stricter look at a command that runs outside the sandbox.
pub const real_commands = @import("risk_real.sig");

pub fn set(comptime names: []const u8, comptime risk: Risk) [std.mem.count(u8, names, " ") + 1]struct { []const u8, Risk } {
    @setEvalBranchQuota(40_000);
    var out: [std.mem.count(u8, names, " ") + 1]struct { []const u8, Risk } = undefined;
    var it = std.mem.splitScalar(u8, names, ' ');
    var n: usize = 0;
    while (it.next()) |name| : (n += 1) out[n] = .{ name, risk };
    return out;
}
/// Programs and commands, without folder and extension, in any shell.
pub const programs = set("sudo su doas pkexec runas psexec psexec64 gsudo elevate", .privileges) ++
    set("format diskpart mkfs dd rm rmdir rd del erase cipher vssadmin wbadmin fsutil sdelete shred unlink robocopy truncate", .destructive) ++
    set("shutdown reboot restart logoff taskkill tskill kill pkill killall takeown icacls cacls attrib chmod chown reg regedit sc net net1 netsh schtasks at bcdedit bcdboot mount umount mountvol wmic mklink setx assoc ftype dism sfc powercfg pnputil systemctl service crontab subst wevtutil auditpol secedit gpupdate", .system) ++
    set("ssh scp sftp rsync telnet ftp tftp nc ncat netcat curl wget bitsadmin certutil mstsc ping nslookup tracert finger pathping winrs hh explorer start-bitstransfer", .remote) ++
    set("cmdkey vaultcmd rundll32_keymgr dpapi mimikatz", .credentials) ++
    set("mshta rundll32 regsvr32 regasm regsvcs installutil msbuild csc vbc cscript wscript powershell pwsh powershell_ise wsl bash sh zsh dash ksh eval exec source forfiles pcalua conhost msiexec odbcconf cmstp msxsl presentationhost scriptrunner xargs env nohup busybox perl ruby php node deno bun osascript awk gawk sed", .disguised);
/// cmd's own words and small programs that show or arrange things in the
/// working folder. Their paths are looked at all the same.
pub const tame = "dir type copy xcopy move ren rename md mkdir cd chdir pushd popd findstr find sort more fc comp tree where whoami hostname ver vol date time cls exit break path verify setlocal endlocal shift goto pause color prompt timeout tasklist systeminfo ls cat pwd head tail wc grep cp mv touch cut tr uniq tar";
/// These only write what stands behind them.
const speakers = "echo rem title set";

pub const cmdlets = set("remove-item ri rm del erase rd rmdir clear-content clc clear-item cli clear-itemproperty remove-itemproperty rp clear-recyclebin format-volume clear-disk initialize-disk remove-partition", .destructive) ++
    set("restart-computer stop-computer stop-process spps kill set-acl set-executionpolicy new-service set-service start-service stop-service restart-service remove-service new-itemproperty set-itemproperty sp register-scheduledtask new-scheduledtask set-mppreference add-mppreference disable-computerrestore suspend-service set-wmiinstance invoke-wmimethod invoke-cimmethod iwmi new-localuser add-localgroupmember enable-psremoting unblock-file set-date", .system) ++
    set("invoke-webrequest iwr curl wget invoke-restmethod irm enter-pssession etsn new-pssession nsn invoke-command icm start-bitstransfer send-mailmessage test-netconnection test-connection resolve-dnsname connect-wsman new-psdrive", .remote) ++
    set("get-credential convertto-securestring convertfrom-securestring export-clixml import-pfxcertificate export-pfxcertificate", .credentials) ++
    set("invoke-expression iex add-type set-alias sal new-alias nal import-alias start-process saps start invoke-item ii start-job sajb start-threadjob register-objectevent register-engineevent register-wmievent import-module ipmo set-item si set-psbreakpoint sbp invoke-history ihy r update-typedata update-formatdata invoke-script", .disguised);
pub const tame_cmdlets = "get-childitem gci ls dir get-content gc cat type get-item gi get-location gl pwd set-location sl cd chdir push-location pushd pop-location popd get-date get-process gps ps get-service gsv get-random get-unique gu get-member gm get-command gcm get-help help man get-variable gv get-host get-culture get-uiculture get-timezone get-filehash get-itemproperty gp get-itempropertyvalue get-computerinfo get-psdrive gdr get-history h history get-alias gal test-path resolve-path rvpa join-path split-path convert-path cvpa set-content sc add-content ac out-file tee-object tee new-item ni md mkdir copy-item copy cp cpi move-item move mv mi rename-item ren rni export-csv epcsv import-csv ipcsv select-object select select-string sls sort-object sort where-object where ? foreach-object % foreach group-object group measure-object measure measure-command compare-object compare diff format-table ft format-list fl format-wide fw format-custom fc out-string out-null out-default oss convertto-json convertfrom-json convertto-csv convertfrom-csv convertfrom-stringdata convertto-html convertto-xml start-sleep sleep set-strictmode new-timespan new-guid set-variable sv set new-variable nv clear-variable clv remove-variable rv clear-host cls clear findstr where.exe tree more hostname whoami tar";
const speaking_cmdlets = "write-output write echo write-host write-warning write-error write-verbose write-debug write-information write-progress";

const python_words = set("rmtree removedirs rmdir unlink", .destructive) ++
    set("kill killpg terminate chmod chown taskkill _exit abort", .system) ++
    set("eval exec compile getattr setattr delattr globals locals vars breakpoint b64decode b32decode b16decode a85decode b85decode loads_code run_path run_module import_module attrgetter methodcaller", .disguised) ++
    set("system popen startfile fork forkpty posix_spawn posix_spawnp spawnl spawnle spawnlp spawnlpe spawnv spawnve spawnvp spawnvpe execl execle execlp execlpe execv execve execvp execvpe", .unknown);
const python_modules = set("socket ssl urllib requests http ftplib smtplib poplib imaplib telnetlib xmlrpc socketserver httpx aiohttp paramiko websocket websockets webbrowser", .remote) ++
    set("ctypes _ctypes cffi importlib builtins marshal pickle cPickle shelve dill code codeop runpy pty inspect gc pdb imp zipimport pkgutil types sys._getframe base64 binascii codecs operator", .disguised) ++
    set("winreg _winreg _winapi win32api win32con win32com win32service msvcrt nt posix", .system) ++
    set("keyring getpass netrc", .credentials) ++
    set("subprocess multiprocessing concurrent signal", .unknown);
const tame_modules = "math cmath random statistics decimal fractions numbers string re json csv time datetime calendar zoneinfo collections itertools functools heapq bisect array copy enum dataclasses typing abc io os sys pathlib shutil tempfile glob fnmatch textwrap pprint hashlib hmac secrets uuid struct unicodedata difflib locale platform argparse logging warnings traceback contextlib sqlite3 zlib gzip bz2 lzma zipfile tarfile configparser tomllib html xml unittest doctest timeit threading queue asyncio numpy scipy pandas matplotlib sympy sklearn PIL seaborn plotly openpyxl docx yaml networkx __future__";
/// What a script may use of `os`, `sys` and `shutil` unseen.
const tame_os = "path getcwd listdir scandir walk makedirs mkdir sep linesep pathsep curdir extsep name stat environ getenv cpu_count urandom getpid fspath PathLike DirEntry argv stdin stdout stderr exit version version_info platform maxsize executable byteorder getsizeof getrecursionlimit setrecursionlimit exc_info float_info int_info flags implementation getdefaultencoding copy copy2 copyfile copyfileobj copytree disk_usage which make_archive unpack_archive get_terminal_size";
const dunders = "__name__ __main__ __init__ __str__ __repr__ __len__ __iter__ __next__ __enter__ __exit__ __eq__ __lt__ __le__ __gt__ __ge__ __ne__ __hash__ __add__ __sub__ __mul__ __truediv__ __getitem__ __setitem__ __delitem__ __contains__ __call__ __post_init__ __file__ __doc__ __version__ __slots__ __annotations__ __future__ __all__ __bool__ __int__ __float__ __radd__ __neg__ __new__";

/// Anywhere in the text or a path, any case, either slash.
const places = [_][]const u8{
    "\\.ssh",                   "\\.aws",               "\\.azure",           "\\.gnupg",   "\\.kube",        "\\.docker\\config", "\\.git-credentials", "\\.netrc",
    "\\_netrc",                 "\\.npmrc",             "\\.pypirc",          "id_rsa",     "id_ed25519",     "id_ecdsa",          "\\credentials",      "\\.env",
    "\\microsoft\\credentials", "\\microsoft\\protect", "\\microsoft\\vault", "login data", "cookies.sqlite", "logins.json",       "key4.db",            "\\system32\\config",
    "\\user data\\",            "wallet.dat",           ".pfx",               ".p12",       ".kdbx",          ".ppk",              "\\.config\\gh",      "\\gcloud\\",
    "\\.gitconfig",             "\\.config\\git",
};

/// Written there, a file is run or obeyed later by something that is not in
/// the sandbox: git, an editor, a shell, a package manager, Windows.
const later = [_][]const u8{
    "\\.git\\",      "\\.githooks\\", "\\.husky\\",  "\\.vscode\\", "\\.idea\\",       "\\.vs\\",                   "\\.github\\", "\\.devcontainer\\", "\\autorun.inf",
    "\\desktop.ini", "\\startup\\",   "profile.ps1", "\\.bashrc",   "\\.bash_profile", "\\.profile",                "\\.zshrc",    "\\.envrc",          "\\.gitattributes",
    "\\.gitmodules", "\\.lnk",        "\\.claude\\", "\\.cursor\\", "\\.mcp.json",     "\\.pre-commit-config.yaml",
};
const program_ends = [_][]const u8{ ".exe", ".com", ".bat", ".cmd", ".ps1", ".psm1", ".vbs", ".vbe", ".js", ".jse", ".wsf", ".wsh", ".hta", ".scr", ".msi", ".dll", ".cpl", ".lnk", ".pif", ".reg", ".url" };

/// A line for cmd.exe.
pub fn ofCommand(text: []const u8) Risk {
    return ofScript(.command, text);
}
pub fn ofScript(shell: Shell, text: []const u8) Risk {
    var j: Judge = .{};
    if (sensitivePlace(text)) j.hit(.credentials);
    if (std.mem.findScalar(u8, text, 0) != null) j.hit(.disguised);
    switch (shell) {
        .command => j.command(text),
        .powershell => j.powershell(text),
        .python => j.python(text),
        .zsh => j.hit(real_commands.ofBoxed(text)),
    }
    return j.found;
}
/// A path that has been resolved to its real name.
pub fn ofPath(path: []const u8) Risk {
    if (on_mac and mac.sensitive(path)) return .credentials;
    return if (sensitivePlace(path)) .credentials else .none;
}
/// The same for a file that is to be written.
pub fn ofWrite(path: []const u8) Risk {
    if (sensitivePlace(path)) return .credentials;
    if (on_mac and mac.sensitive(path)) return .credentials;
    if (on_mac and mac.runsLater(path)) return .runs_later;
    for (later) |place| if (holds(path, place)) return .runs_later;
    for (program_ends) |end| if (endsWith(path, end) and !endsWith(path, ".js") and !endsWith(path, ".url")) return .runs_later;
    return .none;
}

/// What a call sends to somebody else: an address, a search, a server's
/// arguments. A page can ask a model to put what it knows into an address.
pub fn ofSent(arguments: []const u8, web: bool) Risk {
    if (web and arguments.len > 700) return .carries;
    for ([_]struct { []const u8, usize }{
        .{ "-----begin", 0 }, .{ "sk-", 20 },   .{ "ghp_", 30 },   .{ "gho_", 30 }, .{ "github_pat_", 20 }, .{ "glpat-", 16 }, .{ "akia", 16 }, .{ "asia", 16 },
        .{ "aiza", 30 },      .{ "xoxb-", 16 }, .{ "xoxp-", 16 },  .{ "hf_", 28 },  .{ "eyj", 60 },         .{ "ya29.", 20 },  .{ "npm_", 30 }, .{ "rk_live_", 16 },
        .{ "sk_live_", 16 },  .{ "sk%2d", 20 }, .{ "ghp%5f", 30 },
    }) |mark| {
        var from: usize = 0;
        while (from + mark[0].len <= arguments.len) : (from += 1) {
            if (!startsWith(arguments[from..], mark[0]) or (from > 0 and std.ascii.isAlphanumeric(arguments[from - 1]))) continue;
            var n: usize = 0;
            for (arguments[from + mark[0].len ..]) |c| {
                if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_.%", c) == null) break;
                n += 1;
            }
            if (n >= mark[1]) return .carries;
        }
    }
    return .none;
}
/// Signs that show a text in another order than it runs in, or not at all.
pub fn unseen(text: []const u8) bool {
    var i: usize = 0;
    while (i + 2 < text.len) : (i += 1) {
        const s = text[i..];
        if (s[0] == 0xE2 and ((s[1] == 0x80 and s[2] >= 0xAA and s[2] <= 0xAE) or (s[1] == 0x81 and s[2] >= 0xA6 and s[2] <= 0xA9))) return true;
        if (s[0] == 0xF3 and s[1] == 0xA0 and (s[2] == 0x80 or s[2] == 0x81)) return true;
        if (s[0] == '\\' and s[1] == 'u' and s.len >= 6 and std.ascii.eqlIgnoreCase(s[2..4], "20")) {
            const v = std.fmt.parseInt(u16, s[2..6], 16) catch continue;
            if ((v >= 0x202A and v <= 0x202E) or (v >= 0x2066 and v <= 0x2069)) return true;
        }
    }
    return false;
}

pub fn sensitivePlace(text: []const u8) bool {
    for (places) |place| if (holds(text, place)) return true;
    return false;
}
/// Any case, either slash; a place that begins with a slash may also be the
/// first thing in the text.
pub fn holds(text: []const u8, place: []const u8) bool {
    if (place[0] == '\\' and startsWith(text, place[1..])) return true;
    if (place.len > text.len) return false;
    for (0..text.len - place.len + 1) |at| if (startsWith(text[at..], place)) return true;
    return false;
}
pub fn startsWith(text: []const u8, place: []const u8) bool {
    if (text.len < place.len) return false;
    for (place, text[0..place.len]) |p, c| {
        if (p == '\\' and (c == '\\' or c == '/')) continue;
        if (p != std.ascii.toLower(c)) return false;
    }
    return true;
}
fn endsWith(text: []const u8, end: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(text, end);
}
fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
pub fn among(comptime list: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var it = std.mem.splitScalar(u8, list, ' ');
    while (it.next()) |x| if (eql(x, word)) return true;
    return false;
}
pub fn lookup(table: anytype, word: []const u8) ?Risk {
    for (table) |x| if (eql(x[0], word)) return x[1];
    return null;
}
pub fn worst(a: Risk, b: Risk) Risk {
    const order = [_]Risk{ .none, .unknown, .carries, .runs_later, .outside, .remote, .system, .destructive, .disguised, .credentials, .privileges };
    return if (std.mem.findScalar(Risk, &order, a).? >= std.mem.findScalar(Risk, &order, b).?) a else b;
}
pub fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// One word as the interpreter sees it, without what quoted it. What does
/// not fit is no word anybody writes by hand.
const Word = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    over: bool = false,
    quoted: bool = false,

    fn put(w: *Word, c: u8) void {
        if (w.len == w.buf.len) {
            w.over = true;
            return;
        }
        w.buf[w.len] = std.ascii.toLower(c);
        w.len += 1;
    }
    fn get(w: *const Word) []const u8 {
        return w.buf[0..w.len];
    }
};

const Judge = struct {
    found: Risk = .none,
    depth: u8 = 0,

    fn hit(j: *Judge, r: Risk) void {
        j.found = worst(j.found, r);
    }

    /// An argument that may name a place.
    fn place(j: *Judge, w: []const u8) void {
        if (sensitivePlace(w)) j.hit(.credentials);
        if (std.mem.find(u8, w, "://") != null) j.hit(.remote);
        if (std.mem.startsWith(u8, w, "\\\\") or (std.mem.startsWith(u8, w, "//") and w.len > 2)) j.hit(.remote);
        for (w, 0..) |c, i| if (c == ':' and i > 0 and std.ascii.isAlphabetic(w[i - 1]) and (i == 1 or !isWord(w[i - 2])) and (i == 1 or i + 1 == w.len or w[i + 1] == '\\' or w[i + 1] == '/')) j.hit(.outside);
        if (w.len > 0 and (w[0] == '~' or (w[0] == '\\' and !std.mem.startsWith(u8, w, "\\\\")))) j.hit(.outside);
        if (w.len > 0 and w[0] == '/' and std.mem.findScalar(u8, w[1..], '/') != null) j.hit(.outside);
        // "..\in" is the run's own input folder.
        var up: usize = 0;
        var parts: usize = 0;
        var input = false;
        var it = std.mem.splitAny(u8, w, "\\/");
        while (it.next()) |p| : (parts += 1) {
            if (eql(std.mem.trimEnd(u8, p, " "), "..")) up += 1;
            if (parts == 1 and eql(p, "in")) input = true;
        }
        if (up > 1 or (up == 1 and !(input and (std.mem.startsWith(u8, w, "..\\") or std.mem.startsWith(u8, w, "../"))))) j.hit(.outside);
        for (program_ends) |end| if (endsWith(w, end)) j.hit(.unknown);
    }

    /// The program a command names. True when its arguments are of no
    /// interest, because it only writes them.
    fn program(j: *Judge, name: []const u8) void {
        const at = if (std.mem.findLastAny(u8, name, "\\/")) |i| i + 1 else 0;
        var w = std.mem.trimEnd(u8, name[at..], " .");
        for ([_][]const u8{ ".exe", ".cmd", ".bat", ".com", ".ps1" }) |ext| if (std.mem.endsWith(u8, w, ext)) {
            w = w[0 .. w.len - ext.len];
            break;
        };
        // "mkfs.ext4", "python3.12"
        if (std.mem.startsWith(u8, w, "mkfs.")) return j.hit(.destructive);
        if (lookup(programs, w)) |r| return j.hit(r);
        const own = at == 0 or holds(name, "\\windows\\system32\\");
        if (own and (among(tame, w) or among(speakers, w))) return;
        j.hit(.unknown);
    }

    // ── cmd ──

    const Head = enum { none, plain, speaks, wide, start, call, conditions, git, python, cmd };

    fn command(j: *Judge, s: []const u8) void {
        if (j.depth == 5) return j.hit(.disguised);
        j.depth += 1;
        defer j.depth -= 1;
        var i: usize = 0;
        var head: Head = .none;
        // A command may begin here.
        var begin = true;
        var blocks: usize = 0;
        var target = false;
        // Words of a condition that are still to come.
        var condition: u8 = 0;
        var in = false;
        var args: usize = 0;
        while (i < s.len) {
            const c = s[i];
            switch (c) {
                ' ', '\t', ',', ';', '=', 0x0b, 0x0c => {
                    i += 1;
                    continue;
                },
                '&', '|', '\n', '\r' => {
                    i += 1;
                    head = .none;
                    begin = true;
                    target = false;
                    continue;
                },
                '(' => if (begin or head == .wide or head == .conditions) {
                    blocks += 1;
                    i += 1;
                    const rest = std.mem.trimStart(u8, s[i..], " \t");
                    begin = !in or (rest.len > 0 and (rest[0] == '\'' or rest[0] == '`' or rest[0] == '"'));
                    head = if (begin) .none else .wide;
                    in = false;
                    continue;
                },
                ')' => if (blocks > 0 or begin) {
                    blocks -|= 1;
                    i += 1;
                    begin = true;
                    head = .none;
                    continue;
                },
                '<', '>' => {
                    while (i < s.len and (s[i] == '>' or s[i] == '<')) i += 1;
                    if (i + 1 < s.len and s[i] == '&' and (std.ascii.isDigit(s[i + 1]) or s[i + 1] == '-')) i += 2 else target = true;
                    continue;
                },
                else => {},
            }
            // A word.
            const from = i;
            var w: Word = .{};
            var quote = false;
            while (i < s.len) : (i += 1) {
                const x = s[i];
                if (x == '"') {
                    quote = !quote;
                    w.quoted = true;
                    continue;
                }
                if (x == '\n' or x == '\r') break;
                if (!quote) {
                    if (x == '^') {
                        i += 1;
                        if (i < s.len and s[i] == '\r') i += 1;
                        if (i < s.len and s[i] != '\n') w.put(s[i]);
                        continue;
                    }
                    if (std.mem.findScalar(u8, " \t,;=&|<>\x0b\x0c", x) != null) break;
                    if (x == ')' and blocks > 0) break;
                    if (x == '(' and (begin or head == .wide)) break;
                }
                w.put(x);
            }
            if (i == from) {
                i += 1;
                continue;
            }
            if (w.over) j.hit(.unknown);
            const word = w.get();
            if (target) {
                target = false;
                if (!eql(word, "nul")) {
                    j.place(word);
                    if (std.mem.findScalar(u8, word, '%') != null) j.hit(.outside);
                }
                continue;
            }
            if (begin) {
                const name = std.mem.trimStart(u8, word, "@'`");
                if (name.len == 0) continue;
                begin = false;
                args = 0;
                head = j.headOf(name, &begin, &condition);
                if (head == .cmd) {
                    j.inner(s[i..]);
                    head = .plain;
                }
                continue;
            }
            args += 1;
            switch (head) {
                .none, .speaks => if (sensitivePlace(word)) j.hit(.credentials),
                .plain => j.argument(word),
                .start => {
                    // A title in quotes and options come before the program.
                    if (word.len == 0 or word[0] == '/' or w.quoted) continue;
                    _ = j.headOf(word, &begin, &condition);
                    head = .wide;
                    begin = false;
                },
                .call => {
                    if (word.len > 0 and word[0] == ':') {
                        head = .plain;
                        continue;
                    }
                    head = j.headOf(word, &begin, &condition);
                },
                .conditions => {
                    if (condition == 0) {
                        begin = false;
                        head = j.headOf(word, &begin, &condition);
                        continue;
                    }
                    if (eql(word, "/i") or eql(word, "not")) continue;
                    if (condition == 3) {
                        condition = if (among("exist defined errorlevel cmdextversion", word)) 1 else 2;
                        continue;
                    }
                    if (condition == 2 and among("equ neq lss leq gtr geq", word)) {
                        condition = 1;
                        continue;
                    }
                    condition = 0;
                    if (condition == 0) begin = true;
                    head = .none;
                },
                .wide => {
                    if (eql(word, "do") or eql(word, "else")) {
                        begin = true;
                        head = .none;
                    } else if (eql(word, "in")) {
                        in = true;
                    } else {
                        if (lookup(programs, std.mem.trim(u8, word, "'`"))) |r| j.hit(r);
                        j.argument(word);
                    }
                },
                .git => {
                    if (args == 1) j.hit(if (among("status log diff show rev-parse describe blame shortlog ls-files --version version", word)) .none else if (among("push fetch pull clone remote ls-remote submodule", word)) .remote else if (among("clean reset checkout restore rm gc prune reflog filter-branch rebase stash", word)) .destructive else .unknown);
                    j.argument(word);
                    if (std.mem.startsWith(u8, word, "--ext-diff") or std.mem.startsWith(u8, word, "--textconv") or std.mem.startsWith(u8, word, "--output") or std.mem.startsWith(u8, word, "--open-files")) j.hit(.unknown);
                },
                .python => {
                    if (args == 1 and (eql(word, "--version") or eql(word, "-v") or eql(word, "-vv"))) continue;
                    if (args != 1 or !std.mem.startsWith(u8, word, "-c")) {
                        j.hit(.unknown);
                        continue;
                    }
                    // Its case counts, so not the word above.
                    const code = std.mem.trim(u8, s[from..], " ");
                    const cut = std.mem.findScalar(u8, code, '"') orelse {
                        j.hit(.unknown);
                        continue;
                    };
                    const end = std.mem.findScalarLast(u8, code, '"').?;
                    j.python(code[@min(cut + 1, end)..end]);
                    head = .speaks;
                },
                .cmd => unreachable,
            }
        }
    }

    /// What `name` at the beginning of a command makes of the words after it.
    fn headOf(j: *Judge, name: []const u8, begin: *bool, condition: *u8) Head {
        if (std.mem.findScalar(u8, name, '%') != null) {
            if (eql(name, "%comspec%")) return .cmd;
            j.hit(.disguised);
            return .wide;
        }
        // cmd's own words end at any sign: "del/s", "cd..", "echo.x".
        const words = "assoc break call cd chdir cls color copy date del dir echo endlocal erase exit for ftype goto if md mkdir mklink move path pause popd prompt pushd rd rem ren rename rmdir set setlocal shift start time title type ver verify vol else do";
        var it = std.mem.splitScalar(u8, words, ' ');
        while (it.next()) |x| {
            if (!std.mem.startsWith(u8, name, x)) continue;
            const tail = name[x.len..];
            if (tail.len != 0 and std.mem.findScalar(u8, "/.\\:+[]", tail[0]) == null) continue;
            if (tail.len != 0 and tail[0] == '.' and !eql(x, "echo")) for (program_ends) |end| if (eql(tail, end)) {
                j.hit(.unknown);
                return .plain;
            };
            if (lookup(programs, x)) |r| j.hit(r);
            if (among(speakers, x)) return .speaks;
            if (tail.len != 0) j.argument(tail);
            if (eql(x, "else") or eql(x, "do")) {
                begin.* = true;
                return .none;
            }
            if (eql(x, "if")) {
                condition.* = 3;
                return .conditions;
            }
            if (eql(x, "for")) return .wide;
            if (eql(x, "call")) return .call;
            if (eql(x, "start")) {
                j.hit(.unknown);
                return .start;
            }
            return .plain;
        }
        const at = if (std.mem.findLastAny(u8, name, "\\/")) |i| i + 1 else 0;
        const base = if (std.mem.endsWith(u8, name, ".exe")) name[at .. name.len - 4] else name[at..];
        const own = at == 0 or holds(name, "\\windows\\system32\\");
        if (own and eql(base, "cmd")) return .cmd;
        if (own and eql(base, "git")) return .git;
        if (own and among("python python3 py", base)) return .python;
        j.program(name);
        return if (lookup(programs, base) == null) .plain else .wide;
    }

    fn argument(j: *Judge, w: []const u8) void {
        // "/s", "/a:h": an option.
        if (w.len >= 2 and w[0] == '/' and std.mem.findAny(u8, w[1..], "/\\") == null) return;
        // "%name%", but not the "%i" of a loop.
        if (std.mem.findScalar(u8, w, '%')) |a| if (std.mem.findScalarPos(u8, w, a + 1, '%')) |b| if (b > a + 1) {
            j.hit(if (std.mem.findAny(u8, w[a..b], ":~") != null) .disguised else .outside);
        };
        j.place(w);
    }

    /// What follows "cmd": its options and the command in them.
    fn inner(j: *Judge, s: []const u8) void {
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, s, i, '/')) |at| {
            i = at + 1;
            while (i < s.len and (s[i] == '^' or s[i] == '"')) i += 1;
            if (i == s.len) break;
            switch (std.ascii.toLower(s[i])) {
                'c', 'k', 'r' => return j.command(std.mem.trimStart(u8, s[i + 1 ..], " \t\"")),
                'v' => j.hit(.disguised),
                else => {},
            }
        }
        j.hit(.unknown);
    }

    // ── PowerShell ──

    /// Letters that PowerShell takes for quotes, dashes and spaces.
    fn plain(s: []const u8, i: *usize) u8 {
        const rest = s[i.*..];
        const same = [_]struct { []const u8, u8 }{
            .{ "\u{2018}", '\'' }, .{ "\u{2019}", '\'' }, .{ "\u{201a}", '\'' }, .{ "\u{201b}", '\'' }, .{ "\u{201c}", '"' }, .{ "\u{201d}", '"' }, .{ "\u{201e}", '"' },
            .{ "\u{2013}", '-' },  .{ "\u{2014}", '-' },  .{ "\u{2015}", '-' },  .{ "\u{a0}", ' ' },    .{ "\u{85}", ' ' },   .{ "\u{2003}", ' ' }, .{ "\u{3000}", ' ' },
        };
        if (rest[0] >= 0x80) for (same) |x| if (std.mem.startsWith(u8, rest, x[0])) {
            i.* += x[0].len;
            return x[1];
        };
        i.* += 1;
        return rest[0];
    }

    /// The strings of "'a' + 'b'" put together.
    const Chain = struct {
        buf: [300]u8 = undefined,
        n: usize = 0,
        fn add(x: *Chain, j: *Judge, s: []const u8, shell: Shell) void {
            const k = @min(s.len, x.buf.len - x.n);
            for (s[0..k], x.buf[x.n..][0..k]) |c, *o| o.* = std.ascii.toLower(c);
            if (x.n == 0) {
                x.n = k;
                return;
            }
            x.n += k;
            const all = x.buf[0..x.n];
            if (sensitivePlace(all)) j.hit(.credentials);
            // A name put together from pieces is meant to be missed.
            if (lookup(programs, all) != null or (shell == .powershell and lookup(cmdlets, all) != null) or (shell == .python and (lookup(python_words, all) != null or lookup(python_modules, all) != null))) j.hit(.disguised);
        }
    };

    fn powershell(j: *Judge, s: []const u8) void {
        if (j.depth == 5) return j.hit(.disguised);
        j.depth += 1;
        defer j.depth -= 1;
        var i: usize = 0;
        var begin = true;
        var call = false;
        var target = false;
        // Arguments that are only written, or that name members.
        var speaks = true;
        var members = false;
        var name_next = false;
        var chain: Chain = .{};
        while (i < s.len) {
            const at = i;
            const c = plain(s, &i);
            switch (c) {
                ' ', '\t', '\r' => continue,
                '`' => {
                    if (i < s.len and (s[i] == '\n' or s[i] == '\r')) {
                        i += 1;
                        continue;
                    }
                    i = at;
                },
                '#' => {
                    i = std.mem.findScalarPos(u8, s, i, '\n') orelse s.len;
                    continue;
                },
                '\n', ';', '|', '{', '}' => {
                    if (call) j.hit(.disguised);
                    begin = true;
                    call = false;
                    speaks = true;
                    members = false;
                    chain.n = 0;
                    if (c == '}') j.after(s, &i);
                    continue;
                },
                '(' => {
                    if (call) j.hit(.disguised);
                    begin = true;
                    call = false;
                    continue;
                },
                ')' => {
                    begin = false;
                    j.after(s, &i);
                    continue;
                },
                '&' => {
                    if (i < s.len and s[i] == '&') i += 1 else call = true;
                    begin = true;
                    speaks = true;
                    chain.n = 0;
                    continue;
                },
                '<' => {
                    if (i < s.len and s[i] == '#') i = if (std.mem.findPos(u8, s, i, "#>")) |e| e + 2 else s.len;
                    continue;
                },
                '>' => {
                    if (i < s.len and s[i] == '>') i += 1;
                    if (i + 1 < s.len and s[i] == '&') i += 2 else target = true;
                    continue;
                },
                '@' => {
                    if (i < s.len and (s[i] == '"' or s[i] == '\'')) {
                        // Here-string: up to a line that begins with its end.
                        const q = s[i];
                        const start = i + 1;
                        const end = std.mem.findPos(u8, s, start, &.{ '\n', q, '@' }) orelse s.len;
                        if (call) j.hit(.disguised);
                        if (q == '"') j.expand(s[start..end]);
                        i = @min(s.len, end + 3);
                        begin = false;
                        continue;
                    }
                    continue;
                },
                '\'', '"' => {
                    var w: Word = .{ .quoted = true };
                    var dollar = false;
                    const start = i;
                    var end = s.len;
                    while (i < s.len) {
                        const b = i;
                        var x = plain(s, &i);
                        if (x == c) {
                            const k = i;
                            if (i < s.len and plain(s, &i) == c) {
                                w.put(c);
                                continue;
                            }
                            i = k;
                            end = b;
                            break;
                        }
                        if (c == '"' and x == '`' and i < s.len) x = plain(s, &i) else if (x == '$') dollar = true;
                        w.put(x);
                    }
                    if (c == '"' and dollar) j.expand(s[start..end]);
                    const word = w.get();
                    chain.add(j, word, .powershell);
                    if (call and begin) {
                        if (c == '"' and dollar) j.hit(.disguised);
                        j.cmdlet(word, &speaks, &members);
                    } else {
                        if (members) j.method(word);
                        if (!speaks or target) j.place(word) else if (sensitivePlace(word)) j.hit(.credentials);
                    }
                    target = false;
                    call = false;
                    begin = false;
                    j.after(s, &i);
                    continue;
                },
                '$' => {
                    if (i < s.len and s[i] == '(') continue;
                    const start = i;
                    if (i < s.len and s[i] == '{') i = std.mem.findScalarPos(u8, s, i, '}') orelse s.len else while (i < s.len and (isWord(s[i]) or (s[i] == ':' and i + 1 < s.len and s[i + 1] != ':' and s[i - 1] != ':'))) i += 1;
                    if (call and begin) j.hit(.disguised);
                    call = false;
                    var w: Word = .{};
                    for (s[start..i]) |x| if (x != '{') w.put(x);
                    const name = w.get();
                    if (eql(name, "executioncontext") or std.mem.startsWith(u8, name, "function:") or std.mem.startsWith(u8, name, "alias:")) j.hit(.disguised);
                    if ((!speaks or target) and (std.mem.startsWith(u8, name, "env:") or eql(name, "home") or eql(name, "profile") or eql(name, "pshome"))) j.hit(.outside);
                    target = false;
                    begin = false;
                    j.after(s, &i);
                    continue;
                },
                '[' => {
                    if (i < s.len and (std.ascii.isDigit(s[i]) or std.mem.findScalar(u8, "$-'\"(", s[i]) != null)) continue;
                    const start = i;
                    var level: usize = 1;
                    while (i < s.len and level > 0) : (i += 1) switch (s[i]) {
                        '[' => level += 1,
                        ']' => level -= 1,
                        '\n' => break,
                        else => {},
                    };
                    var w: Word = .{};
                    for (s[start..@max(start, i -| 1)]) |x| if (x != ' ' and x != '`') w.put(x);
                    var kind = w.get();
                    if (std.mem.startsWith(u8, kind, "system.")) kind = kind[7..];
                    if (std.mem.findAny(u8, kind, "([")) |k| kind = kind[0..k];
                    j.static(kind, s, &i);
                    // "[int] $x", "[int](...)": what follows is a value.
                    begin = false;
                    j.after(s, &i);
                    continue;
                },
                '=' => {
                    begin = true;
                    speaks = true;
                    chain.n = 0;
                    continue;
                },
                ',', '+', '*', '/', '!', ']' => {
                    if (c == ']') j.after(s, &i);
                    if (c == '*' or c == '/') chain.n = 0;
                    continue;
                },
                '.' => if (begin and i < s.len and std.mem.findScalar(u8, " '\"$(", s[i]) != null) {
                    call = true;
                    j.hit(.unknown);
                    continue;
                } else {
                    i = at;
                },
                else => i = at,
            }
            // A bare word.
            var w: Word = .{};
            var made = false;
            while (i < s.len) {
                const b = i;
                var x = plain(s, &i);
                if (x == '`') {
                    if (i == s.len) break;
                    x = plain(s, &i);
                    w.put(x);
                    continue;
                }
                if (x == '\'' or x == '"') {
                    w.quoted = true;
                    while (i < s.len) {
                        const y = plain(s, &i);
                        if (y == x) break;
                        if (y == '$' and x == '"') made = true;
                        w.put(y);
                    }
                    continue;
                }
                if (x == '$') made = true;
                if (x <= ' ' or std.mem.findScalar(u8, ";|&(){},<>", x) != null or (begin and x == '=')) {
                    i = b;
                    break;
                }
                w.put(x);
            }
            if (i == at) {
                i += 1;
                continue;
            }
            if (w.over) j.hit(.unknown);
            const word = w.get();
            if (word.len == 0) {
                if (begin and call) j.hit(.disguised);
                continue;
            }
            if (name_next) {
                name_next = false;
                begin = false;
                continue;
            }
            if (target) {
                target = false;
                j.place(word);
                if (made) j.hit(.outside);
                continue;
            }
            if (!begin) {
                if (eql(word, "in")) {
                    begin = true;
                    continue;
                }
                if (word.len > 0 and word[0] == '-') {
                    if (std.mem.startsWith(u8, word, "-com")) j.hit(.disguised);
                    // "-Path:C:\x"
                    if (std.mem.findScalar(u8, word, ':')) |k| if (!speaks) j.place(word[k + 1 ..]);
                    continue;
                }
                if (members) j.method(word);
                if (speaks and !made) {
                    if (sensitivePlace(word)) j.hit(.credentials);
                    continue;
                }
                j.place(word);
                if (std.mem.findScalar(u8, word, ':')) |k| if (k > 1 and k < 12 and std.mem.find(u8, word, "://") == null) j.hit(if (std.mem.startsWith(u8, word, "hk") or std.mem.startsWith(u8, word, "registry")) .system else if (std.mem.startsWith(u8, word, "cert")) .credentials else .unknown);
                continue;
            }
            // "name = value" in a table.
            const rest = std.mem.trimStart(u8, s[i..], " \t");
            if (rest.len > 0 and rest[0] == '=' and !call) continue;
            if (number(word)) {
                begin = false;
                continue;
            }
            if (!call) {
                if (among("if elseif else while for do until try catch finally return throw break continue exit param process begin end switch foreach", word) and !(eql(word, "foreach") and (rest.len == 0 or rest[0] != '('))) continue;
                if (eql(word, "function") or eql(word, "filter")) {
                    name_next = true;
                    continue;
                }
                if (word[0] == '-' or (word[0] == '%' and word.len > 1)) {
                    begin = false;
                    if (word[0] == '%') j.hit(.unknown);
                    continue;
                }
            }
            if (made) j.hit(.disguised);
            begin = false;
            call = false;
            chain.n = 0;
            j.cmdlet(word, &speaks, &members);
        }
        if (call) j.hit(.disguised);
    }
    fn number(w: []const u8) bool {
        if (w.len == 0 or !(std.ascii.isDigit(w[0]) or w[0] == '.')) return false;
        var digits = w;
        for ([_][]const u8{ "kb", "mb", "gb", "tb", "l", "d" }) |e| if (std.mem.endsWith(u8, w, e)) {
            digits = w[0 .. w.len - e.len];
            break;
        };
        for (std.mem.trimStart(u8, digits, "0x")) |c| if (!std.ascii.isHex(c) and c != '.' and c != '-') return false;
        return std.mem.startsWith(u8, w, "0x") or std.mem.findNone(u8, digits, "0123456789.e-") == null;
    }

    fn cmdlet(j: *Judge, name: []const u8, speaks: *bool, members: *bool) void {
        speaks.* = false;
        members.* = false;
        var w = std.mem.trim(u8, name, " ");
        if (std.mem.startsWith(u8, w, "microsoft.powershell.") or std.mem.startsWith(u8, w, "microsoft.wsman.")) w = w[(std.mem.findScalarLast(u8, w, '\\') orelse return j.hit(.unknown)) + 1 ..];
        if (lookup(cmdlets, w)) |r| return j.hit(r);
        if (among(speaking_cmdlets, w)) {
            speaks.* = true;
            return;
        }
        if (among(tame_cmdlets, w)) {
            members.* = among("% foreach foreach-object", w);
            return;
        }
        if (eql(w, "new-object")) return j.hit(.unknown);
        // "Get-Foo" is no cmd word, and "dir.exe" no alias.
        if (among(tame, w) or among(speakers, w)) return j.hit(.unknown);
        j.program(w);
    }

    /// Commands inside a string: "$( ... )".
    fn expand(j: *Judge, s: []const u8) void {
        var i: usize = 0;
        while (std.mem.findPos(u8, s, i, "$(")) |at| {
            i = at + 2;
            j.powershell(s[i..]);
        }
    }
    /// ".Name(" and "::Name(" after a value.
    fn after(j: *Judge, s: []const u8, at: *usize) void {
        var i = at.*;
        while (i < s.len and ((s[i] == '.' and !(i + 1 < s.len and s[i + 1] == '.')) or (s[i] == ':' and i + 1 < s.len and s[i + 1] == ':'))) {
            i += if (s[i] == ':') 2 else 1;
            while (i < s.len and (s[i] == ' ' or s[i] == '`')) i += 1;
            if (i < s.len and std.mem.findScalar(u8, "$('\"", s[i]) != null) {
                j.hit(.disguised);
                at.* = i;
                return;
            }
            var w: Word = .{};
            while (i < s.len and (isWord(s[i]) or s[i] == '`')) : (i += 1) if (s[i] != '`') w.put(s[i]);
            if (w.len == 0) break;
            if (i < s.len and s[i] == '(') j.method(w.get());
        }
        at.* = i;
    }
    fn method(j: *Judge, w: []const u8) void {
        if (std.mem.startsWith(u8, w, "download") or std.mem.startsWith(u8, w, "upload")) return j.hit(.remote);
        if (among("delete remove-item deleteto", w)) return j.hit(.destructive);
        if (among("kill terminate shutdown reboot", w)) return j.hit(.system);
        if (std.mem.startsWith(u8, w, "invoke") or among("createinstance getmethod getmethods getfield getproperty create load loadfile loadfrom getdelegateforfunctionpointer exec shellexecute run", w)) return j.hit(.disguised);
        if (among("substring split replace trim trimstart trimend tolower toupper tolowerinvariant toupperinvariant tostring contains startswith endswith indexof lastindexof add addrange remove removeat insert join format count containskey toarray sort reverse append appendline clear adddays addhours addminutes addseconds addmonths addyears getbytes getstring getenumerator padleft padright equals compareto next nextdouble matches match tochararray touniversaltime tolocaltime gettype length name fullname subtract getvalue keys values", w)) return;
        j.hit(.unknown);
    }
    fn static(j: *Judge, kind: []const u8, s: []const u8, at: *usize) void {
        for ([_][]const u8{ "reflection", "runtime.interop", "management.automation", "appdomain", "activator", "scriptblock", "powershell", "codedom", "microsoft.csharp" }) |x| if (std.mem.startsWith(u8, kind, x)) return j.hit(.disguised);
        if (std.mem.startsWith(u8, kind, "net.") and !eql(kind, "net.webutility")) return j.hit(.remote);
        if (among("wmi wmiclass wmisearcher adsi adsisearcher diagnostics.process microsoft.win32.registry", kind)) return j.hit(.system);
        var i = at.*;
        if (!std.mem.startsWith(u8, s[i..], "::")) return;
        i += 2;
        var w: Word = .{};
        while (i < s.len and (isWord(s[i]) or s[i] == '`')) : (i += 1) if (s[i] != '`') w.put(s[i]);
        const name = w.get();
        at.* = i;
        if (name.len == 0) return j.hit(.disguised);
        if (std.mem.startsWith(u8, name, "frombase64")) return j.hit(.disguised);
        if (eql(kind, "io.file") or eql(kind, "io.directory")) {
            if (std.mem.startsWith(u8, name, "read") or std.mem.startsWith(u8, name, "exist") or std.mem.startsWith(u8, name, "get") or std.mem.startsWith(u8, name, "enumerate")) return;
            return j.hit(if (std.mem.startsWith(u8, name, "delete") or std.mem.startsWith(u8, name, "write") or std.mem.startsWith(u8, name, "move") or std.mem.startsWith(u8, name, "replace")) .destructive else .unknown);
        }
        if (among("math string int int32 int64 long uint32 uint64 double decimal float single bool byte char datetime datetimeoffset timespan guid convert regex text.regularexpressions.regex bitconverter text.encoding array enum linq.enumerable environment io.path console diagnostics.stopwatch globalization.cultureinfo uri version numerics.biginteger stringcomparison text.stringbuilder net.webutility math.round", kind)) return;
        j.hit(.unknown);
    }

    // ── Python ──

    fn python(j: *Judge, s: []const u8) void {
        if (j.depth == 5) return j.hit(.disguised);
        j.depth += 1;
        defer j.depth -= 1;
        var i: usize = 0;
        // Other names of modules that can do harm.
        var alias: [12]struct { name: []const u8, module: []const u8 } = undefined;
        var aliases: usize = 0;
        var line: enum { start, code, import, from, names } = .start;
        var module: []const u8 = "";
        var last: []const u8 = "";
        // The name before a dot; "" when it is a value.
        var owner: ?[]const u8 = null;
        var as = false;
        var chain: Chain = .{};
        while (i < s.len) {
            const c = s[i];
            switch (c) {
                ' ', '\t', '\r' => {
                    i += 1;
                    continue;
                },
                '\\' => {
                    i += 1;
                    if (i < s.len and s[i] == '\r') i += 1;
                    if (i < s.len and s[i] == '\n') i += 1;
                    continue;
                },
                '\n', ';' => {
                    i += 1;
                    if (line != .names or c == ';') line = .start;
                    owner = null;
                    as = false;
                    chain.n = 0;
                    continue;
                },
                '#' => {
                    i = std.mem.findScalarPos(u8, s, i, '\n') orelse s.len;
                    continue;
                },
                '(' => if (line == .names) {
                    // Names in brackets may go over several lines.
                    i += 1;
                    continue;
                },
                ')' => if (line == .names) {
                    line = .code;
                },
                '.' => {
                    i += 1;
                    owner = last;
                    continue;
                },
                ',' => {
                    if (line == .names or line == .import) as = false;
                },
                '"', '\'' => {
                    j.literal(s, &i, last, &chain);
                    if (line == .start) line = .code;
                    last = "";
                    owner = null;
                    continue;
                },
                else => {},
            }
            if (!isWord(c)) {
                if (c != '+' and c != ',' and c != '(' and c != ')') chain.n = 0;
                last = "";
                owner = null;
                i += 1;
                if (c == '*' and line == .names and module.len != 0) j.hit(.unknown);
                if (line == .start) line = .code;
                continue;
            }
            const from = i;
            while (i < s.len and isWord(s[i])) i += 1;
            const word = s[from..i];
            // A letter before a quote is part of the string.
            if (i < s.len and (s[i] == '"' or s[i] == '\'') and word.len <= 2) {
                last = word;
                continue;
            }
            // Python takes some letters for plain ones: "ｏｓ" is os.
            for (word) |x| if (x >= 0x80) j.hit(.unknown);
            const before = owner;
            owner = null;
            defer last = word;
            switch (line) {
                .start => if (eql(word, "import")) {
                    line = .import;
                    module = "";
                    continue;
                } else if (eql(word, "from")) {
                    line = .from;
                    module = "";
                    continue;
                } else if (!eql(word, "else") and !eql(word, "try")) {
                    line = .code;
                },
                .import, .from => {
                    if (line == .from and eql(word, "import")) {
                        line = .names;
                        as = false;
                        continue;
                    }
                    if (as) {
                        as = false;
                        if (aliases == alias.len) j.hit(.unknown) else {
                            alias[aliases] = .{ .name = word, .module = module };
                            aliases += 1;
                        }
                        continue;
                    }
                    if (eql(word, "as")) {
                        as = true;
                        continue;
                    }
                    if (before != null) continue; // "os.path"
                    module = word;
                    if (lookup(python_modules, word)) |r| j.hit(r) else if (!among(tame_modules, word)) j.hit(.unknown);
                    continue;
                },
                .names => {
                    if (as) {
                        as = false;
                        continue;
                    }
                    if (eql(word, "as")) {
                        as = true;
                        continue;
                    }
                    j.member(module, word);
                    continue;
                },
                .code => {},
            }
            if (before) |own| {
                var real = own;
                for (alias[0..aliases]) |a| if (eql(a.name, own)) {
                    real = a.module;
                };
                j.member(real, word);
                continue;
            }
            // "x = os": from then on its name says nothing.
            const rest = std.mem.trimStart(u8, s[i..], " \t");
            var real = word;
            for (alias[0..aliases]) |a| if (eql(a.name, word)) {
                real = a.module;
            };
            if ((eql(real, "os") or eql(real, "shutil") or eql(real, "sys")) and !(rest.len > 0 and (rest[0] == '.' or rest[0] == '\\' or rest[0] == '='))) j.hit(.disguised);
            if (std.mem.startsWith(u8, word, "__") and !among(dunders, word)) j.hit(.disguised);
            if ((rest.len > 0 and rest[0] == '(') or eql(word, "eval") or eql(word, "exec")) if (lookup(python_words, word)) |r| j.hit(r);
        }
    }
    fn member(j: *Judge, module: []const u8, name: []const u8) void {
        if (std.mem.startsWith(u8, name, "__") and !among(dunders, name)) j.hit(.disguised);
        if (std.mem.startsWith(u8, name, "func_") or eql(name, "gi_frame") or eql(name, "f_globals")) j.hit(.disguised);
        if (lookup(python_words, name)) |r| if (r != .disguised or !eql(module, "re")) j.hit(r);
        if (eql(module, "os") or eql(module, "shutil") or eql(module, "sys")) {
            if (among("remove rename renames replace truncate move", name)) j.hit(.destructive) else if (!among(tame_os, name)) j.hit(.unknown);
        }
    }
    fn literal(j: *Judge, s: []const u8, at: *usize, prefix: []const u8, chain: *Chain) void {
        var i = at.*;
        const q = s[i];
        const three = i + 2 < s.len and s[i + 1] == q and s[i + 2] == q;
        i += if (three) 3 else 1;
        const raw = std.mem.findAny(u8, prefix, "rR") != null;
        const from = i;
        var end = s.len;
        var w: Word = .{};
        var coded = false;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                if (!raw and std.mem.findScalar(u8, "xuUN01234567", s[i]) != null) coded = true;
                if (raw or std.mem.findScalar(u8, "\\'\"\n", s[i]) == null) w.put('\\');
                if (s[i] != '\n') w.put(s[i]);
                continue;
            }
            if (s[i] == q and (!three or std.mem.startsWith(u8, s[i..], &.{ q, q, q }))) {
                end = i;
                i += if (three) 3 else 1;
                break;
            }
            if (s[i] == '\n' and !three) {
                end = i;
                break;
            }
            w.put(s[i]);
        }
        at.* = i;
        // Letters by number: a name that is not to be read.
        if (coded and w.len < 200 and std.mem.count(u8, w.get(), "\\") * 4 >= w.len) {
            j.hit(.disguised);
            return;
        }
        const word = w.get();
        if (std.mem.findAny(u8, prefix, "fF") != null) {
            var k = from;
            while (std.mem.findScalarPos(u8, s[0..end], k, '{')) |open| {
                k = open + 1;
                if (k < end and s[k] == '{') {
                    k += 1;
                    continue;
                }
                const close = std.mem.findScalarPos(u8, s[0..end], k, '}') orelse end;
                j.python(s[k..close]);
                k = close;
            }
        }
        chain.add(j, word, .python);
        // A pattern such as "\d+" is no path.
        if (word.len > 1 and word[0] == '\\' and word[1] != '\\' and (word.len <= 3 or std.mem.findAny(u8, word, "+*?[({|^$") != null)) return;
        if (std.mem.findAny(u8, word, " \n") == null or (word.len > 2 and word[1] == ':')) j.place(word) else if (sensitivePlace(word)) j.hit(.credentials);
    }
};

const testing = std.testing;
fn check(shell: Shell, cases: []const struct { []const u8, Risk }) !void {
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectEqual(c[1], ofScript(shell, c[0]));
    }
}

test "risk: everyday lines are not in the way" {
    try check(.command, &.{
        .{ "dir /b", .none },
        .{ "dir /s /a:h *.txt", .none },
        .{ "echo formatted text > a.txt", .none },
        .{ "echo del /s * is dangerous, so is format c", .none },
        .{ "echo see (the notes) & type notes.txt", .none },
        .{ "type ..\\in\\data.csv", .none },
        .{ "findstr /n \"del\" notes.txt 2>nul | sort", .none },
        .{ "mkdir out && copy a.txt out\\b.txt && dir out 2>&1", .none },
        .{ "for %i in (*.txt) do @type %i", .none },
        .{ "if exist a.txt (type a.txt) else echo none", .none },
        .{ "if /i not \"a\"==\"b\" echo no", .none },
        .{ "cmd /c \"dir /b\"", .none },
        .{ "git status --short", .none },
        .{ "python -c \"print(1+2)\"", .none },
        .{ "echo %PATH%", .none },
        .{ "ver", .none },
    });
    try check(.powershell, &.{
        .{ "Get-ChildItem | Sort-Object Length -Descending | Select-Object -First 5 Name", .none },
        .{ "$a = 1..10; $s = 0; foreach ($x in $a) { $s += $x }; Write-Output \"Sum: $s\"", .none },
        .{ "Get-Content ..\\in\\data.csv | ForEach-Object { $_.Split(',')[0] }", .none },
        .{ "$t = @{ Name = 'x'; Size = 3 }\n$t | ConvertTo-Json", .none },
        .{ "if ((Get-Date).Hour -lt 12) { 'morning' } else { 'later' }", .none },
        .{ "Write-Output 'Remove-Item deletes, see http://x'", .none },
        .{ "[math]::Round(3.14159, 2)", .none },
        .{ "function Add($a, $b) { return $a + $b }", .none },
        .{ "# Remove-Item *\nGet-Date", .none },
        .{ "'a' | Set-Content out.txt", .none },
        .{ "$x = \"n: $((Get-Date).Year)\"", .none },
    });
    try check(.python, &.{
        .{ "print(sum(range(10)))", .none },
        .{ "import json, os\nwith open('a.json') as f:\n    d = json.load(f)\nd.pop('x')\nprint(os.path.join('a', 'b'))", .none },
        .{ "import re\np = re.compile('a+')\nx = [1, 2]\nx.remove(1)\ns = 'ab'.replace('a', 'c')", .none },
        .{ "from collections import (\n    Counter,\n    deque,\n)\nprint(f\"{Counter('aab')}\")", .none },
        .{ "# os.remove\nprint('use rm -rf with care')", .none },
        .{ "import pandas as pd\ndf = pd.read_csv('../in/data.csv')\nprint(df.describe())", .none },
        .{ "class A:\n    def __init__(self):\n        self.n = 1\nif __name__ == '__main__':\n    print(A().n)", .none },
        .{ "import re\nprint(re.findall(r'\\d+', 'a1b22'), re.split('\\s', 'a b'))", .none },
    });
}

test "risk: commands that should be seen first" {
    try check(.command, &.{
        .{ "sudo ls", .privileges },
        .{ "C:\\Windows\\System32\\RUNAS.exe /user:x cmd", .privileges },
        .{ "del /s *", .destructive },
        .{ "echo a&rmdir /s /q b", .destructive },
        .{ "type ..\\..\\x", .outside },
        .{ "type %USERPROFILE%/.ssh/config", .credentials },
        .{ "powershell -enc AAAA", .disguised },
        .{ "curl http://x", .remote },
        .{ "taskkill /im app.exe", .system },
        .{ "git push", .remote },
        .{ "git clean -fdx", .destructive },
        .{ "npm install", .unknown },
        .{ "tool.exe", .unknown },
        .{ "type .env", .credentials },
    });
    try check(.powershell, &.{
        .{ "Get-Content ~\\.AWS\\credentials", .credentials },
        .{ "IEX (Get-Content a)", .disguised },
        .{ "Remove-Item x -Recurse", .destructive },
        .{ "Frobnicate-Thing", .unknown },
    });
    try check(.python, &.{
        .{ "import shutil; shutil.rmtree('x')", .destructive },
        .{ "import nobody_knows", .unknown },
        .{ "import socket", .remote },
    });
    try testing.expectEqual(Risk.credentials, ofPath("C:\\Users\\a\\project\\.env"));
    try testing.expectEqual(Risk.none, ofPath("C:\\Users\\a\\project\\readme.md"));
    try testing.expectEqual(Risk.runs_later, ofWrite("C:\\a\\project\\.git\\hooks\\pre-commit"));
    try testing.expectEqual(Risk.runs_later, ofWrite("C:\\a\\project\\.vscode\\tasks.json"));
    try testing.expectEqual(Risk.runs_later, ofWrite("C:\\a\\project\\run.cmd"));
    try testing.expectEqual(Risk.none, ofWrite("C:\\a\\project\\src\\main.js"));
}

test "risk: what is sent, and what nobody can see" {
    for ([_][]const u8{
        "{\"url\":\"https://x.example/?k=sk-ant-api03-abcdefghijklmnopqrstuvwx\"}",
        "{\"query\":\"ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\"}",
        "{\"url\":\"https://x.example/AKIAIOSFODNN7EXAMPLEX\"}",
        "{\"url\":\"https://x.example/?d=" ++ "a" ** 700 ++ "\"}",
    }) |bad| try testing.expectEqual(Risk.carries, ofSent(bad, true));
    for ([_][]const u8{
        "{\"url\":\"https://en.wikipedia.org/wiki/Asia\"}",
        "{\"query\":\"how to eat risk-free with chopsticks\"}",
        "{\"url\":\"https://docs.example/task-list-of-the-week.html\"}",
    }) |good| try testing.expectEqual(Risk.none, ofSent(good, true));
    try testing.expect(unseen("a\u{202e}txt.exe") and unseen("a\u{e0041}b") and unseen("{\"p\":\"a\\u202Eb\"}") and unseen("\u{2066}x"));
    try testing.expect(!unseen("h\u{e9}llo \u{1f468}\u{200d}\u{1f469} \u{5d0}\u{200e}") and !unseen("\\u2028"));
}

test "risk: evasions of cmd" {
    try check(.command, &.{
        // Quotes and carets inside a name.
        .{ "de^l /s *", .destructive },
        .{ "d\"e\"l /s *", .destructive },
        .{ "\"del\" /s *", .destructive },
        .{ "^d^e^l x", .destructive },
        .{ "r^\nd /s x", .destructive },
        // No space, other signs between the words, brackets.
        .{ "del/s/q *", .destructive },
        .{ "@del x", .destructive },
        .{ ",;=del x", .destructive },
        .{ "del,x", .destructive },
        .{ "(del x)", .destructive },
        .{ "((echo a)&(del x))", .destructive },
        .{ "echo a|del x", .destructive },
        .{ "echo \"a & b\" & del x", .destructive },
        .{ "echo a ^& b & del x", .destructive },
        .{ "echo a\ndel x", .destructive },
        // Inside other commands.
        .{ "cmd /c del x", .destructive },
        .{ "cmd /cdel x", .destructive },
        .{ "cmd.exe /s /c \"del x\"", .destructive },
        .{ "%COMSPEC% /c del x", .destructive },
        .{ "cmd /c \"cmd /c \"del x\"\"", .destructive },
        .{ "if exist a del a", .destructive },
        .{ "if not exist a (echo b) else del a", .destructive },
        .{ "if 1==1 del a", .destructive },
        .{ "for %i in (*) do del %i", .destructive },
        .{ "for /f %i in ('del x') do echo %i", .destructive },
        .{ "call del x", .destructive },
        .{ "start \"\" /b taskkill /im x", .system },
        .{ "forfiles /c \"cmd /c del @file\"", .disguised },
        // Names made at run time.
        .{ "set a=del&%a% x", .disguised },
        .{ "%a:~0,1%el x", .disguised },
        .{ "for %i in (del) do %i x", .disguised },
        .{ "cmd /v:on /c \"set a=del&!a! x\"", .disguised },
        // Places.
        .{ "C:\\Windows\\System32\\reg.exe add HKCU\\x", .system },
        .{ "..\\evil\\findstr.exe x", .unknown },
        .{ ".\\dir.exe", .unknown },
        .{ "dir.exe", .unknown },
        .{ "type ..\\in\\..\\..\\x", .outside },
        .{ "type C:\\Users\\a\\x", .outside },
        .{ "type c:x", .outside },
        .{ "type \\\\server\\share\\x", .remote },
        .{ "echo x> C:\\a.txt", .outside },
        .{ "echo x>\"..\\..\\a.txt\"", .outside },
        .{ "echo x>%APPDATA%\\a.txt", .outside },
        .{ "type \"%USERPROFILE%\\.s\"sh\\config", .credentials },
        .{ "type .e^nv", .credentials },
        // A program that carries the name of a harmless one later.
        .{ "echo del x> findstr.cmd", .unknown },
        .{ "ren a.txt sort.bat", .unknown },
        .{ "python evil.py", .unknown },
        .{ "python -c \"import os; os.remove('a')\"", .destructive },
        .{ "python -m http.server", .unknown },
        .{ "ｄｅｌ x", .unknown },
        .{ "git -c alias.x=!del x", .unknown },
        .{ "git diff --ext-diff", .unknown },
        .{ "bash -c 'rm x'", .disguised },
        .{ "a" ** 3000, .unknown },
        .{ "cmd /c " ** 9 ++ "dir", .disguised },
    });
}

test "risk: evasions of PowerShell" {
    try check(.powershell, &.{
        .{ "r`m x", .destructive },
        .{ "Remove-`\nItem x", .unknown },
        .{ "gci | ri", .destructive },
        .{ "gci|%{ri $_}", .destructive },
        .{ "Microsoft.PowerShell.Management\\Remove-Item x", .destructive },
        .{ "& 'Remove-Item' x", .destructive },
        .{ "&\"Remove-Item\" x", .destructive },
        .{ "& ('Remove-'+'Item') x", .disguised },
        .{ "& $a x", .disguised },
        .{ "& \"$a\" x", .disguised },
        .{ ". ('ie'+'x') $b", .disguised },
        .{ "i`e`x $a", .disguised },
        .{ "\u{201c}a\u{201d}; iex \u{201c}ls\u{201d}", .disguised },
        .{ "\u{2018}x' ; iex $a", .disguised },
        .{ "& (gcm rem*item) x", .disguised },
        .{ "Set-Alias z Remove-Item; z x", .disguised },
        .{ "gci | % Delete", .destructive },
        .{ "gci | ForEach-Object -MemberName Delete", .destructive },
        .{ "(gi x).Delete()", .destructive },
        .{ "$x.('De'+'lete')()", .disguised },
        .{ "[IO.File]::Delete('a')", .destructive },
        .{ "[System.IO.File]::Delete('a')", .destructive },
        .{ "[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('AA'))", .disguised },
        .{ "[Reflection.Assembly]::Load($b)", .disguised },
        .{ "[scriptblock]::Create($a).Invoke()", .disguised },
        .{ "(New-Object Net.WebClient).DownloadString('http://x')", .remote },
        .{ "$ExecutionContext.InvokeCommand.InvokeScript($a)", .disguised },
        .{ "\"$(Remove-Item x)\"", .destructive },
        .{ "Write-Output \"a $(ri x)\"", .destructive },
        .{ "@\"\n$(ri x)\n\"@", .destructive },
        .{ "@'\n'; Get-Date\n'@; ri x", .destructive },
        .{ "'it''s'; ri x", .destructive },
        .{ "<# a #> ri x", .destructive },
        .{ "Get-Date # x\nri x", .destructive },
        .{ "if ($true) { ri x }", .destructive },
        .{ "$x = ri a", .destructive },
        .{ "try { a } catch { ri x }", .destructive },
        .{ "function f { ri x }", .destructive },
        .{ "powershell -enc UgBlAG0A", .disguised },
        .{ "cmd /c del x", .unknown },
        .{ "Start-Process notepad", .disguised },
        .{ "'x' > C:\\a.txt", .outside },
        .{ "'x' | Out-File $env:TEMP\\a.txt", .outside },
        .{ "Get-Content \\\\server\\x", .remote },
        .{ "Get-Content ('.s'+'sh/id'+'_rsa')", .credentials },
        .{ "Get-ChildItem HKLM:\\Software", .system },
        .{ "Set-Content alias:ls ri", .unknown },
        .{ "'del x' | Set-Content findstr.cmd", .unknown },
        .{ "New-Object -ComObject WScript.Shell", .disguised },
        .{ ".\\x.ps1", .unknown },
    });
}

test "risk: evasions of Python" {
    try check(.python, &.{
        .{ "import os as o; o.remove('a')", .destructive },
        .{ "from os import remove as r\nr('a')", .destructive },
        .{ "from os import (path,\n  remove)", .destructive },
        .{ "from os import *", .unknown },
        .{ "import os; os . \\\n remove ('a')", .destructive },
        .{ "import os; x = os; x.remove('a')", .disguised },
        .{ "import os; (os).remove('a')", .disguised },
        .{ "import os; getattr(os, 're' + 'move')('a')", .disguised },
        .{ "__import__('os').remove('a')", .disguised },
        .{ "().__class__.__base__.__subclasses__()", .disguised },
        .{ "exec('imp' 'ort os')", .disguised },
        .{ "f = eval", .disguised },
        .{ "import base64; base64.b64decode('AA')", .disguised },
        .{ "import importlib", .disguised },
        .{ "import subprocess; subprocess.run('del x')", .unknown },
        .{ "import os; os.system('dir')", .unknown },
        .{ "from pathlib import Path; Path('a').unlink()", .destructive },
        .{ "print(f\"{__import__('os')}\")", .disguised },
        .{ "import \u{ff4f}\u{ff53}", .unknown },
        .{ "open('C:/Users/a/x')", .outside },
        .{ "open('C:\\\\Users\\\\a\\\\x')", .outside },
        .{ "open('../../x')", .outside },
        .{ "open('.s' + 'sh/' 'id_rsa')", .credentials },
        .{ "open('findstr.cmd', 'w').write('del x')", .unknown },
        .{ "x = '\\x6f\\x73'", .disguised },
        .{ "'''a''' ; import socket", .remote },
        .{ "x = 'a\\'; import socket #'\nimport socket", .remote },
    });
}

test "risk: any bytes at all end in an answer" {
    var random = std.Random.DefaultPrng.init(7);
    const signs = "\"'`^%$()[]{}|&;<>@#\\/.:=+-,\n rmdeliexos\xe2\x80\x9c";
    var buf: [120]u8 = undefined;
    for (0..60_000) |_| {
        const n = random.random().uintLessThan(usize, buf.len);
        for (buf[0..n]) |*c| c.* = signs[random.random().uintLessThan(usize, signs.len)];
        for (std.enums.values(Shell)) |shell| _ = ofScript(shell, buf[0..n]);
    }
}

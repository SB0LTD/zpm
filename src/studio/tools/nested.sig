//! PowerShell that a command line, or another PowerShell, starts in the
//! container.
//!
//! By itself Windows PowerShell waits in a way for which COM must be there
//! (its STA mode). In a container it is not, and PowerShell ends with an
//! "Unspecified error" before it reads a line. With -MTA it runs. It also
//! looks at every folder above the current one and, refused, begins in C:\;
//! and `Write-Host` asks the console for colors, which is refused too.
//! `rewrite` adds -MTA wherever a line of cmd calls PowerShell and has it
//! read `start` first, which sets the rest right. Within PowerShell `start`
//! does the same with a function. What starts PowerShell in another way (a
//! .bat file, Python) still meets the error: `crashed` knows it.
const std = @import("std");

/// The files in the `in` folder of a workspace, which a program cannot change.
pub const files = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "~start.ps1", .text = start },
    .{ .name = "~file.ps1", .text = file },
};

/// HOME is the run's own folder (sandbox.sig). A drive rooted there has no
/// folder above it that could be refused.
pub const start =
    \\$null = New-PSDrive -Name work -PSProvider FileSystem -Root $env:HOME -Scope Global -ErrorAction SilentlyContinue
    \\Set-Variable -Name '~in' -Value $PSScriptRoot -Scope Global
    \\$private:here = [Environment]::CurrentDirectory
    \\if (($private:here + '\').StartsWith($env:HOME + '\', 'OrdinalIgnoreCase')) { Set-Location ('work:\' + $private:here.Substring($env:HOME.Length).TrimStart('\')) } else { Set-Location 'work:\' }
    \\function global:Write-Host {
    \\  param([Parameter(Position = 0, ValueFromPipeline = $true, ValueFromRemainingArguments = $true)] $Object, [switch] $NoNewline, $Separator = ' ', $ForegroundColor, $BackgroundColor)
    \\  process {
    \\    $text = @(foreach ($x in $Object) { if ($null -ne $x) { $x.ToString() } }) -join $Separator
    \\    if ($NoNewline) { $Host.UI.Write($text) } else { $Host.UI.WriteLine($text) }
    \\  }
    \\}
    \\function global:~nested {
    \\  param($program, $given, $piped, $has)
    \\  $init = ". '" + ${global:~in} + "\~start.ps1';"
    \\  # (a block goes there as its text; -args for it is not known here)
    \\  if (@($given | Where-Object { $_ -is [scriptblock] }).Count) {
    \\    $given = @($given | Where-Object { [string] $_ -notmatch '^[-/][sm]ta$' })
    \\    if ($has) { $piped | & $program -MTA @given } else { & $program -MTA @given }
    \\    return
    \\  }
    \\  $all = New-Object Collections.ArrayList
    \\  $all.Add('-MTA') | Out-Null
    \\  $i = 0; $found = $false
    \\  while ($i -lt $given.Count) {
    \\    $x = $given[$i]
    \\    $t = [string] $x
    \\    if ($t -match '^[-/][sm]ta$') { $i++; continue }
    \\    if ($t -match '^[-/](c|co|com|comm|comma|comman|command)$') {
    \\      if ($i + 1 -lt $given.Count -and [string] $given[$i + 1] -ne '-') { $all.AddRange(@($x, $init)) } else { $all.Add($x) | Out-Null }
    \\      $i++; $found = $true; break
    \\    }
    \\    if ($t -match '^[-/](f|fi|fil|file)$') { $all.AddRange(@($x, (${global:~in} + '\~file.ps1'))); $i++; $found = $true; break }
    \\    if ($t -match '^[-/](e|ec|en\w*)$') { $found = $true; break }
    \\    if ($t -match '^[-/]') {
    \\      $all.Add($x) | Out-Null; $i++
    \\      if ($t -match '^[-/](ex\w*|ep|o\w*|if|in\w*|w\w*|v\w*|ps\w*|config\w*)$' -and $i -lt $given.Count) { $all.Add($given[$i]) | Out-Null; $i++ }
    \\      continue
    \\    }
    \\    $all.AddRange(@('-Command', $init)); $found = $true; break
    \\  }
    \\  while ($i -lt $given.Count) { $all.Add($given[$i]) | Out-Null; $i++ }
    \\  $list = $all.ToArray()
    \\  if ($has) { $piped | & $program @list } else { & $program @list }
    \\}
    \\function global:powershell { ~nested "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" $args @($input) $MyInvocation.ExpectingInput }
    \\Set-Item 'function:global:powershell.exe' $function:powershell
    \\
;
/// What -File names, run after `start`, with its own arguments.
pub const file =
    \\. "$PSScriptRoot\~start.ps1"
    \\$private:path = [IO.Path]::Combine([Environment]::CurrentDirectory, [string] $args[0])
    \\if (-not [IO.File]::Exists($private:path)) { [Console]::Error.WriteLine("There is no script $($args[0])."); exit 1 }
    \\$private:rest = @($args | Select-Object -Skip 1)
    \\$global:LASTEXITCODE = 0
    \\& $private:path @rest
    \\exit $LASTEXITCODE
    \\
;

/// Whether an output is that of the PowerShell which did not begin.
pub fn crashed(code: u32, errors: []const u8) bool {
    return code == 0xe0434352 or (std.mem.find(u8, errors, "0x80004005 (E_FAIL)") != null and std.mem.find(u8, errors, "WaitHandle.WaitOneNative") != null);
}
pub const advice = "Windows PowerShell ends like this here when it is started without -MTA. Use run_powershell, or start it as powershell -MTA.";

/// Whether a word of a command line calls Windows PowerShell.
pub fn isShell(word: []const u8) bool {
    const name = if (std.mem.findScalarLast(u8, word, '\\')) |k| word[k + 1 ..] else word;
    return std.ascii.eqlIgnoreCase(name, "powershell") or std.ascii.eqlIgnoreCase(name, "powershell.exe");
}

pub const Put = struct { read: usize, written: usize };

/// What stands after the word `powershell`, up to where its own command or
/// file begins, with what is to be added; null when `out` has no room.
pub fn rewrite(rest: []const u8, folder: []const u8, out: []u8) ?Put {
    var w: std.Io.Writer = .fixed(out);
    const read = add(&w, rest, folder) catch return null;
    return .{ .read = read, .written = w.end };
}

fn add(w: *std.Io.Writer, rest: []const u8, folder: []const u8) std.Io.Writer.Error!usize {
    try w.writeAll(" -MTA");
    var i: usize = 0;
    while (true) {
        const from = i;
        while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) i += 1;
        // Alone it reads what is piped to it.
        if (i == rest.len or std.mem.findScalar(u8, "&|<>)", rest[i]) != null) return from;
        const at = i;
        i = tokenEnd(rest, i);
        const option = rest[at..i];
        if (option[0] != '-' and option[0] != '/') {
            try w.print(" -Command \". '{s}\\{s}';\"", .{ folder, files[0].name });
            return from;
        }
        const name = option[1..];
        if (is(name, "mta", 2) or is(name, "sta", 1)) continue;
        try w.print(" {s}", .{option});
        if (is(name, "command", 1)) {
            var k = i;
            while (k < rest.len and (rest[k] == ' ' or rest[k] == '\t')) k += 1;
            const next = rest[k..tokenEnd(rest, k)];
            if (next.len > 0 and !std.mem.eql(u8, next, "-")) try w.print(" \". '{s}\\{s}';\"", .{ folder, files[0].name });
            return i;
        }
        if (is(name, "file", 1)) {
            try w.print(" \"{s}\\{s}\"", .{ folder, files[1].name });
            return i;
        }
        if (is(name, "ep", 2) or is(name, "ec", 2) or is(name, "executionpolicy", 2) or is(name, "outputformat", 1) or is(name, "if", 2) or is(name, "inputformat", 3) or is(name, "windowstyle", 1) or is(name, "version", 1) or is(name, "psconsolefile", 1) or is(name, "configurationname", 4) or is(name, "encodedcommand", 1)) {
            while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) i += 1;
            const value = i;
            i = tokenEnd(rest, i);
            try w.print(" {s}", .{rest[value..i]});
            // (its text can not be added to)
            if (is(name, "ec", 2) or is(name, "encodedcommand", 1)) return i;
        }
    }
}

/// Whether `name` is `whole`, or as much of its beginning as PowerShell asks.
fn is(name: []const u8, whole: []const u8, least: usize) bool {
    return name.len >= least and name.len <= whole.len and std.ascii.eqlIgnoreCase(name, whole[0..name.len]);
}

fn tokenEnd(s: []const u8, from: usize) usize {
    var i = from;
    var quoted = false;
    while (i < s.len) : (i += 1) {
        if (s[i] == '"') quoted = !quoted;
        if (!quoted and std.mem.findScalar(u8, " \t&|<>)", s[i]) != null) break;
    }
    return i;
}

const testing = std.testing;

test "nested: what PowerShell is given is added to, and never changed" {
    var out: [400]u8 = undefined;
    const init = "\". 'P\\~start.ps1';\"";
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ " -Command \"1+1\"", " -MTA -Command " ++ init, " \"1+1\"" },
        .{ " -NoProfile -ExecutionPolicy Bypass -c dir", " -MTA -NoProfile -ExecutionPolicy Bypass -c " ++ init, " dir" },
        .{ " -ep \"Bypass\" -File a.ps1 -n 2", " -MTA -ep \"Bypass\" -File \"P\\~file.ps1\"", " a.ps1 -n 2" },
        .{ " Get-Date", " -MTA -Command " ++ init, " Get-Date" },
        .{ " \"Get-Date\" & echo x", " -MTA -Command " ++ init, " \"Get-Date\" & echo x" },
        .{ " -STA -NoLogo -mta -Command 1", " -MTA -NoLogo -Command " ++ init, " 1" },
        .{ " -Command -", " -MTA -Command", " -" },
        .{ " -enc AAAA & echo", " -MTA -enc AAAA", " & echo" },
        .{ " | findstr x", " -MTA", " | findstr x" },
        .{ "", " -MTA", "" },
    }) |x| {
        const put = rewrite(x[0], "P", &out).?;
        try testing.expectEqualStrings(x[1], out[0..put.written]);
        try testing.expectEqualStrings(x[2], x[0][put.read..]);
    }
    try testing.expect(rewrite(" -Command 1", "P", out[0..12]) == null);
    for ([_][]const u8{ "powershell", "PowerShell.exe", "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe" }) |x| try testing.expect(isShell(x));
    for ([_][]const u8{ "powershell_ise", "pwsh", "powershell.txt", "" }) |x| try testing.expect(!isShell(x));
}

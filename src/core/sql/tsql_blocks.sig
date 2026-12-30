//! Where a T-SQL statement ends (Layer 0, tsql lane).
//!
//! T-SQL needs no terminator, so passing over a statement (the branch IF
//! does not take, the body a WHILE leaves, a CATCH nobody needs) means
//! knowing which words begin the next one and which belong to this one.
const lexer = @import("tsql_lexer.sig");
const Lexer = lexer.Lexer;
const Token = lexer.Token;

pub const Error = lexer.Error || error{StatementTooDeep};
const max_depth = 64;

/// The whole batch, before any of it runs: tokens and blocks.
pub fn check(lx: *Lexer) Error!void {
    while (true) {
        while (try lx.takeSymbol(";")) {}
        if ((try lx.peek()).kind == .eof) return;
        try skipStatement(lx, 0);
    }
}

pub fn skipStatement(lx: *Lexer, depth: usize) Error!void {
    if (depth == max_depth) return error.StatementTooDeep;
    const src = lx.source;
    while (try lx.takeSymbol(";")) {}
    const token = try lx.peek();
    if (token.kind == .eof or token.is(src, "END") or token.is(src, "ELSE")) return error.Syntax;
    if (token.is(src, "BEGIN") and !beginsTransaction(src, try lx.second())) {
        _ = try lx.next();
        if (try lx.take("TRY")) {
            try skipBlock(lx, "TRY", depth);
            try enterCatch(lx);
            return skipBlock(lx, "CATCH", depth);
        }
        return skipBlock(lx, "", depth);
    }
    if (token.is(src, "IF")) {
        _ = try lx.next();
        try skipCondition(lx);
        try skipStatement(lx, depth + 1);
        if (try takeElse(lx)) try skipStatement(lx, depth + 1);
        return;
    }
    if (token.is(src, "WHILE")) {
        _ = try lx.next();
        try skipCondition(lx);
        return skipStatement(lx, depth + 1);
    }
    return skipSimple(lx);
}

pub fn beginsTransaction(src: []const u8, second: Token) bool {
    for ([_][]const u8{ "TRAN", "TRANSACTION", "DISTRIBUTED" }) |word| if (second.is(src, word)) return true;
    return false;
}

/// From inside a block to after its END, and TRY or CATCH after that.
pub fn skipBlock(lx: *Lexer, word: []const u8, depth: usize) Error!void {
    while (true) {
        while (try lx.takeSymbol(";")) {}
        if (try lx.take("END")) {
            if (word.len != 0) try lx.expect(word);
            return;
        }
        try skipStatement(lx, depth + 1);
    }
}

/// BEGIN CATCH, right after an END TRY.
pub fn enterCatch(lx: *Lexer) Error!void {
    while (try lx.takeSymbol(";")) {}
    try lx.expect("BEGIN");
    try lx.expect("CATCH");
}

/// ELSE, a semicolon before it allowed.
pub fn takeElse(lx: *Lexer) Error!bool {
    var look = lx.*;
    while (try look.takeSymbol(";")) {}
    if (!try look.take("ELSE")) return false;
    lx.* = look;
    return true;
}

/// Over the condition of IF or WHILE, to the statement after it.
pub fn skipCondition(lx: *Lexer) Error!void {
    const src = lx.source;
    var cases: usize = 0;
    var after_dot = false;
    while (true) {
        const token = try lx.peek();
        if (token.kind == .eof or token.symbol(src, ";")) return error.Syntax;
        if (token.kind == .word and !after_dot) {
            if (token.is(src, "CASE")) {
                cases += 1;
            } else if (cases != 0) {
                if (token.is(src, "END")) cases -= 1;
            } else if (lexer.isStarter(token.text(src))) return;
        }
        _ = try lx.next();
        if (token.symbol(src, "(")) _ = try lx.skipGroup();
        after_dot = token.symbol(src, ".");
    }
}

fn any(token: Token, src: []const u8, comptime words: []const []const u8) bool {
    inline for (words) |word| if (token.is(src, word)) return true;
    return false;
}

fn skipSimple(lx: *Lexer) Error!void {
    const src = lx.source;
    var verb = try lx.next();
    if (verb.symbol(src, "(")) _ = try lx.skipGroup();
    if (verb.is(src, "MERGE")) return skipToSemicolon(lx);
    const creating = verb.is(src, "CREATE");
    const altering = verb.is(src, "ALTER");
    if (creating or altering) {
        var look = lx.*;
        if (try look.take("OR")) try look.expect("ALTER");
        const what = try look.next();
        // Their text is the rest of the batch.
        if (any(what, src, &.{ "VIEW", "PROC", "PROCEDURE", "FUNCTION", "TRIGGER" })) {
            lx.position = src.len;
            return;
        }
    }
    const granting = any(verb, src, &.{ "GRANT", "REVOKE", "DENY" });
    var on_seen = false;
    // One word that begins a statement belongs to this one: the query of an
    // INSERT, the SET of an UPDATE, the action of an ALTER, the statement
    // after WITH.
    var one_more = any(verb, src, &.{ "INSERT", "UPDATE", "ALTER", "WITH" });
    var cases: usize = 0;
    var previous = verb;
    while (true) {
        const token = try lx.peek();
        if (token.kind == .eof or token.symbol(src, ";")) return;
        if (token.kind == .word and !previous.symbol(src, ".")) {
            if (token.is(src, "ON") or token.is(src, "TO")) on_seen = true;
            // Nothing of this statement can follow these.
            if (any(token, src, &.{ "VALUES", "ADD", "REBUILD", "CHECK", "NOCHECK", "RESTART", "INCREMENT" })) one_more = false;
            if (token.is(src, "CASE")) {
                cases += 1;
            } else if (cases != 0) {
                if (token.is(src, "END")) cases -= 1;
            } else if (lexer.isStarter(token.text(src))) {
                if (token.is(src, "END") or token.is(src, "ELSE")) return;
                const continues = (token.is(src, "SELECT") and any(previous, src, &.{ "UNION", "ALL", "EXCEPT", "INTERSECT", "FOR" })) or
                    // ON DELETE SET NULL ON UPDATE CASCADE.
                    (any(token, src, &.{ "DELETE", "UPDATE" }) and any(previous, src, &.{"ON"})) or
                    (token.is(src, "SET") and any(previous, src, &.{ "DELETE", "UPDATE" }) and on_seen) or
                    (token.is(src, "IF") and any(verb, src, &.{ "DROP", "ALTER" }) and (try lx.second()).is(src, "EXISTS")) or
                    (granting and !on_seen) or
                    // An alias in the words of a statement.
                    (any(previous, src, &.{"AS"}) and !creating);
                if (!continues) {
                    if (!one_more) return;
                    one_more = false;
                    if (verb.is(src, "WITH")) {
                        verb = token;
                        if (verb.is(src, "MERGE")) return skipToSemicolon(lx);
                        one_more = any(verb, src, &.{ "INSERT", "UPDATE" });
                    }
                }
            }
        }
        _ = try lx.next();
        if (token.symbol(src, "(")) _ = try lx.skipGroup();
        previous = token;
    }
}

/// MERGE has to end with one.
fn skipToSemicolon(lx: *Lexer) Error!void {
    while (true) {
        const token = try lx.peek();
        if (token.kind == .eof or token.symbol(lx.source, ";")) return;
        _ = try lx.next();
    }
}

//! PostgreSQL 18's keyword list (src/include/parser/kwlist.h) for
//! pg_get_keywords(): each word under its category letter, U unreserved,
//! C unreserved but no function or type name, T reserved but a function or
//! type name, R reserved; a lower-case letter marks a word that needs AS as
//! a column label.

pub const words = [_][]const u8{
    "Uabort", "Uabsent", "Uabsolute", "Uaccess", "Uaction", "Uadd", "Uadmin", "Uafter", "Uaggregate", "Rall",
    "Ualso", "Ualter", "Ualways", "Ranalyse", "Ranalyze", "Rand", "Rany", "rarray", "ras", "Rasc",
    "Uasensitive", "Uassertion", "Uassignment", "Rasymmetric", "Uat", "Uatomic", "Uattach", "Uattribute",
    "Tauthorization", "Ubackward", "Ubefore", "Ubegin", "Cbetween", "Cbigint", "Tbinary", "Cbit", "Cboolean",
    "Rboth", "Ubreadth", "Uby", "Ucache", "Ucall", "Ucalled", "Ucascade", "Ucascaded", "Rcase", "Rcast",
    "Ucatalog", "Uchain", "cchar", "ccharacter", "Ucharacteristics", "Rcheck", "Ucheckpoint", "Uclass",
    "Uclose", "Ucluster", "Ccoalesce", "Rcollate", "Tcollation", "Rcolumn", "Ucolumns", "Ucomment",
    "Ucomments", "Ucommit", "Ucommitted", "Ucompression", "Tconcurrently", "Uconditional", "Uconfiguration",
    "Uconflict", "Uconnection", "Rconstraint", "Uconstraints", "Ucontent", "Ucontinue", "Uconversion",
    "Ucopy", "Ucost", "rcreate", "Tcross", "Ucsv", "Ucube", "Ucurrent", "Rcurrent_catalog", "Rcurrent_date",
    "Rcurrent_role", "Tcurrent_schema", "Rcurrent_time", "Rcurrent_timestamp", "Rcurrent_user", "Ucursor",
    "Ucycle", "Udata", "Udatabase", "uday", "Udeallocate", "Cdec", "Cdecimal", "Udeclare", "Rdefault",
    "Udefaults", "Rdeferrable", "Udeferred", "Udefiner", "Udelete", "Udelimiter", "Udelimiters", "Udepends",
    "Udepth", "Rdesc", "Udetach", "Udictionary", "Udisable", "Udiscard", "Rdistinct", "Rdo", "Udocument",
    "Udomain", "Udouble", "Udrop", "Ueach", "Relse", "Uempty", "Uenable", "Uencoding", "Uencrypted", "Rend",
    "Uenforced", "Uenum", "Uerror", "Uescape", "Uevent", "rexcept", "Uexclude", "Uexcluding", "Uexclusive",
    "Uexecute", "Cexists", "Uexplain", "Uexpression", "Uextension", "Uexternal", "Cextract", "Rfalse",
    "Ufamily", "rfetch", "ufilter", "Ufinalize", "Ufirst", "Cfloat", "Ufollowing", "rfor", "Uforce",
    "Rforeign", "Uformat", "Uforward", "Tfreeze", "rfrom", "Tfull", "Ufunction", "Ufunctions", "Ugenerated",
    "Uglobal", "rgrant", "Ugranted", "Cgreatest", "rgroup", "Cgrouping", "Ugroups", "Uhandler", "rhaving",
    "Uheader", "Uhold", "uhour", "Uidentity", "Uif", "Tilike", "Uimmediate", "Uimmutable", "Uimplicit",
    "Uimport", "Rin", "Uinclude", "Uincluding", "Uincrement", "Uindent", "Uindex", "Uindexes", "Uinherit",
    "Uinherits", "Rinitially", "Uinline", "Tinner", "Cinout", "Uinput", "Uinsensitive", "Uinsert", "Uinstead",
    "Cint", "Cinteger", "rintersect", "Cinterval", "rinto", "Uinvoker", "Tis", "tisnull", "Uisolation",
    "Tjoin", "Cjson", "Cjson_array", "Cjson_arrayagg", "Cjson_exists", "Cjson_object", "Cjson_objectagg",
    "Cjson_query", "Cjson_scalar", "Cjson_serialize", "Cjson_table", "Cjson_value", "Ukeep", "Ukey", "Ukeys",
    "Ulabel", "Ulanguage", "Ularge", "Ulast", "Rlateral", "Rleading", "Uleakproof", "Cleast", "Tleft",
    "Ulevel", "Tlike", "rlimit", "Ulisten", "Uload", "Ulocal", "Rlocaltime", "Rlocaltimestamp", "Ulocation",
    "Ulock", "Ulocked", "Ulogged", "Umapping", "Umatch", "Umatched", "Umaterialized", "Umaxvalue", "Umerge",
    "Cmerge_action", "Umethod", "uminute", "Uminvalue", "Umode", "umonth", "Umove", "Uname", "Unames",
    "Cnational", "Tnatural", "Cnchar", "Unested", "Unew", "Unext", "Unfc", "Unfd", "Unfkc", "Unfkd", "Uno",
    "Cnone", "Cnormalize", "Unormalized", "Rnot", "Unothing", "Unotify", "tnotnull", "Unowait", "Rnull",
    "Cnullif", "Unulls", "Cnumeric", "Uobject", "Uobjects", "Uof", "Uoff", "roffset", "Uoids", "Uold",
    "Uomit", "ron", "Ronly", "Uoperator", "Uoption", "Uoptions", "Ror", "rorder", "Uordinality", "Uothers",
    "Cout", "Touter", "uover", "toverlaps", "Coverlay", "Uoverriding", "Uowned", "Uowner", "Uparallel",
    "Uparameter", "Uparser", "Upartial", "Upartition", "Upassing", "Upassword", "Upath", "Uperiod",
    "Rplacing", "Uplan", "Uplans", "Upolicy", "Cposition", "Upreceding", "cprecision", "Uprepare",
    "Uprepared", "Upreserve", "Rprimary", "Uprior", "Uprivileges", "Uprocedural", "Uprocedure", "Uprocedures",
    "Uprogram", "Upublication", "Uquote", "Uquotes", "Urange", "Uread", "Creal", "Ureassign", "Urecursive",
    "Uref", "Rreferences", "Ureferencing", "Urefresh", "Ureindex", "Urelative", "Urelease", "Urename",
    "Urepeatable", "Ureplace", "Ureplica", "Ureset", "Urestart", "Urestrict", "Ureturn", "rreturning",
    "Ureturns", "Urevoke", "Tright", "Urole", "Urollback", "Urollup", "Uroutine", "Uroutines", "Crow",
    "Urows", "Urule", "Usavepoint", "Uscalar", "Uschema", "Uschemas", "Uscroll", "Usearch", "usecond",
    "Usecurity", "Rselect", "Usequence", "Usequences", "Userializable", "Userver", "Usession",
    "Rsession_user", "Uset", "Csetof", "Usets", "Ushare", "Ushow", "Tsimilar", "Usimple", "Uskip",
    "Csmallint", "Usnapshot", "Rsome", "Usource", "Usql", "Ustable", "Ustandalone", "Ustart", "Ustatement",
    "Ustatistics", "Ustdin", "Ustdout", "Ustorage", "Ustored", "Ustrict", "Ustring", "Ustrip",
    "Usubscription", "Csubstring", "Usupport", "Rsymmetric", "Usysid", "Usystem", "Rsystem_user", "Rtable",
    "Utables", "Ttablesample", "Utablespace", "Utarget", "Utemp", "Utemplate", "Utemporary", "Utext", "Rthen",
    "Uties", "Ctime", "Ctimestamp", "rto", "Rtrailing", "Utransaction", "Utransform", "Ctreat", "Utrigger",
    "Ctrim", "Rtrue", "Utruncate", "Utrusted", "Utype", "Utypes", "Uuescape", "Uunbounded", "Uuncommitted",
    "Uunconditional", "Uunencrypted", "runion", "Runique", "Uunknown", "Uunlisten", "Uunlogged", "Uuntil",
    "Uupdate", "Ruser", "Rusing", "Uvacuum", "Uvalid", "Uvalidate", "Uvalidator", "Uvalue", "Cvalues",
    "Cvarchar", "Rvariadic", "uvarying", "Tverbose", "Uversion", "Uview", "Uviews", "Uvirtual", "Uvolatile",
    "Rwhen", "rwhere", "Uwhitespace", "rwindow", "rwith", "uwithin", "uwithout", "Uwork", "Uwrapper",
    "Uwrite", "Uxml", "Cxmlattributes", "Cxmlconcat", "Cxmlelement", "Cxmlexists", "Cxmlforest",
    "Cxmlnamespaces", "Cxmlparse", "Cxmlpi", "Cxmlroot", "Cxmlserialize", "Cxmltable", "uyear", "Uyes",
    "Uzone",
};

pub const Keyword = struct {
    word: []const u8,
    category: u8,
    bare_label: bool,

    pub fn of(entry: []const u8) Keyword {
        return .{ .word = entry[1..], .category = entry[0] & 0xdf, .bare_label = entry[0] < 'a' };
    }

    /// pg_get_keywords' catdesc.
    pub fn categoryText(self: Keyword) []const u8 {
        return switch (self.category) {
            'U' => "unreserved",
            'C' => "unreserved (cannot be function or type name)",
            'T' => "reserved (can be function or type name)",
            else => "reserved",
        };
    }

    /// pg_get_keywords' baredesc.
    pub fn labelText(self: Keyword) []const u8 {
        return if (self.bare_label) "can be bare label" else "requires AS";
    }
};

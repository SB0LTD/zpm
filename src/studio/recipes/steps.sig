//! Every kind of recipe step as data: its name, help, settings with their
//! limits, and what can be joined to it. The editor's forms, the checks,
//! import and the runner all read this one table.
const std = @import("std");

pub const Group = enum {
    source,
    field,
    ai,
    check,
    formula,
    note,

    pub fn label(g: Group) []const u8 {
        return switch (g) {
            .source => "Source data",
            .field => "Generated fields",
            .ai => "AI generation",
            .check => "Checks",
            .formula => "Formulas and shape",
            .note => "Notes",
        };
    }
};

/// Names are stored in files: never rename one.
pub const Kind = enum(u8) {
    source_hub,
    source_file,
    source_documents,
    source_github,
    category,
    subcategory,
    number,
    bell,
    yes_no,
    date,
    offset,
    unique_id,
    person,
    ai_text,
    ai_data,
    ai_code,
    ai_score,
    ai_image,
    provider,
    model,
    tools,
    check_python,
    check_sql,
    check_js,
    check_json,
    check_markdown,
    formula,
    shape,
    note,

    pub fn info(k: Kind) *const Info {
        return &table[@backingInt(k)];
    }
    pub fn isSource(k: Kind) bool {
        return k.info().group == .source;
    }
    pub fn isAi(k: Kind) bool {
        return switch (k) {
            .ai_text, .ai_data, .ai_code, .ai_score, .ai_image => true,
            else => false,
        };
    }
    /// Makes a value in every row.
    pub fn makesColumn(k: Kind) bool {
        return k.isAi() or k.info().group == .field or k == .formula;
    }
    pub fn isCheck(k: Kind) bool {
        return k.info().group == .check;
    }
};

/// What runs along a line between two steps.
pub const Port = enum {
    /// Rows, column by column.
    data,
    provider,
    model,
    tools,

    pub fn label(p: Port) []const u8 {
        return switch (p) {
            .data => "Rows",
            .provider => "Provider",
            .model => "Model",
            .tools => "Tools",
        };
    }
};

pub const Input = struct {
    port: Port,
    /// The setting that holds the other step's name; "after" holds many.
    field: []const u8 = "after",
    many: bool = true,
};

pub const Choice = struct { id: []const u8, label: []const u8 };

pub const FieldKind = enum {
    line,
    /// Several lines, taken as they are.
    long,
    /// Text with {{ fields }}.
    template,
    /// A condition, without braces.
    condition,
    integer,
    number,
    flag,
    choice,
    /// The name of another step.
    step,
    /// A list of short texts.
    names,
    /// Any JSON, as text.
    json,
    /// Never leaves the computer.
    secret,
    file,
    files,
    date,
    // Lists with a shape of their own; see `recipe.sig` for each.
    weights,
    rules,
    branches,
    rubrics,
    servers,
};

pub const Field = struct {
    key: []const u8,
    label: []const u8,
    help: []const u8 = "",
    kind: FieldKind,
    /// As JSON.
    default: []const u8 = "\"\"",
    required: bool = false,
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    choices: []const Choice = &.{},
    /// For `step`: which kinds may stand here.
    of: []const Kind = &.{},
    /// Show with the main settings on the card.
    main: bool = false,
};

pub const Info = struct {
    kind: Kind,
    group: Group,
    label: []const u8,
    help: []const u8,
    /// Start of an automatic name.
    stem: []const u8,
    inputs: []const Input = &.{},
    output: ?Port = null,
    fields: []const Field = &.{},

    pub fn field(i: *const Info, key: []const u8) ?*const Field {
        for (i.fields) |*f| if (std.mem.eql(u8, f.key, key)) return f;
        return null;
    }
    pub fn input(i: *const Info, port: Port) ?*const Input {
        for (i.inputs) |*x| if (x.port == port) return x;
        return null;
    }
};

pub const languages = [_]Choice{
    .{ .id = "python", .label = "Python" },               .{ .id = "javascript", .label = "JavaScript" }, .{ .id = "typescript", .label = "TypeScript" },
    .{ .id = "java", .label = "Java" },                   .{ .id = "kotlin", .label = "Kotlin" },         .{ .id = "go", .label = "Go" },
    .{ .id = "rust", .label = "Rust" },                   .{ .id = "ruby", .label = "Ruby" },             .{ .id = "scala", .label = "Scala" },
    .{ .id = "swift", .label = "Swift" },                 .{ .id = "sql:sqlite", .label = "SQL, SQLite" }, .{ .id = "sql:postgres", .label = "SQL, Postgres" },
    .{ .id = "sql:mysql", .label = "SQL, MySQL" },        .{ .id = "sql:tsql", .label = "SQL, T-SQL" },   .{ .id = "sql:bigquery", .label = "SQL, BigQuery" },
    .{ .id = "sql:ansi", .label = "SQL, standard" },
};

const convert_choices = [_]Choice{ .{ .id = "float", .label = "Number" }, .{ .id = "integer", .label = "Whole number" }, .{ .id = "text", .label = "Text" } };
const convert: Field = .{ .key = "convert", .label = "Result", .kind = .choice, .default = "\"float\"", .choices = &convert_choices };
const units = [_]Choice{ .{ .id = "second", .label = "Seconds" }, .{ .id = "minute", .label = "Minutes" }, .{ .id = "hour", .label = "Hours" }, .{ .id = "day", .label = "Days" } };
const long_units = units ++ [_]Choice{ .{ .id = "month", .label = "Months" }, .{ .id = "year", .label = "Years" } };

const after: Field = .{ .key = "after", .label = "Runs after", .kind = .names, .default = "[]" };
const hide: Field = .{ .key = "hide", .label = "Leave out of the result", .help = "Other steps can still use it.", .kind = .flag, .default = "false" };
const common = [_]Field{ hide, after };

const source_common = [_]Field{
    .{ .key = "order", .label = "Order", .kind = .choice, .default = "\"ordered\"", .choices = &.{ .{ .id = "ordered", .label = "As in the source" }, .{ .id = "shuffled", .label = "Shuffled" } } },
    .{ .key = "select", .label = "Rows to use", .kind = .choice, .default = "\"all\"", .choices = &.{ .{ .id = "all", .label = "All" }, .{ .id = "range", .label = "A range" }, .{ .id = "part", .label = "One part of several" } } },
    .{ .key = "first", .label = "First row", .kind = .integer, .default = "0", .min = 0, .max = 1e12 },
    .{ .key = "last", .label = "Last row", .help = "Included.", .kind = .integer, .default = "10", .min = 0, .max = 1e12 },
    .{ .key = "part", .label = "Part", .kind = .integer, .default = "1", .min = 1, .max = 100_000 },
    .{ .key = "parts", .label = "Of", .kind = .integer, .default = "2", .min = 1, .max = 100_000 },
    .{ .key = "drop", .label = "Columns to leave out", .kind = .names, .default = "[]" },
    // Filled in when the source is read, so that prompts can be checked.
    .{ .key = "columns", .label = "Columns found", .kind = .names, .default = "[]" },
};
const shuffled_source = blk: {
    var f = source_common;
    f[0].default = "\"shuffled\"";
    break :blk f;
};

const data_in = [_]Input{.{ .port = .data }};
const ai_in = [_]Input{ .{ .port = .data }, .{ .port = .model, .field = "model", .many = false }, .{ .port = .tools, .field = "tools", .many = false } };
const image_in = [_]Input{ .{ .port = .data }, .{ .port = .model, .field = "model", .many = false } };
const ai_first = [_]Field{
    .{ .key = "model", .label = "Model", .kind = .step, .of = &.{.model}, .required = true, .main = true },
    .{ .key = "prompt", .label = "Prompt", .help = "Write {{ name }} to use a field.", .kind = .template, .required = true, .main = true },
    .{ .key = "system", .label = "Instructions", .help = "What the model should keep to in every row.", .kind = .template },
    .{ .key = "tools", .label = "Tools", .kind = .step, .of = &.{.tools} },
    .{ .key = "image", .label = "Picture to look at", .help = "A column of the source that holds pictures.", .kind = .line },
    .{ .key = "trace", .label = "Keep the exchange", .kind = .choice, .default = "\"none\"", .choices = &.{ .{ .id = "none", .label = "No" }, .{ .id = "last", .label = "The last message" }, .{ .id = "all", .label = "All messages" } } },
    .{ .key = "reasoning", .label = "Keep the reasoning", .kind = .flag, .default = "false" },
};
const check_target = Field{ .key = "target", .label = "Checks", .kind = .step, .of = &.{.ai_code}, .required = true, .main = true };
const check_batch = Field{ .key = "batch", .label = "Rows at a time", .kind = .integer, .default = "10", .min = 1, .max = 1000 };
const target_in = [_]Input{.{ .port = .data, .field = "target", .many = false }};
const text_makers = [_]Kind{ .ai_text, .ai_data, .ai_code, .formula, .category, .subcategory, .number, .bell, .yes_no, .date, .offset, .unique_id, .person };

pub const table = [_]Info{
    .{
        .kind = .source_hub,
        .group = .source,
        .label = "Hub dataset",
        .help = "Rows of a public or private dataset on the Hub.",
        .stem = "source",
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "dataset", .label = "Dataset", .help = "owner/name", .kind = .line, .required = true, .main = true },
            .{ .key = "subset", .label = "Subset", .kind = .line },
            .{ .key = "split", .label = "Split", .kind = .line, .default = "\"train\"", .main = true },
            .{ .key = "revision", .label = "Version", .kind = .line, .default = "\"main\"" },
            .{ .key = "token", .label = "Access token", .kind = .secret },
        } ++ source_common),
    },
    .{
        .kind = .source_file,
        .group = .source,
        .label = "Table file",
        .help = "A CSV, JSON, JSONL or Parquet file from this computer.",
        .stem = "source",
        .output = .data,
        .fields = &([_]Field{.{ .key = "path", .label = "File", .kind = .file, .required = true, .main = true }} ++ source_common),
    },
    .{
        .kind = .source_documents,
        .group = .source,
        .label = "Documents",
        .help = "Text of PDF, Word, Excel, PowerPoint, HTML, Markdown and text files, cut into pieces.",
        .stem = "documents",
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "paths", .label = "Files", .kind = .files, .default = "[]", .required = true, .main = true },
            .{ .key = "size", .label = "Length of a piece", .help = "In bytes: a Latin letter is one.", .kind = .integer, .default = "1200", .min = 64, .max = 20_000, .main = true },
            .{ .key = "overlap", .label = "Overlap", .help = "How much of a piece the next one repeats, at most a quarter.", .kind = .integer, .default = "200", .min = 0, .max = 5000, .main = true },
        } ++ shuffled_source),
    },
    .{
        .kind = .source_github,
        .group = .source,
        .label = "GitHub",
        .help = "Issues, pull requests and commits of repositories.",
        .stem = "github",
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "repositories", .label = "Repositories", .help = "owner/name or a link, one each.", .kind = .names, .default = "[]", .required = true, .main = true },
            .{ .key = "issues", .label = "Issues", .kind = .flag, .default = "true" },
            .{ .key = "pulls", .label = "Pull requests", .kind = .flag, .default = "true" },
            .{ .key = "commits", .label = "Commits", .kind = .flag, .default = "false" },
            .{ .key = "items", .label = "Items of each repository", .kind = .integer, .default = "100", .min = 1, .max = 5000, .main = true },
            .{ .key = "comments", .label = "With comments", .kind = .flag, .default = "true" },
            .{ .key = "comment_limit", .label = "Comments of an item", .kind = .integer, .default = "30", .min = 0, .max = 200 },
            .{ .key = "token", .label = "Access token", .kind = .secret },
            .{ .key = "token_env", .label = "Or from this variable", .kind = .line, .default = "\"GITHUB_TOKEN\"" },
        } ++ source_common),
    },
    .{
        .kind = .category,
        .group = .field,
        .label = "Category",
        .help = "One value of a list, by chance.",
        .stem = "category",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "values", .label = "Values", .help = "Weights: for all values or for none.", .kind = .weights, .default = "[]", .required = true, .main = true },
            .{ .key = "rules", .label = "Other values when", .kind = .rules, .default = "[]" },
        } ++ common),
    },
    .{
        .kind = .subcategory,
        .group = .field,
        .label = "Subcategory",
        .help = "A value that fits the value of a category.",
        .stem = "subcategory",
        .inputs = &.{.{ .port = .data, .field = "parent", .many = false }},
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "parent", .label = "Category", .kind = .step, .of = &.{.category}, .required = true, .main = true },
            .{ .key = "values", .label = "Values for each", .kind = .branches, .default = "{}", .required = true, .main = true },
        } ++ common),
    },
    .{
        .kind = .number,
        .group = .field,
        .label = "Random number",
        .help = "Any number of a range, all equally likely.",
        .stem = "number",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "low", .label = "From", .kind = .number, .default = "0", .main = true },
            .{ .key = "high", .label = "To", .kind = .number, .default = "1", .main = true },
            convert,
        } ++ common),
    },
    .{
        .kind = .bell,
        .group = .field,
        .label = "Bell-curve number",
        .help = "Numbers around a middle.",
        .stem = "bell",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "mean", .label = "Middle", .kind = .number, .default = "0", .main = true },
            .{ .key = "deviation", .label = "Spread", .help = "Two of three values are this close to the middle.", .kind = .number, .default = "1", .main = true },
            convert,
        } ++ common),
    },
    .{
        .kind = .yes_no,
        .group = .field,
        .label = "Yes or no",
        .help = "True with a chance you choose.",
        .stem = "yes_no",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{.{ .key = "chance", .label = "Chance of yes", .kind = .number, .default = "0.5", .min = 0, .max = 1, .main = true }} ++ common),
    },
    .{
        .kind = .date,
        .group = .field,
        .label = "Date and time",
        .help = "A moment between two dates.",
        .stem = "date",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "start", .label = "From", .kind = .date, .default = "\"2024-01-01\"", .required = true, .main = true },
            .{ .key = "end", .label = "To", .kind = .date, .default = "\"2025-01-01\"", .required = true, .main = true },
            .{ .key = "unit", .label = "In steps of", .kind = .choice, .default = "\"day\"", .choices = &long_units },
        } ++ common),
    },
    .{
        .kind = .offset,
        .group = .field,
        .label = "Time after",
        .help = "A moment some time after another date.",
        .stem = "later",
        .inputs = &.{.{ .port = .data, .field = "base", .many = false }},
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "base", .label = "After", .kind = .step, .of = &.{ .date, .offset }, .required = true, .main = true },
            .{ .key = "least", .label = "At least", .kind = .integer, .default = "0", .min = 0, .max = 1e7, .main = true },
            .{ .key = "most", .label = "At most", .kind = .integer, .default = "1", .min = 0, .max = 1e7, .main = true },
            .{ .key = "unit", .label = "Unit", .kind = .choice, .default = "\"day\"", .choices = &units },
        } ++ common),
    },
    .{
        .kind = .unique_id,
        .group = .field,
        .label = "Unique ID",
        .help = "A different ID in every row.",
        .stem = "id",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "prefix", .label = "Starts with", .kind = .line, .main = true },
            .{ .key = "short", .label = "Short", .help = "13 letters and digits instead of 32 with dashes.", .kind = .flag, .default = "false" },
            .{ .key = "upper", .label = "Capital letters", .kind = .flag, .default = "false" },
        } ++ common),
    },
    .{
        .kind = .person,
        .group = .field,
        .label = "Made-up person",
        .help = "Name, age, address and more of someone who does not exist.",
        .stem = "person",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "locale", .label = "Country and language", .kind = .choice, .default = "\"en_US\"", .choices = &locales, .main = true },
            .{ .key = "sex", .label = "Sex", .kind = .choice, .default = "\"any\"", .choices = &.{ .{ .id = "any", .label = "Any" }, .{ .id = "female", .label = "Female" }, .{ .id = "male", .label = "Male" } } },
            .{ .key = "age_from", .label = "Age from", .kind = .integer, .default = "18", .min = 0, .max = 110, .main = true },
            .{ .key = "age_to", .label = "Age to", .kind = .integer, .default = "70", .min = 0, .max = 110, .main = true },
            .{ .key = "city", .label = "City", .help = "Empty: any city of the country.", .kind = .line },
        } ++ common),
    },
    .{
        .kind = .ai_text,
        .group = .ai,
        .label = "AI text",
        .help = "Text a model writes for each row.",
        .stem = "text",
        .inputs = &ai_in,
        .output = .data,
        .fields = &(ai_first ++ common),
    },
    .{
        .kind = .ai_data,
        .group = .ai,
        .label = "AI structured data",
        .help = "A JSON value in a form you give. Each answer is checked.",
        .stem = "data",
        .inputs = &ai_in,
        .output = .data,
        .fields = &(ai_first ++ [_]Field{.{ .key = "form", .label = "Form of the answer", .help = "A JSON schema.", .kind = .json, .default = "\"{\\\"type\\\":\\\"object\\\",\\\"properties\\\":{\\\"answer\\\":{\\\"type\\\":\\\"string\\\"}},\\\"required\\\":[\\\"answer\\\"]}\"", .required = true }} ++ common),
    },
    .{
        .kind = .ai_code,
        .group = .ai,
        .label = "AI code",
        .help = "Code a model writes. Only the code is kept.",
        .stem = "code",
        .inputs = &ai_in,
        .output = .data,
        .fields = &(ai_first ++ [_]Field{.{ .key = "language", .label = "Language", .kind = .choice, .default = "\"python\"", .choices = &languages, .required = true, .main = true }} ++ common),
    },
    .{
        .kind = .ai_score,
        .group = .ai,
        .label = "AI score",
        .help = "Marks a model gives, with a reason for each.",
        .stem = "score",
        .inputs = &ai_in,
        .output = .data,
        .fields = &(ai_first ++ [_]Field{.{ .key = "rubrics", .label = "What is marked", .kind = .rubrics, .default = "[{\"name\":\"quality\",\"description\":\"How good is it?\",\"options\":[{\"value\":1,\"meaning\":\"Not usable\"},{\"value\":5,\"meaning\":\"Very good\"}]}]", .required = true, .main = true }} ++ common),
    },
    .{
        .kind = .ai_image,
        .group = .ai,
        .label = "AI picture",
        .help = "One picture for each row.",
        .stem = "picture",
        .inputs = &image_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "model", .label = "Model", .kind = .step, .of = &.{.model}, .required = true, .main = true },
            .{ .key = "prompt", .label = "Prompt", .kind = .template, .required = true, .main = true },
        } ++ common),
    },
    .{
        .kind = .provider,
        .group = .ai,
        .label = "Provider",
        .help = "Where models run: this app, or a service with an address.",
        .stem = "provider",
        .output = .provider,
        .fields = &.{
            .{ .key = "type", .label = "Where it runs", .kind = .choice, .default = "\"local\"", .choices = &.{ .{ .id = "local", .label = "In this app" }, .{ .id = "openai", .label = "OpenAI-compatible service" }, .{ .id = "anthropic", .label = "Anthropic-compatible service" } }, .main = true },
            .{ .key = "address", .label = "Address", .kind = .line, .main = true },
            .{ .key = "key", .label = "Key", .help = "Never part of an export.", .kind = .secret },
            .{ .key = "key_env", .label = "Or from this variable", .kind = .line },
            .{ .key = "headers", .label = "More headers", .kind = .json, .default = "\"{}\"" },
            .{ .key = "body", .label = "More in the request", .kind = .json, .default = "\"{}\"" },
        },
    },
    .{
        .kind = .model,
        .group = .ai,
        .label = "Model",
        .help = "A model with its settings, for one or more AI steps.",
        .stem = "model",
        .inputs = &.{.{ .port = .provider, .field = "provider", .many = false }},
        .output = .model,
        .fields = &.{
            .{ .key = "provider", .label = "Provider", .kind = .step, .of = &.{.provider}, .required = true, .main = true },
            .{ .key = "use", .label = "Makes", .kind = .choice, .default = "\"text\"", .choices = &.{ .{ .id = "text", .label = "Text" }, .{ .id = "image", .label = "Pictures" } } },
            .{ .key = "model", .label = "Model", .kind = .line, .required = true, .main = true },
            .{ .key = "variant", .label = "Variant", .help = "The quantization of a GGUF model.", .kind = .line },
            .{ .key = "temperature", .label = "Temperature", .kind = .number, .default = "0.7", .min = 0, .max = 2, .main = true },
            .{ .key = "top_p", .label = "Top-p", .kind = .number, .default = "1", .min = 0, .max = 1 },
            .{ .key = "max_tokens", .label = "Longest answer", .help = "In tokens.", .kind = .integer, .default = "2048", .min = 1, .max = 1e6 },
            .{ .key = "timeout", .label = "Time limit", .help = "Seconds for one answer.", .kind = .integer, .default = "120", .min = 1, .max = 86_400 },
            .{ .key = "parallel", .label = "Requests at once", .kind = .integer, .default = "4", .min = 1, .max = 2048 },
            .{ .key = "image_size", .label = "Picture size", .kind = .line, .default = "\"1024x1024\"" },
            .{ .key = "extra", .label = "More settings", .kind = .json, .default = "\"{}\"" },
            .{ .key = "skip_check", .label = "Do not test the connection first", .kind = .flag, .default = "false" },
            .{ .key = "price_in", .label = "Price of reading", .help = "For a million tokens. Used to add up the cost.", .kind = .number, .default = "0", .min = 0, .max = 1e6 },
            .{ .key = "price_out", .label = "Price of writing", .kind = .number, .default = "0", .min = 0, .max = 1e6 },
        },
    },
    .{
        .kind = .tools,
        .group = .ai,
        .label = "Tools",
        .help = "Tool servers (MCP) an AI step may use.",
        .stem = "tools",
        .output = .tools,
        .fields = &.{
            .{ .key = "servers", .label = "Servers", .kind = .servers, .default = "[]", .required = true, .main = true },
            .{ .key = "allow", .label = "Only these tools", .help = "Empty: all of them.", .kind = .names, .default = "[]" },
            .{ .key = "turns", .label = "Turns", .help = "How often the model may use tools for one answer.", .kind = .integer, .default = "5", .min = 1, .max = 100, .main = true },
            .{ .key = "timeout", .label = "Time limit of a call", .help = "Seconds.", .kind = .integer, .default = "60", .min = 1, .max = 3600 },
        },
    },
    .{
        .kind = .check_python,
        .group = .check,
        .label = "Python check",
        .help = "Leaves out rows whose Python has mistakes of grammar. The code is read, not run.",
        .stem = "check",
        .inputs = &target_in,
        .output = .data,
        .fields = &.{ check_target, check_batch },
    },
    .{
        .kind = .check_sql,
        .group = .check,
        .label = "SQL check",
        .help = "Leaves out rows whose SQL is not well formed: quotes, brackets and the form of statements. Table names are not checked.",
        .stem = "check",
        .inputs = &target_in,
        .output = .data,
        .fields = &.{ check_target, check_batch },
    },
    .{
        .kind = .check_js,
        .group = .check,
        .label = "JavaScript and TypeScript check",
        .help = "Leaves out rows whose code cannot be read. Nothing of it is run, and types are not checked.",
        .stem = "check",
        .inputs = &target_in,
        .output = .data,
        .fields = &.{
            check_target,
            .{ .key = "mode", .label = "Looks at", .kind = .choice, .default = "\"syntax\"", .choices = &.{ .{ .id = "syntax", .label = "Grammar" }, .{ .id = "lint", .label = "Style" }, .{ .id = "both", .label = "Both" } } },
            .{ .key = "form", .label = "The code is", .kind = .choice, .default = "\"auto\"", .choices = &.{ .{ .id = "auto", .label = "Found out" }, .{ .id = "module", .label = "A module" }, .{ .id = "snippet", .label = "A piece" } } },
            check_batch,
        },
    },
    .{
        .kind = .check_json,
        .group = .check,
        .label = "JSON check",
        .help = "Leaves out rows whose text is not valid JSON.",
        .stem = "check",
        .inputs = &target_in,
        .output = .data,
        .fields = &.{.{ .key = "target", .label = "Checks", .kind = .step, .of = &text_makers, .required = true, .main = true }},
    },
    .{
        .kind = .check_markdown,
        .group = .check,
        .label = "Markdown check",
        .help = "Leaves out rows with code blocks that are not closed or broken tables.",
        .stem = "check",
        .inputs = &target_in,
        .output = .data,
        .fields = &.{.{ .key = "target", .label = "Checks", .kind = .step, .of = &text_makers, .required = true, .main = true }},
    },
    .{
        .kind = .formula,
        .group = .formula,
        .label = "Formula",
        .help = "A text made of other fields, with conditions and filters.",
        .stem = "formula",
        .inputs = &data_in,
        .output = .data,
        .fields = &([_]Field{
            .{ .key = "text", .label = "Formula", .kind = .template, .required = true, .main = true },
            .{ .key = "result", .label = "Result", .kind = .choice, .default = "\"text\"", .choices = &.{ .{ .id = "text", .label = "Text" }, .{ .id = "integer", .label = "Whole number" }, .{ .id = "float", .label = "Number" }, .{ .id = "yes_no", .label = "Yes or no" } } },
        } ++ common),
    },
    .{
        .kind = .shape,
        .group = .formula,
        .label = "Final shape",
        .help = "Turns each finished row into the form you want. Always runs last.",
        .stem = "result",
        .inputs = &data_in,
        .fields = &.{
            .{ .key = "layout", .label = "Row", .help = "JSON with {{ fields }} in its texts. A text that is only one field keeps its type.", .kind = .json, .default = "\"{}\"", .main = true },
            .{ .key = "drop", .label = "Columns to leave out", .help = "Used when there is no layout.", .kind = .names, .default = "[]" },
            after,
        },
    },
    .{
        .kind = .note,
        .group = .note,
        .label = "Note",
        .help = "Text on the canvas. It changes nothing.",
        .stem = "note",
        .fields = &.{
            .{ .key = "text", .label = "Text", .help = "Markdown.", .kind = .long, .main = true },
            .{ .key = "color", .label = "Colour", .kind = .integer, .default = "0", .min = 0, .max = 7 },
            .{ .key = "opacity", .label = "Opacity", .kind = .integer, .default = "35", .min = 5, .max = 100 },
        },
    },
};

pub const locales = [_]Choice{
    .{ .id = "en_US", .label = "United States, English" }, .{ .id = "en_GB", .label = "United Kingdom, English" }, .{ .id = "de_DE", .label = "Germany, German" },
    .{ .id = "fr_FR", .label = "France, French" },         .{ .id = "es_ES", .label = "Spain, Spanish" },         .{ .id = "it_IT", .label = "Italy, Italian" },
    .{ .id = "he_IL", .label = "Israel, Hebrew" },
};

pub fn kindOf(name: []const u8) ?Kind {
    return std.meta.stringToEnum(Kind, name);
}

/// Can a line of `port` go from one kind to the other? Null when yes, else
/// the reason.
pub fn refuse(from: Kind, to: Kind) ?[]const u8 {
    const port = from.info().output orelse return if (from == .note) "Notes are not connected." else "Nothing can come after the final shape.";
    if (to == .note) return "Notes are not connected.";
    if (to.info().input(port) != null) {
        if (port != .data) return null;
        if (to.isSource()) return "A source is always first.";
        const f = to.info().input(.data).?;
        if (f.many) return null;
        const field = to.info().field(f.field).?;
        for (field.of) |k| if (k == from) return null;
        return switch (to) {
            .subcategory => "A subcategory needs a category.",
            .offset => "This needs a date.",
            .check_python, .check_sql, .check_js => "This check needs an AI code step.",
            else => "This check needs a step that makes text.",
        };
    }
    if (to.isSource()) return "A source is always first.";
    return switch (port) {
        .provider => "A provider goes to a model.",
        .model => "A model goes to an AI step.",
        .tools => "Tools go to an AI step that writes text.",
        .data => if (to == .model) "A model needs a provider." else "Rows cannot go here.",
    };
}

test "steps: the table is whole" {
    const t = std.testing;
    const json = @import("rows.sig");
    try t.expectEqual(std.enums.values(Kind).len, table.len);
    for (table, 0..) |i, k| {
        try t.expectEqual(k, @backingInt(i.kind));
        for (i.fields, 0..) |f, n| {
            try t.expect(json.valid(f.default));
            for (i.fields[0..n]) |g| try t.expect(!std.mem.eql(u8, f.key, g.key));
            if (f.kind == .choice) {
                var found = false;
                for (f.choices) |c| found = found or std.mem.eql(u8, (json.Value{ .raw = f.default }).escaped().?, c.id);
                try t.expect(found);
            }
            if (f.kind == .step) try t.expect(f.of.len > 0);
        }
        for (i.inputs) |in| try t.expect(i.field(in.field) != null);
    }
    try t.expect(refuse(.provider, .ai_text) != null and refuse(.provider, .model) == null and refuse(.model, .ai_image) == null);
    try t.expect(refuse(.category, .ai_text) == null and refuse(.category, .source_file) != null and refuse(.formula, .subcategory) != null);
    try t.expect(refuse(.tools, .ai_image) != null and refuse(.note, .formula) != null and refuse(.ai_code, .check_sql) == null);
}

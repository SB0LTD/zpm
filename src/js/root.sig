//! @zpm/js: a JavaScript engine without a heap allocator. Everything an
//! engine has lives in one `Vm`; programs, objects and strings in one region
//! of memory with a collector of its own. It knows no browser: its user puts
//! what scripts shall see on `vm.global` and answers through `Host`.
//!
//! Layer 1: needs core/unicode only.
//!
//!     var vm: js.Vm = undefined; // stays where it is
//!     try vm.init(.{ .memory = 256 << 20 });
//!     defer vm.deinit();
//!     const v = vm.evaluate("1 + 1", "page", 1, .script) catch |e| …;
//!     try vm.runJobs(); // promises
//!
//! `Reader` looks whether programs can be read, and runs nothing.
const vm_ = @import("vm.sig");
pub const heap = @import("heap.sig");
pub const value = @import("value.sig");
pub const strings = @import("strings.sig");
pub const object = @import("object.sig");
pub const promise = @import("promise.sig");
pub const iterate = @import("iterate.sig");
pub const json = @import("json.sig");
pub const typed = @import("typed.sig");
pub const unicode = @import("unicode");
pub const builtins = @import("builtins.sig");
pub const run = @import("run.sig");
pub const module = @import("module.sig");
const read = @import("read.sig");
pub const Reader = read.Reader;
pub const Mistake = read.Mistake;
pub const Lang = @import("parser.sig").Lang;
pub const Vm = vm_.Vm;
pub const Host = vm_.Host;
pub const Options = vm_.Options;
pub const Error = vm_.Error;
pub const NativeFn = vm_.NativeFn;
pub const Value = value.Value;
pub const Object = value.Object;
pub const String = value.String;

test {
    _ = @import("tests.sig");
}

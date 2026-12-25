//! Disks: the interface (block) and the polled drivers behind it. One module,
//! because its files share block.sig's types: import this file, and add new
//! code that takes a `Disk` as another file here.
pub const block = @import("block.sig");
pub const nvme = @import("nvme.sig");
pub const ahci = @import("ahci.sig");
pub const vmd = @import("vmd.sig");
pub const attach = @import("attach.sig");
pub const gpt = @import("gpt.sig");
pub const fat_lookup = @import("fat_lookup.sig");
pub const install = @import("install.sig");
pub const contents = @import("contents.sig");

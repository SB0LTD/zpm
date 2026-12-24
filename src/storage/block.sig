//! One disk, whoever drives it: NVMe, SATA, a virtio disk in the twin, or a
//! test's array. Calls block for a bounded time and either did all of the
//! transfer or say why not. Addresses are the disk's own logical blocks
//! (`block_bytes`, 512 or 4096), never assumed to be 512.

pub const Error = error{
    /// Outside the disk, or a buffer that is not whole blocks.
    Range,
    /// The device did not answer in time; it is not used again.
    Timeout,
    /// The device answered with an error (its driver logs the status).
    Device,
    /// The device refuses writes.
    ReadOnly,
};

pub const Disk = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    /// Logical blocks on the disk.
    blocks: u64,
    block_bytes: u32,
    /// The most bytes one call may carry (whole blocks).
    max_bytes: u32,
    /// Model and serial as the disk reports them, trimmed, for a person to
    /// recognise it by. They live as long as the disk.
    model: []const u8 = "",
    serial: []const u8 = "",
    /// How it is attached, in words for the owner ("NVMe SSD", "SATA disk").
    kind: []const u8 = "",
    /// It can be unplugged (USB, a card): never offered as an internal drive.
    removable: bool = false,

    pub const VTable = struct {
        read: *const fn (*anyopaque, lba: u64, out: []u8) Error!void,
        write: *const fn (*anyopaque, lba: u64, data: []const u8) Error!void,
        /// Everything written so far is on the medium when this returns.
        flush: *const fn (*anyopaque) Error!void,
    };

    fn check(d: Disk, lba: u64, len: usize) Error!void {
        if (len == 0 or len > d.max_bytes or len % d.block_bytes != 0) return error.Range;
        const n = len / d.block_bytes;
        if (lba >= d.blocks or n > d.blocks - lba) return error.Range;
    }
    pub fn read(d: Disk, lba: u64, out: []u8) Error!void {
        try d.check(lba, out.len);
        return d.vtable.read(d.ctx, lba, out);
    }
    pub fn write(d: Disk, lba: u64, data: []const u8) Error!void {
        try d.check(lba, data.len);
        return d.vtable.write(d.ctx, lba, data);
    }
    pub fn flush(d: Disk) Error!void {
        return d.vtable.flush(d.ctx);
    }
    pub fn bytes(d: Disk) u64 {
        return d.blocks * d.block_bytes;
    }
};

//! Intel's integrated GPUs, Gen8 (Broadwell) to Gen12 Xe-LP (Tiger, Rocket,
//! Alder, Raptor Lake): one module, `intel`.

/// The interface programs use: buffers, batches, fences.
pub const device = @import("device.sig");
/// Instructions of the execution units.
pub const eu = @import("eu.sig");
/// An emulator of them, for tests.
pub const emu = @import("emu.sig");
/// Compute batches, and an emulated GPU that runs them.
pub const cmd = @import("cmd.sig");
pub const gpgpu = @import("gpgpu.sig");
pub const gpgpu_emu = @import("gpgpu_emu.sig");
/// The driver: which GPU, its engines, the desktop's copies.
pub const ids = @import("ids.sig");
pub const regs = @import("regs.sig");
pub const gpu = @import("gpu.sig");
pub const blit = @import("blit.sig");

test {
    _ = device;
    _ = eu;
    _ = emu;
    _ = gpgpu;
    _ = gpgpu_emu;
    _ = @import("gpu_test.sig");
}

//! HID, OS-neutral: report descriptors (descriptor.sig: their fields,
//! places and ranges) and game controllers (gamepad.sig: the standard pad
//! from HID, Xbox 360 and GIP reports, and the packets back). A kernel's
//! USB drivers and a Windows personality's hid.dll and xinput both read
//! devices through these.

pub const descriptor = @import("descriptor.sig");
pub const gamepad = @import("gamepad.sig");

test {
    _ = @import("descriptor_test.sig");
    _ = @import("gamepad_test.sig");
}

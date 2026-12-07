//! Windows' input, the models a Windows personality answers programs from:
//! raw input (rawinput.sig). Each is OS-neutral: the structures as
//! programs lay them out, the rules Windows keeps, and the answers its
//! calls give; the DLLs around them (a user32, xinput, hid.dll) bring the
//! windows, queues and devices.

pub const rawinput = @import("rawinput.sig");

test {
    _ = rawinput;
}

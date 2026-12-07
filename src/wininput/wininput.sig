//! Windows' input, the models a Windows personality answers programs from:
//! raw input (rawinput.sig), XInput (xinput.sig) and hid.dll's HidP_*
//! (hidp.sig). Each is OS-neutral: the structures as programs lay them
//! out, the rules Windows keeps, and the answers its calls give; the DLLs
//! around them (a user32, xinput, hid.dll) bring the windows, queues and
//! devices. The devices' own reports are read with zpm's hid module.

pub const rawinput = @import("rawinput.sig");
pub const xinput = @import("xinput.sig");
pub const hidp = @import("hidp.sig");

test {
    _ = rawinput;
    _ = xinput;
    _ = hidp;
}

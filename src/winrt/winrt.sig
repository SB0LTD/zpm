//! WinRT and MSIX support shared by Windows hosts (galaxy-pe): package
//! manifests and package names (appx).

pub const appx = @import("appx.sig");

test {
    _ = appx;
}

//! appx.sig against manifests shaped like the Windows App SDK's and an
//! app's, and package names checked against real installed packages.

const std = @import("std");
const t = std.testing;
const appx = @import("appx.sig");

const FRAMEWORK =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10" xmlns:uap="x">
    \\  <Identity Name="Microsoft.WindowsAppRuntime.2" Publisher="CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US" ProcessorArchitecture="x64" Version="2.7.0.0" />
    \\  <Properties><Framework>true</Framework></Properties>
    \\  <!-- <ActivatableClass ActivatableClassId="Commented.Out" /> -->
    \\  <Extensions>
    \\    <Extension Category="windows.activatableClass.inProcessServer">
    \\      <InProcessServer>
    \\        <Path>Microsoft.UI.Xaml.dll</Path>
    \\        <ActivatableClass ActivatableClassId="Microsoft.UI.Xaml.Application" ThreadingModel="both" />
    \\        <ActivatableClass ActivatableClassId="Microsoft.UI.Xaml.Window" ThreadingModel="STA" />
    \\      </InProcessServer>
    \\    </Extension>
    \\    <Extension Category="windows.activatableClass.inProcessServer">
    \\      <InProcessServer>
    \\        <Path>Microsoft.WindowsAppRuntime.dll</Path>
    \\        <ActivatableClass ActivatableClassId="Microsoft.Windows.ApplicationModel.WindowsAppRuntime.DeploymentInitializeOptions" ThreadingModel="both"/>
    \\      </InProcessServer>
    \\    </Extension>
    \\  </Extensions>
    \\</Package>
;

const APP =
    \\<Package xmlns="f" xmlns:uap="u" IgnorableNamespaces="uap">
    \\  <Identity Name="5319275A.WhatsAppDesktop" Publisher="CN=24803D75-212C-471A-BC57-9EF86AB91435" Version="2.2647.101.0" ProcessorArchitecture="x64" />
    \\  <Dependencies>
    \\    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.19041.0" MaxVersionTested="10.0.22621.0" />
    \\    <PackageDependency Name="Microsoft.WindowsAppRuntime.2" MinVersion="2.3.1.0" Publisher="CN=Microsoft Corporation" />
    \\    <PackageDependency Name="Microsoft.VCLibs.140.00" MinVersion="14.0.33519.0" Publisher="CN=Microsoft Corporation" />
    \\  </Dependencies>
    \\  <Applications>
    \\    <Application Id="App" Executable="WhatsApp.Root.exe" EntryPoint="Windows.FullTrustApplication">
    \\      <uap:VisualElements DisplayName="WhatsApp" />
    \\    </Application>
    \\  </Applications>
    \\</Package>
;

test "appx: a framework package's identity and classes" {
    var m: appx.Manifest = undefined;
    var classes: [8]appx.Class = undefined;
    try appx.parse(FRAMEWORK, &m, &classes);
    try t.expectEqualStrings("Microsoft.WindowsAppRuntime.2", m.identity.name);
    try t.expectEqualStrings("2.7.0.0", m.identity.version);
    try t.expect(m.framework);
    try t.expectEqual(@as(u32, 3), m.class_n);
    try t.expectEqualStrings("Microsoft.UI.Xaml.Window", classes[1].id);
    try t.expectEqualStrings("Microsoft.UI.Xaml.dll", classes[1].path);
    try t.expectEqual(appx.Threading.sta, classes[1].threading);
    try t.expectEqualStrings("Microsoft.WindowsAppRuntime.dll", classes[2].path);
    var small: [2]appx.Class = undefined;
    try appx.parse(FRAMEWORK, &m, &small);
    try t.expectEqual(@as(u32, 2), m.class_n);
    try t.expectEqual(@as(u32, 1), m.classes_dropped);
}

test "appx: an app's dependencies and application" {
    var m: appx.Manifest = undefined;
    var classes: [1]appx.Class = undefined;
    try appx.parse(APP, &m, &classes);
    try t.expect(!m.framework);
    try t.expectEqual(@as(usize, 2), m.dependencies().len);
    try t.expectEqualStrings("Microsoft.VCLibs.140.00", m.dependencies()[1].name);
    try t.expectEqualStrings("2.3.1.0", m.dependencies()[0].min_version);
    try t.expectEqualStrings("WhatsApp.Root.exe", m.applications()[0].executable);
    try t.expectEqualStrings("App", m.applications()[0].id);
    try t.expectError(error.NotAManifest, appx.parse("<Other/>", &m, &classes));
}

test "appx: package names as Windows derives them" {
    var m: appx.Manifest = undefined;
    var classes: [1]appx.Class = undefined;
    var b: [160]u8 = undefined;
    try appx.parse(APP, &m, &classes);
    // (the installed folder: 5319275A.WhatsAppDesktop_2.2647.101.0_x64__cv1g1gvanyjgm)
    try t.expectEqualStrings("5319275A.WhatsAppDesktop_2.2647.101.0_x64__cv1g1gvanyjgm", appx.fullName(m.identity, &b).?);
    try t.expectEqualStrings("5319275A.WhatsAppDesktop_cv1g1gvanyjgm", appx.familyName(m.identity, &b).?);
    try appx.parse(FRAMEWORK, &m, &classes);
    try t.expectEqualStrings("Microsoft.WindowsAppRuntime.2_2.7.0.0_x64__8wekyb3d8bbwe", appx.fullName(m.identity, &b).?);
}

test "appx: versions compare as four parts" {
    try t.expect(appx.versionNumber("2.7.0.0") > appx.versionNumber("2.3.1.0"));
    try t.expect(appx.versionNumber("14.0.33728.0") > appx.versionNumber("14.0.33519.0"));
    try t.expect(appx.versionNumber("2.10.0.0") > appx.versionNumber("2.9.9.9"));
}

test "appx: a full name read back" {
    const f = appx.parseFullName("Microsoft.WindowsAppRuntime.2_2.7.0.0_x64__8wekyb3d8bbwe").?;
    try t.expectEqualStrings("Microsoft.WindowsAppRuntime.2", f.name);
    try t.expectEqualStrings("2.7.0.0", f.version);
    try t.expectEqualStrings("x64", f.arch);
    try t.expectEqualStrings("", f.resource_id);
    try t.expectEqualStrings("8wekyb3d8bbwe", f.publisher_id);
    try t.expect(appx.parseFullName("Microsoft.WindowsAppRuntime.2_8wekyb3d8bbwe") == null);
    try t.expect(appx.parseFullName("A_1.0.0.0_x64__short") == null);
}

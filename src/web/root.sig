//! @zpm/web: a web page: its document, looks, scripts and pixels. It opens
//! nothing itself; whatever comes from outside is asked for (`Outside`).
pub const vector = @import("vector");
pub const js = @import("js");
pub const page = @import("page.sig");
pub const Page = page.Page;
pub const Options = page.Options;
pub const Outside = page.Outside;
pub const Level = page.Level;
pub const Go = page.Go;
pub const What = page.What;
pub const Dialog = page.Dialog;
pub const Request = page.Request;
pub const Answer = page.Page.Answer;
pub const Mods = page.Mods;
pub const MediaCall = page.MediaCall;
pub const MediaWhy = page.MediaWhy;
pub const Device = page.Device;
pub const Given = page.Given;
pub const SocketCall = page.SocketCall;
pub const SocketNews = page.SocketNews;
pub const Part = page.Part;
pub const FrameCall = page.FrameCall;
pub const Worker = @import("worker.sig").Worker;
pub const WorkerCall = @import("worker.sig").Call;
pub const Mixer = @import("sound.sig").Mixer;
pub const Cursor = @import("style.sig").Cursor;
pub const Font = @import("text.sig").Font;
pub const emoji = @import("emoji.sig");
pub const things = @import("things.sig");
pub const search = @import("search.sig");
pub const Paper = @import("pdf.sig").Paper;
pub const Prop = @import("props.sig").Prop;

test {
    _ = @import("tests.sig");
    _ = @import("page_tests.sig");
    _ = @import("pdf.sig");
}

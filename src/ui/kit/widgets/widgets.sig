//! The widget toolkit: one import for screens. Guide with examples:
//! docs/ui/WIDGETS.md in the sbai repository.

const ui = @import("ui.sig");
const basic = @import("basic.sig");
const edit = @import("edit.sig");
const scroll = @import("scroll.sig");
const choice = @import("choice.sig");
const overlay = @import("overlay.sig");
const table = @import("table.sig");
const drag = @import("drag.sig");
const picker = @import("picker.sig");
const chart = @import("chart.sig");

pub const Ui = ui.Ui;
pub const Id = ui.Id;
pub const Inter = ui.Inter;
pub const Spec = ui.Spec;
pub const Role = ui.Role;
pub const Element = ui.Element;
pub const Output = ui.Output;
pub const Cursor = ui.Cursor;
pub const Error = ui.Error;
pub const Rect = ui.Rect;
pub const Color = ui.Color;
pub const Event = ui.Event;
pub const Key = ui.Key;
pub const Mods = ui.Mods;
pub const Shortcut = ui.Shortcut;

pub const theme = @import("theme.sig");
pub const Theme = theme.Theme;
pub const Tone = theme.Tone;
pub const TextStyle = theme.TextStyle;
pub const layout = @import("layout.sig");
pub const icons = @import("icons.sig");
pub const Icon = icons.Icon;
/// Every widget in every state, for pictures and tests.
pub const gallery = @import("gallery.sig");

// What screens keep in their own state.
pub const EditBuf = edit.EditBuf;
pub const EditRef = edit.Ref;
pub const ScrollState = scroll.ScrollState;
pub const RowHeights = scroll.RowHeights;
pub const Combo = choice.Combo;
pub const Toasts = overlay.Toasts;
pub const TableState = table.TableState;
pub const ColorState = picker.ColorState;
pub const DateTime = picker.DateTime;
pub const ImageView = @import("image_view.sig").ImageView;
pub const ChartState = chart.ChartState;

// What screens pass in and get back.
pub const Choice = basic.Choice;
pub const MenuItem = overlay.MenuItem;
pub const Answer = overlay.Answer;
pub const Column = table.Column;
pub const Node = table.Node;
pub const Move = drag.Move;
pub const Series = chart.Series;
pub const EditOptions = edit.EditOptions;
pub const EditMarker = edit.Marker;
pub const EDIT_EXTRA = edit.PREEDIT;
pub const EditResult = edit.EditResult;
pub const NumberOptions = @import("slider.sig").NumberOptions;
pub const graph = @import("graph.sig");

test {
    _ = graph;
    _ = ui;
    _ = theme;
    _ = layout;
    _ = icons;
    _ = gallery;
    _ = edit;
    _ = scroll;
    _ = choice;
    _ = overlay;
    _ = table;
    _ = drag;
    _ = picker;
    _ = chart;
    _ = @import("slider.sig");
    _ = @import("image_view.sig");
    _ = @import("widgets_test.sig");
}

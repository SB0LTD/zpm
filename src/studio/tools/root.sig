//! The tools behind the studio's chat: one build module, no heap, Windows.
//! See each file for its own rules.
pub const json = @import("json.sig");
pub const registry = @import("registry.sig");
pub const risk = @import("risk.sig");
pub const policy = @import("policy.sig");
pub const repair = @import("repair.sig");
pub const agent = @import("agent.sig");
pub const paths = @import("paths.sig");
pub const diff = @import("diff.sig");
pub const files = @import("files.sig");
pub const html_text = @import("html_text.sig");
pub const web = @import("web.sig");
pub const web_load = @import("web_load.sig");
pub const mcp = @import("mcp.sig");
pub const skills = @import("skills.sig");
pub const memory = @import("memory.sig");
pub const schedule = @import("schedule.sig");
pub const git = @import("git.sig");
pub const engine = @import("engine.sig");
pub const child = @import("child.sig");
pub const sandbox = @import("sandbox.sig");
pub const sandbox_probe = @import("sandbox_probe.sig");
test {
    _ = json;
    _ = registry;
    _ = risk;
    _ = policy;
    _ = repair;
    _ = agent;
    _ = diff;
    _ = @import("files_test.sig");
    _ = html_text;
    _ = web;
    _ = web_load;
    _ = @import("mcp_test.sig");
    _ = skills;
    _ = memory;
    _ = schedule;
    _ = git;
    _ = engine;
    _ = child;
    _ = sandbox;
    _ = @import("listing.sig");
    _ = @import("sandbox_test.sig");
}

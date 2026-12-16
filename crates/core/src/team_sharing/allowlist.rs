//! Explicit deny-by-default tool allowlist for external team turns.
//!
//! In PR 2b-2, only pinned-handle read-only workspace inspection tools
//! (`read_file`, `view_image`) and share-scoped read tools (`read_thread`,
//! `read_brief`) are permitted during an external-team turn. Every mutating
//! and subprocess tool — including `edit_file`, `write_file`, `bash`, and
//! `search` — stays denied by default until PR 2b-3 lands daemon control-socket
//! isolation and Git helper (`textconv`/filter) sandboxing.

/// Explicit deny-by-default allowlist of tools permitted during an authorized
/// external-team turn in PR 2b-2. Workspace write and subprocess tools
/// (`edit_file`, `write_file`, `bash`, `search`) remain denied until PR 2b-3.
pub const EXTERNAL_TEAM_ALLOWED_TOOLS: &[&str] =
    &["read_thread", "read_brief", "read_file", "view_image"];

/// Returns `true` iff `tool` is explicitly allowlisted for external-team turns.
/// Unknown or future tool names always return `false`.
pub fn is_external_team_tool_allowed(tool: &str) -> bool {
    EXTERNAL_TEAM_ALLOWED_TOOLS.contains(&tool)
}

/// Checks `tool` against [`EXTERNAL_TEAM_ALLOWED_TOOLS`], returning a clear
/// denial reason for any unlisted tool.
pub fn check_external_team_tool_allowed(tool: &str) -> std::result::Result<(), String> {
    if is_external_team_tool_allowed(tool) {
        Ok(())
    } else {
        Err(format!(
            "Tool `{tool}` is not allowed during external team turns"
        ))
    }
}

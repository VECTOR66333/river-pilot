//! Explicit deny-by-default tool allowlist for external team turns.
//!
//! External-team turns admit share-scoped read tools (`read_thread`,
//! `read_brief`) and in-process pinned-handle workspace tools (`read_file`,
//! `view_image`, `edit_file`, `write_file`). Subprocess tools (`bash`,
//! `search`) and all host/git/PR/UI tools stay denied by default until the
//! default-deny subprocess sandbox lands.

/// Explicit deny-by-default allowlist of tools permitted during an authorized
/// external-team turn. Subprocess tools (`bash`, `search`) remain denied until
/// their default-deny allowlist sandbox lands.
pub const EXTERNAL_TEAM_ALLOWED_TOOLS: &[&str] = &[
    "read_thread",
    "read_brief",
    "read_file",
    "view_image",
    "edit_file",
    "write_file",
];

/// Returns `true` iff `tool` is explicitly allowlisted for external-team turns.
/// Unknown or future tool names always return `false`.
pub fn is_external_team_tool_allowed(tool: &str) -> bool {
    EXTERNAL_TEAM_ALLOWED_TOOLS.contains(&tool)
}

/// Returns `true` iff `tool` is an allowlisted external-team tool that can
/// mutate workspace files and therefore must crash-atomically record the
/// checkout in `sandboxed-checkouts.json` before executing.
pub fn is_external_team_mutating_tool(tool: &str) -> bool {
    matches!(tool, "edit_file" | "write_file")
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

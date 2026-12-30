# Skills

Reference notes kept with the project, so the knowledge travels with the code.

## `mac-apps-mcp/`

The Hermes skill for building and debugging this daemon: architecture (Swift daemon
on the Mac, MCP over HTTP), JXA per-app property names and pitfalls, the EventKit
split for Reminders/Calendar, the Messages `chat.db` route, the swift-sdk server
shape, macOS permission diagnosis, and the test recipes used here (fixture
databases, `node --check` on embedded scripts, the curl/HTTPS call matrix).

`SKILL.md` routes; the `references/` files hold the detail.

This is a **mirror**. The live copy lives in the Hermes profile
(`~/.hermes/skills/mac-apps-mcp/`) and is what an agent actually loads; edits made
there are copied back here by hand:

```bash
rm -rf skills/mac-apps-mcp && cp -r ~/.hermes/skills/mac-apps-mcp skills/
```

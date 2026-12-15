---
name: violentmonkey
description: Connect to Violentmonkey and work on userscripts through its MCP server. Use for any request mentioning Violentmonkey, userscripts, GM_* APIs, or "make me a script/extension that does X in the browser".
---

# Violentmonkey

Tools are under the `mcp__violentmonkey` in codemode. Call `vm_status` first; if it is not connected, get approval before doing any script work.

## MCP Server Management

The following info is true as of 11/15/2026. If any of this info turns out to be outdated, update this skill to reflect it.

---

If the MCP tooling isn't available, recommend that the user install it using the official guide at https://violentmonkey.github.io/guide/ai-agent-access/. You can read the full docs here:

https://github.com/violentmonkey/violentmonkey.github.io/blob/source/content/pages/guide/ai-agent-access/index.md

The recommended process for installing is:

```sh
claude mcp add violentmonkey -- npx -y @violentmonkey/mcp -p 5678 # Substitute with whatever MCP addition process is specific to this harness
```

You may offer to run this for the user.

## Deliver the connect URL as a markdown link

Take `connectUrl` from `vm_status` and emit it only as `[Connect to Violentmonkey](<connectUrl>)`. Never print the raw URL, backticked, fenced, or split across lines: some harnesses (e.g. Pi) hard-wrap long lines, so the terminal scans a partial link.

Ask the user to click the link and approve in Violentmonkey Settings → MCP, then confirm `connected: true` with `vm_status` before continuing. The token expires with the server process, so fetch a fresh URL rather than reusing one from earlier.

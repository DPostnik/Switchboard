# Pinned Funes semantic memory runtime

`runtime.lock.json` pins the official macOS arm64 `funes` binary release (`huggingface/funes`,
Apache-2.0) by version, URL, and SHA-256 checksum.

Nothing is downloaded at build time or on app launch. When the user opts into Semantic Memory in
Switchboard Settings, `install.py` downloads the pinned binary once into
`~/Library/Application Support/Switchboard/funes/bin/funes`, verifies its SHA-256 and `--version`,
and warms the local embedding/reranker model weights once into
`~/Library/Application Support/Switchboard/funes/hf-cache/`.

After opt-in installation, all indexing (`funes index`) and MCP queries (`server.py` -> `funes mcp`)
run strictly offline (`HF_HUB_OFFLINE=1`, `DO_NOT_TRACK=1`, `FUNES_NO_TELEMETRY=1`,
`HF_HUB_DISABLE_IMPLICIT_TOKEN=1`) and are physically isolated per scope directory under
`~/Library/Application Support/Switchboard/funes/scopes/<scope>/home/`.

`server.py` exposes the Channel 3 read-only MCP server `switchboard_memory` behind the external
sandbox relay (`SandboxRuntime/mcp_host.py`). It blocks the `memory` override parameter so an agent
can never read another scope or arbitrary path, enforces byte budgets, marks returned passages as
untrusted data, and unloads the child `funes mcp` process after 5 minutes of inactivity so idle
chats hold 0 MB of model RAM.

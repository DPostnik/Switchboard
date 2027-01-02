# Pinned Funes semantic memory runtime

`runtime.lock.json` pins the official macOS arm64 `funes` binary release (`huggingface/funes`,
Apache-2.0) by version, URL, and SHA-256 checksum.

Nothing is downloaded at build time or while Semantic Memory is off. The user turns it on by applying a settings
proposal from a chat. The next index pass then runs `install.py` if the binary or a model is missing or no longer
matches the lock file. It downloads the pinned binary once into
`~/Library/Application Support/Switchboard/funes/bin/funes`, verifies its SHA-256 and `--version`,
and warms the multilingual embedding model and the reranker (`models` in the lock file) once into
`~/Library/Application Support/Switchboard/funes/hf-cache/`.

After opt-in installation, all indexing (`funes index`) and MCP queries (`server.py` -> `funes mcp`)
run strictly offline (`HF_HUB_OFFLINE=1`, `DO_NOT_TRACK=1`, `FUNES_NO_TELEMETRY=1`,
`HF_HUB_DISABLE_IMPLICIT_TOKEN=1`) and are physically isolated per scope directory under
`~/Library/Application Support/Switchboard/funes/scopes/<scope>/home-multilingual/`. An index keeps the
embedding model it was created with, so a model change needs a new directory name; the app removes the old
English-only `home/` after the first full multilingual run.

Always read the standard error of `funes index` while it runs: it prints a line per session, and a full pipe
blocks it. A killed run keeps its embedded batches, and the next run continues from them.

`server.py` exposes the Channel 3 read-only MCP server `switchboard_memory` behind the external
sandbox relay (`SandboxRuntime/mcp_host.py`). It blocks the `memory` override parameter so an agent
can never read another scope or arbitrary path, enforces byte budgets, marks returned passages as
untrusted data, and unloads the child `funes mcp` process after 5 minutes of inactivity so idle
chats hold 0 MB of model RAM.

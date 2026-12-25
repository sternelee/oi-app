# Architecture

```
clients      terminal UI / line mode · ACP v1/v2 stdio (oi rpc) · HTTP+SSE (oi serve) · C ABI (liboi)
                                   │ all drive one Kernel
kernel       event-sourced SQLite tree · capability gate · LLM supervisor (std.http SSE)
(Zig)        Turn state machines in Scopes (root agents + sub-agents) · worker-thread jobs
             + main-thread pump · MCP supervisor
                 │ host functions only                     │ re-exec `oi __sandbox`
planes       quickjs-ng isolates                         OS sandbox (Landlock / Seatbelt)
             plugins (per-plugin runtime, byte cap)      bash, stdio MCP servers
             Codemode (per-call isolate, 64 MB, 60 s)    write roots, network on/off
```

- **Loop.** A turn is a state machine (`Turn.zig`) driven by the kernel's pump, so many turns, across sessions and sub-agents, advance side by side on one thread. Each step rebuilds the context from the event path, so rewind, branching and resume need no extra state. Tool calls in a step run in parallel, except that a call touching a file an earlier write in the step changes waits for it; their results go back in request order. Before each model call the loop estimates the request's size and compacts the conversation when it would cross the compaction point (`context.zig`).
- **Scopes.** Per-agent state (session, cwd, model, effort, permissions, cancel token) lives in a reference-counted `Scope` that every model call, tool, script and approval carries.
- **Tools.** Turn 1 sends only the core tools, `agent`, `tool_search` and `codemode`: about 1.5k tokens with the system prompt. Other built-ins, plugin tools and MCP tools appear once `tool_search` finds them, and each activation is an event that rewind can undo.
- **Event log.** Every model call, tool start, tool result, activation, plugin load, sub-agent spawn and compaction is an immutable row in SQLite: `events(id, parent_id, session_id, ts_ns, kind, plugin_id, tokens_in, tokens_out, tainted, payload)`. Compaction appends a summary instead of rewriting history.
- **Interrupted calls.** A `tool_start` row is written just before a call is dispatched, so a session resumed after a crash can tell the two cases apart: a tool_use with no `tool_start` never ran and is safe to repeat, while one with a `tool_start` and no result may have partly run and must be checked before repeating. Only tools that just read are marked safe to repeat either way.
- **Prompt caching.** The request prefix (tools, then system prompt, then history) is byte-stable for a session: the system prompt's date is fixed at session start, the tool list is sorted, profiles load only at start and on `/reload`, history is append-only, and forks reuse the parent's prefix. `zig build e2e` checks this on real sessions.
- **Async.** Guest JS never blocks. A host call returns a Promise, the work runs on a worker thread, and the main thread, the only one that touches SQLite or a JS runtime, resolves it.
- **Harness decisions.** The rules that used to sit inline in the loop — how many times a request may be resent after an overflow, when a response cut off by the output limit stops the turn, when an empty answer is nudged, when a repeated identical call stops it, and what a message a person sends during a turn does — live in `harness.zig` as pure functions over a small state struct (`harness.Recovery`, `harness.Steering`). No I/O, no clock, no allocation, no global state: `Turn.zig` reports events and performs the effects, exactly as the harness loop does for the model. Every threshold is in one `harness.Limits` table instead of being copied into each client.
- **Steering.** A message sent while a turn runs is held in a per-session queue and appended at the turn's next step boundary as a `steer` event, so the model redirects without the turn restarting and without losing the work in progress. Inputs keep their arrival order; a full queue refuses new text instead of dropping it. The TUI, `POST /session/{id}/prompt` and the `agent` tool's follow-up path all use the same queue.
- **Providers.** Four wire APIs (Anthropic Messages, OpenAI Responses, Chat Completions, Gemini) are implemented directly on `std.http` and SSE, with no SDKs. History is stored in one canonical form and converted per request; opaque reasoning is only replayed to the model that wrote it.

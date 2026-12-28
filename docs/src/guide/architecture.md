# Architecture

A message comes in from Telegram or Discord, gets processed by an LLM with tools, and a reply goes back out. Everything in between is Krill.

## System Layers

```mermaid
%%{init: {
  "theme": "base",
  "themeVariables": {
    "primaryColor": "#1a2e4a",
    "primaryTextColor": "#c8d8f0",
    "primaryBorderColor": "#4063d8",
    "lineColor": "#4a6490",
    "secondaryColor": "#0f1e33",
    "tertiaryColor": "#0b1524",
    "clusterBkg": "#0d1e35",
    "clusterBorder": "#2a3f66",
    "titleColor": "#82a0ff",
    "edgeLabelBackground": "#0f1e33",
    "fontFamily": "JuliaMono, IBM Plex Mono, Menlo, monospace",
    "fontSize": "15px"
  }
}}%%
graph TD
  subgraph T["Transport"]
    TG["Telegram\npolling · webhook"]
    DC["Discord\ngateway · REST"]
  end

  subgraph O["Orchestration"]
    MH["MessageHub\ninbound / outbound queues"]
    CM["ChannelManager\nretry · priority · dead letters"]
    SS["Sessions\nper-session locks · JSONL history"]
    DD["Deduplication\nbounded event-ID set"]
  end

  subgraph I["Intelligence"]
    SC["Session consumer\nhydrate · prompt → SSE stream → tool loop → persist"]
    TR["ToolRegistry\nlocal · memory · MCP · skills"]
    LM["LLM providers\nOpenAI · Gemini · Codex · OpenAI-compat"]
    MEM["Memory & Recall\nBM25/RRF · compaction · async dreaming"]
    CR["Cron · Subagents\nscheduled · background tasks"]
  end

  TG -->|InboundMessage| MH
  DC -->|InboundMessage| MH
  MH --> DD --> SS --> SC
  SC --> TR
  SC --> LM
  SC --> MEM
  SC --> CR
  SC -->|OutboundMessage / live edits| MH
  MH --> CM
  CM -->|send / upload| TG
  CM -->|send / upload| DC

  style T fill:#112240,stroke:#4063d8,stroke-width:1.5px,color:#c8d8f0
  style O fill:#0d1e35,stroke:#2a5298,stroke-width:1.5px,color:#c8d8f0
  style I fill:#0b1c30,stroke:#1e4080,stroke-width:1.5px,color:#c8d8f0
```

## Message Flow

```mermaid
%%{init: {
  "theme": "base",
  "themeVariables": {
    "primaryColor": "#1a2e4a",
    "primaryTextColor": "#c8d8f0",
    "primaryBorderColor": "#4063d8",
    "lineColor": "#4a6490",
    "secondaryColor": "#0f1e33",
    "tertiaryColor": "#122033",
    "activationBorderColor": "#4063d8",
    "activationBkgColor": "#162840",
    "actorBkg": "#0f1e33",
    "actorBorder": "#4063d8",
    "actorTextColor": "#c8d8f0",
    "actorLineColor": "#2a3f66",
    "signalColor": "#82a0ff",
    "signalTextColor": "#c8d8f0",
    "labelBoxBkgColor": "#0d1e35",
    "labelBoxBorderColor": "#2a3f66",
    "labelTextColor": "#c8d8f0",
    "loopTextColor": "#c8d8f0",
    "noteBkgColor": "#162840",
    "noteBorderColor": "#4063d8",
    "noteTextColor": "#c8d8f0",
    "fontFamily": "JuliaMono, IBM Plex Mono, Menlo, monospace",
    "fontSize": "15px"
  }
}}%%
sequenceDiagram
  participant P as Platform
  participant CH as Channel
  participant HUB as MessageHub
  participant SES as Session
  participant LLM as LLM
  participant TOOLS as Tools
  participant MGR as ChannelManager

  P->>CH: raw event (text / media / voice)
  CH->>HUB: normalized message
  HUB->>HUB: dedup check
  HUB->>SES: dequeue
  SES->>CH: hydrate_media (+ voice STT)
  SES->>SES: load history + bounded memory
  SES->>LLM: prompt (instructions + compacted context)
  LLM-->>CH: live SSE deltas (via LiveTurnStream)

  loop tool calls
    SES->>TOOLS: execute (live progress edit)
    TOOLS-->>SES: result (older bulky results cleared)
    SES->>LLM: continue
    LLM-->>CH: streamed deltas
  end

  SES->>SES: persist turns + async dreaming
  SES->>HUB: final reply (edits streamed msg)
  HUB->>MGR: dispatch
  MGR->>CH: send / edit
  CH->>P: delivered
```

## Tool Assembly

```mermaid
%%{init: {
  "theme": "base",
  "themeVariables": {
    "primaryColor": "#1a2e4a",
    "primaryTextColor": "#c8d8f0",
    "primaryBorderColor": "#4063d8",
    "lineColor": "#4a6490",
    "secondaryColor": "#0f1e33",
    "tertiaryColor": "#0b1524",
    "clusterBkg": "#0d1e35",
    "clusterBorder": "#2a3f66",
    "titleColor": "#82a0ff",
    "edgeLabelBackground": "#0f1e33",
    "fontFamily": "JuliaMono, IBM Plex Mono, Menlo, monospace",
    "fontSize": "15px"
  }
}}%%
graph LR
  subgraph NATIVE["Provider-native tools"]
    NS["web search\nOpenAI · Codex · Gemini"]
    NC["code interpreter\n(optional)"]
  end

  subgraph LOCAL["Local built-ins"]
    FT["file tools\nread · write · edit · list"]
    WF["web_fetch\nURL → markdown"]
    MM["memory & sessions\nBM25 recall · topics"]
    MSG["message · send_file\ntext & media uploads"]
    GH["github · google_workspace\nCLI wrappers"]
    EX["exec · claude_code · codex\n(optional)"]
    CR["cron · spawn tools\nschedule & subagents"]
  end

  subgraph SKILLS["Skills"]
    SK["context/skills/*/SKILL.md\nalways-on or on-demand"]
    BSK["built-in + ClawHub skills\nvalidated store"]
  end

  subgraph MCP["MCP servers"]
    MS1["stdio server\nnpx / uvx process"]
    MS2["HTTP server\nstreamable_http · sse"]
  end

  TR["ToolRegistry"]
  PC["PromptContext\nskill summaries +\nalways-on bodies"]
  SC["Session consumer"]

  NS --> SC
  NC --> SC
  FT --> TR
  WF --> TR
  MM --> TR
  MSG --> TR
  GH --> TR
  EX --> TR
  CR --> TR
  MS1 -->|mcp_name_tool| TR
  MS2 -->|mcp_name_tool| TR
  SK --> PC
  BSK --> PC
  TR --> SC
  PC --> SC

  style NATIVE fill:#112240,stroke:#9558b2,stroke-width:1.5px,color:#c8d8f0
  style LOCAL fill:#112240,stroke:#4063d8,stroke-width:1.5px,color:#c8d8f0
  style SKILLS fill:#0d1e35,stroke:#389826,stroke-width:1.5px,color:#c8d8f0
  style MCP fill:#0b1c30,stroke:#c58d16,stroke-width:1.5px,color:#c8d8f0
```

## Core Components

### `Types`

The runtime boundary types shared by all subsystems:

- `InboundMessage`, `OutboundMessage`
- content parts: `TextPart`, `BinaryPart`, `ToolCallPart`, `ToolResultPart`
- `DeliveryPolicy`, `ErrorEnvelope`
- tool lifecycle events


### `MessageHub`

`MessageHubState` decouples producers from consumers.

- inbound channel for normalized user/platform events
- outbound channel for generated replies or tool-originated messages
- blocking and non-blocking APIs for backpressure-aware wiring


### `ChannelManager`

`ChannelManagerState` owns outbound dispatch.

- sender registration by channel symbol
- retry / timeout / priority / `drop_if_late`
- dead-letter capture
- dispatch events and counters


### `ChannelInterface` & `Streaming`

`AbstractChannel` keeps integrations minimal: identify, normalize, send, edit (`edit_direct`), media hydration (`hydrate_media`), outbound uploads (`send_media_direct`), and start/stop. `LiveTurnStream` layers throttled SSE previews and live tool-step progress on top of channels that support editing.


### `Sessions`, `Memory`, and `MemorySearch`

Session history and durable assistant memory are separated on purpose (see [Memory & Long Context](memory.md)):

- `SessionStore` writes ordered turn history to JSONL (searchable via `sessions_search` / `sessions_read`)
- `MemoryStore` writes per-session `MEMORY.md` (bounded on prompt injection), `topics/<slug>.md`, `HISTORY.md`, and `state.json` (which also stores persisted rolling compaction summaries)
- `GlobalMemoryStore` writes a per-user `MEMORY.md` + `topics/` keyed by `user_id` — shared across all channels and sessions via `/remember` or `memory_write`
- `MemorySearch` provides pure-Julia BM25 indexing and optional hybrid RRF embeddings for the 5 memory/session recall tools


### `Tools`, `Skills`, and `MCP`

The intelligence surface is layered rather than monolithic.

- `ToolRegistry` holds local tool definitions and validation (including `send_file` and BM25 recall tools)
- skills provide markdown instructions — always-on or on-demand via `read_skill` (plus validated ClawHub community skills)
- MCP connections discover external tools and register them into the same registry

**Note:** Julia has no official MCP SDK. Krill's MCP client (`src/tools/mcp.jl`) implements JSON-RPC initialize / list / call over stdio and HTTP from scratch. It covers common cases well but may have edge-case issues with unusual servers. See [Known Limitations](features.md#Known-Limitations).


### `PromptContext`

Krill composes the instruction stack explicitly on every turn:

1. base system prompt
2. workspace bootstrap docs (`AGENTS.md`, `SOUL.md`, `USER.md`, `TOOLS.md`)
3. skill metadata summary
4. always-on skill bodies
5. global memory (`## User Profile`) — cross-channel user profile, written via `/remember`
6. bounded session memory (`## Session Memory`) — capped `MEMORY.md` index
7. memory recall guidance (`## Persistent Memory & Recall`) when memory tools are enabled
8. tool-output safety notice
9. runtime metadata (channel, session key, chat ID, UTC timestamp)


### `LLM`

- OpenAI Responses API (`OpenAIProvider`) with SSE streaming
- Gemini native `generateContent` / `streamGenerateContent` (`GeminiProvider`)
- ChatGPT / Codex OAuth Responses SSE (`CodexProvider`) with automatic token refresh
- OpenAI-compatible Chat Completions (`OpenAICompatProvider`, `GeminiOpenAICompatProvider`) for Ollama, vLLM, xAI, OpenRouter, and custom endpoints
- Audio transcription (`transcribe_audio`) via OpenAI-compatible `/audio/transcriptions`
- Context-window trimming, tool-result micro-compaction (`clear_old_tool_results!`), and persisted rolling compaction


### `Cron` and `Subagent`

Both inject work back into the same runtime rather than creating a separate orchestration layer.

- cron jobs publish synthetic inbound messages back into `MessageHub`
- subagents run in isolated sessions and inject a summarized result into the origin conversation

## `RuntimeState` — Composition Root

`RuntimeState(...)` is where the whole stack is assembled: channels, tool registry, MCP connections, prompt builder, LLM processor, streaming/multimodal hooks, memory tools and async dreaming, cron, and subagents. Startup and shutdown are owned here.

## Filesystem Layout

### Agent file sandbox (`<project>/context`)

| Path | Owned by | Purpose |
| --- | --- | --- |
| `SOUL.md`, `AGENTS.md`, `USER.md`, `TOOLS.md` | Prompt context | bootstrap docs injected into system prompt |
| `skills/` | Skills loader | context-local skill definitions |

The agent can read and write inside this directory. File tools are restricted to it by default.

### Krill internal state (`~/.krill`)

| Path | Owned by | Purpose |
| --- | --- | --- |
| `sessions/.../history.jsonl` | `SessionStore` | ordered user/assistant turns (searchable via BM25) |
| `memory/.../MEMORY.md` | `MemoryStore` | compact per-session memory index (bounded on injection) |
| `memory/.../topics/<slug>.md` | `MemoryStore` | on-demand session topic notes |
| `memory/.../HISTORY.md` | `MemoryStore` | archived consolidation batches |
| `memory/.../state.json` | `MemoryStore` | consolidation offsets & persisted rolling compaction summary |
| `global_memory/<user_id>/MEMORY.md` | `GlobalMemoryStore` | cross-channel user profile, written via `/remember` |
| `global_memory/<user_id>/topics/<slug>.md` | `GlobalMemoryStore` | cross-channel user topic notes |
| `cron/jobs.json` | `CronService` | persisted schedules |
| `skill_store/` | `SkillStore` | ClawHub quarantine, verified skills, and `manifest.json` |
| `dead_letters.jsonl` | `ChannelManager` | failed dispatch records |

Krill manages this directory itself — it is never exposed to the agent's file tools.


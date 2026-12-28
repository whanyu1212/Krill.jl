# Memory & Long Context

Krill separates **short-term conversation history**, **bounded always-on memory**, and **searchable long-term recall** so assistants stay sharp across thousands of turns without blowing up the context window.

## Architecture at a Glance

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
    "fontSize": "14px"
  }
}}%%
flowchart TD
  TURN["Inbound User Turn"] --> INJ["Bounded Prompt Injection\nMEMORY.md capped to max_injected_lines / chars"]
  INJ --> LOOP["LLM Tool Loop"]

  subgraph RECALL["On-Demand Recall (Pure-Julia BM25 + Optional RRF)"]
    MS["memory_search / memory_get / memory_write"]
    SS["sessions_search / sessions_read"]
  end

  subgraph CONTEXT["Long-Context Protection"]
    TC["Tool-Result Clearing\nclear_old_tool_results!"]
    RC["Persisted Rolling Compaction\nsaved in state.json"]
  end

  LOOP <--> RECALL
  LOOP --> CONTEXT
  LOOP --> PERSIST["Persist Turn to history.jsonl"]
  PERSIST --> DREAM["Async Background Dreaming\nconsolidate_session_memory!"]
  DREAM --> STORE["MEMORY.md · topics/*.md · HISTORY.md"]
  STORE -.-> INJ
  STORE -.-> RECALL

  style RECALL fill:#0d1e35,stroke:#389826,stroke-width:1.5px,color:#c8d8f0
  style CONTEXT fill:#112240,stroke:#c58d16,stroke-width:1.5px,color:#c8d8f0
```

## Two Memory Scopes

Krill maintains two complementary memory layers:

| Scope | Keyed by | How it updates | Prompt section |
| --- | --- | --- | --- |
| **Global user profile** | `user_id` (shared across Telegram, Discord, and all sessions) | Explicit `/remember <fact>` or `memory_write(scope="global")` | `## User Profile` |
| **Session memory** | `session_key` (isolated per chat or topic thread) | Automatic background consolidation ("dreaming") or `memory_write(scope="session")` | `## Session Memory` |

Both scopes support a compact **`MEMORY.md` index** plus optional **topic files** (`topics/<slug>.md`) for detailed project notes, preferences, or runbooks that shouldn't be injected on every turn.

## Bounded Prompt Injection

Instead of dumping an unbounded `MEMORY.md` into every prompt, Krill caps what is injected automatically via `bound_memory_for_prompt`:

- Default caps: **`max_injected_lines = 200`** and **`max_injected_chars = 12_000`**.
- `MEMORY.md` acts as a concise table of contents / active summary, while deeper notes live in `topics/*.md` and `HISTORY.md`.
- Whenever memory tools are enabled, Krill also injects `MEMORY_GUIDANCE_NOTICE` reminding the model to use its recall tools before guessing about prior conversations or facts.

## Pure-Julia BM25 Recall Tools

When `[memory] enable_memory_tools = true` (the default), Krill registers five zero-dependency recall and persistence tools backed by an in-process **BM25** search engine (`src/sessions/memory_search.jl`):

| Tool | Purpose |
| --- | --- |
| `memory_search` | BM25 (or hybrid BM25 + embeddings RRF) search across `MEMORY.md`, `topics/*.md`, `HISTORY.md`, and global memory |
| `memory_get` | Read a line-bounded slice of `MEMORY.md`, `HISTORY.md`, or a specific topic file (`topics/<slug>.md`) |
| `memory_write` | Write, append, or update a topic file or memory index (`scope="session"` or `"global"`) |
| `sessions_search` | Full-text BM25 search across persisted `history.jsonl` transcripts, with optional date-range filters (`after`, `before`) |
| `sessions_read` | Read a window of surrounding turns around a specific `turn_index` returned by `sessions_search` |

### Optional Hybrid Embeddings (BM25 + RRF)

BM25 works completely offline with zero extra API calls. If you also want semantic matching (for synonyms and paraphrases), enable hybrid **Reciprocal Rank Fusion (RRF)** embeddings:

```toml
[memory]
enable_embeddings  = true
embedding_provider = "openai"                 # "openai", "openai_compat", or "gemini"
embedding_model    = "text-embedding-3-small" # optional override
# embedding_api_key  = "$OPENAI_API_KEY"      # optional; falls back to provider key
# embedding_base_url = "https://api.openai.com/v1"
```

Embeddings are cached in memory via `make_cached_embedder` and fused with BM25 rankings using `rrf_fuse`.

## Three Layers of Long-Context Protection

1. **Tool-result clearing (micro-compaction)** — During multi-step tool loops, bulky outputs from older tool iterations (larger than `tool_clearing_threshold_chars`, default `1_500`) are replaced with compact placeholders while keeping the most recent `tool_clearing_keep_recent` (default `2`) tool rounds intact (`clear_old_tool_results!`).
2. **Persisted rolling compaction** — When session history exceeds `max_context_tokens` (default `64_000`), older turns are summarized into a rolling summary persisted in `state.json`. Subsequent turns reuse the cached summary instead of re-summarizing dropped history from scratch on every message.
3. **Async "dreaming" consolidation** — After a turn finishes, when new un-consolidated turns cross `consolidation_threshold_tokens` (default `2_000`), Krill runs `consolidate_session_memory!` in a background task (`async_consolidation = true` in `krill.toml`) so replies return immediately while memory updates and archives to `HISTORY.md` asynchronously.

## Configuration

### `krill.toml`

```toml
[llm]
max_context_tokens            = 64000

[profile.tools]
memory                        = true
memory_consolidation          = true

[memory]
enable_memory_tools           = true        # memory_search/get/write + sessions_search/read
max_injected_lines            = 200         # cap always-injected MEMORY.md index
max_injected_chars            = 12000
enable_compaction             = true        # persisted rolling compaction
enable_tool_clearing          = true        # clear bulky older tool outputs in tool loops
tool_clearing_keep_recent     = 2
tool_clearing_threshold_chars = 1500
async_consolidation           = true        # background "dreaming" without blocking replies
enable_embeddings             = false       # optional hybrid BM25 + RRF embeddings
# embedding_provider          = "openai"    # "openai", "openai_compat", or "gemini"
# embedding_model             = "text-embedding-3-small"
```

### Julia (`MemoryConfig`)

```julia
agent = Agent(provider;
    max_context_tokens = 64_000,
    memory = MemoryConfig(
        enable                        = true,
        enable_consolidation          = true,
        consolidation_threshold_tokens = 2_000,
        enable_memory_tools           = true,
        max_injected_lines            = 200,
        max_injected_chars            = 12_000,
        enable_tool_clearing          = true,
        tool_clearing_keep_recent     = 2,
        tool_clearing_threshold_chars = 1_500,
        async_consolidation           = true,
        enable_embeddings             = false,
    ),
)
```

| Field | `MemoryConfig` default | `krill.toml` default | Meaning |
| --- | --- | --- | --- |
| `enable` | `true` | `true` (`profile.tools.memory`) | Enable per-session memory injection and storage |
| `enable_consolidation` | `true` | `true` (`profile.tools.memory_consolidation`) | Enable LLM-driven memory consolidation |
| `consolidation_threshold_tokens` | `2_000` | `2000` | Minimum new turn tokens before triggering consolidation |
| `enable_memory_tools` | `true` | `true` | Register the 5 BM25 memory/session recall tools |
| `max_injected_lines` | `200` | `200` | Maximum lines of `MEMORY.md` injected per turn |
| `max_injected_chars` | `12_000` | `12000` | Maximum characters of `MEMORY.md` injected per turn |
| `enable_tool_clearing` | `true` | `true` | Replace bulky older tool results during multi-step tool loops |
| `tool_clearing_keep_recent` | `2` | `2` | Number of most recent tool rounds left untouched |
| `tool_clearing_threshold_chars` | `1_500` | `1500` | Minimum tool-output size eligible for clearing |
| `async_consolidation` | `false` | `true` | Run consolidation asynchronously after replying ("dreaming") |
| `enable_embeddings` | `false` | `false` | Fuse vector embeddings with BM25 via RRF |

## On-Disk Layout (`~/.krill/`)

```text
~/.krill/
├── sessions/
│   └── <session_key>/
│       └── history.jsonl        # Append-only turn history (searchable via sessions_search)
├── memory/
│   └── <session_key>/
│       ├── MEMORY.md            # Compact index injected each turn (bounded)
│       ├── HISTORY.md           # Archived consolidation batches
│       ├── state.json           # Consolidation offsets + persisted rolling compaction summary
│       └── topics/
│           └── <slug>.md        # Deep topic notes (loaded on demand via memory_get)
└── global_memory/
    └── <user_id>/
        ├── MEMORY.md            # Cross-channel user profile (/remember)
        └── topics/
            └── <slug>.md        # Cross-channel user topic notes
```

## Next Steps

- See [Prompt Construction](prompt_construction.md) to see exactly where `## User Profile`, `## Session Memory`, and `## Persistent Memory & Recall` sit in the composed prompt.
- See [API Reference](../api/reference.md#Sessions-and-Memory) for `MemoryStore`, `GlobalMemoryStore`, `BM25Index`, and `search_memory`.

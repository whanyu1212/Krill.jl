# Roadmap

Planned work, loosely prioritized. Nothing here is committed — priorities shift. Open an issue if something matters to you.

## Recently Shipped

- **Additional LLM providers (#36)** — `OpenAICompatProvider` (Ollama, vLLM, LM Studio, xAI/Grok, OpenRouter) and `CodexProvider` (ChatGPT OAuth subscription)
- **Live SSE streaming & tool progress (#37)** — Incremental edit-in-place replies and live tool status indicators on Telegram and Discord
- **Multimodal input, voice transcription & outbound media (#38)** — Telegram/Discord media hydration, Whisper/OpenAI STT voice transcription, and the `send_file` upload tool
- **BM25 memory recall, persisted compaction & async dreaming (#39)** — Pure-Julia BM25 + optional RRF embeddings, 5 recall tools, bounded `MEMORY.md` injection, tool-result clearing, rolling compaction, and async consolidation
- **Parallel tests, precompilation & JET static analysis (#40)** — Sharded test runner, PrecompileTools workload, and CI `JET.report_package` gate

## Near-term

- **Native Anthropic Claude provider** — First-class `AnthropicProvider` targeting the Messages API with SSE streaming, tool use, multimodal input, and prompt caching
- **Telegram outbound message chunking** — Automatic splitting for replies exceeding Telegram's 4096-character limit (matching Discord)
- **File read size cap** — Configurable limit in `read_file` to prevent context blowout on huge files
- **Per-session rate limiting** — Throttle LLM calls per user/session to protect against runaway loops or abuse
- **Profile-based tool loadouts** — Named tool profiles (`coding`, `research`, `minimal`) to reduce schema payload size and inference latency
- **Per-tool permission controls** — Per-session allowlist/denylist without restarting or editing config

## Medium-term

- **More channels** — Slack (Socket Mode / Events API) and WhatsApp (Twilio / Meta Cloud API)
- **Agent harness expansion** — `before_llm`/`after_llm` and `on_error` hooks, headless `run_once()` entry point, and deterministic session replay for regression testing
- **Chat-mediated Claude Code approvals** — Pause for user approval when Claude Code needs permission, via file-based IPC
- **Image generation output** — Display OpenAI `image_generation` results directly in Telegram/Discord
- **Structured output** — JSON Schema validation on LLM responses before tool dispatch
- **MCP stress testing** — Dedicated test harness for adversarial transport conditions; replace custom client when an official Julia MCP SDK exists

## Longer-term

- **Real-time voice conversations** — Bidirectional audio streaming over Realtime / Live APIs
- **Versioned context directory** — Migration layer for evolving skill and bootstrap doc schemas
- **Web dashboard** — Local read-only UI for browsing session history, memory topics, and cron jobs
- **Platform comparison** — Benchmark and document deployments on Fly.io, Railway, and bare VPS alongside GCP

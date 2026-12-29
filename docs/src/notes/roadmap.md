# Roadmap

Planned work, loosely prioritized. Nothing here is committed — priorities shift. Open an issue if something matters to you.

## Recently Shipped

- **Guardrails, rate limiting & per-session tool policies** — Configurable `read_file` byte/character caps, sliding-window per-session/per-user rate limiting, named tool profiles (`full`, `coding`, `research`, `minimal`, plus custom TOML profiles), and persisted `/profile` & `/tools` slash commands
- **Additional LLM providers (#36)** — `OpenAICompatProvider` (Ollama, vLLM, LM Studio, xAI/Grok, OpenRouter) and `CodexProvider` (ChatGPT OAuth subscription)
- **Live SSE streaming & tool progress (#37)** — Incremental edit-in-place replies and live tool status indicators on Telegram and Discord
- **Multimodal input, voice transcription & outbound media (#38)** — Telegram/Discord media hydration, Whisper/OpenAI STT voice transcription, and the `send_file` upload tool
- **BM25 memory recall, persisted compaction & async dreaming (#39)** — Pure-Julia BM25 + optional RRF embeddings, 5 recall tools, bounded `MEMORY.md` injection, tool-result clearing, rolling compaction, and async consolidation
- **Parallel tests, precompilation & JET static analysis (#40)** — Sharded test runner, PrecompileTools workload, and CI `JET.report_package` gate

## Near-term

- **More channels** — Slack (Socket Mode / Events API) and WhatsApp (Twilio / Meta Cloud API)
- **Agent harness expansion** — `before_llm`/`after_llm` and `on_error` hooks, headless `run_once()` entry point, and deterministic session replay for regression testing
- **Image generation output** — Display OpenAI `image_generation` results directly in Telegram/Discord
- **Structured output** — JSON Schema validation on LLM responses before tool dispatch

## Medium-term

- **MCP stress testing** — Dedicated test harness for adversarial transport conditions; replace custom client when an official Julia MCP SDK exists
- **Chat-mediated interactive approvals** — Pause for user approval in chat before running high-risk shell or external actions

## Longer-term

- **Real-time voice conversations** — Bidirectional audio streaming over Realtime / Live APIs
- **Versioned context directory** — Migration layer for evolving skill and bootstrap doc schemas
- **Web dashboard** — Local read-only UI for browsing session history, memory topics, and cron jobs
- **Platform comparison** — Benchmark and document deployments on Fly.io, Railway, and bare VPS alongside GCP

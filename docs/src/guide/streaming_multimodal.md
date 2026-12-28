# Streaming & Multimodal

Krill streams incremental replies with live tool-execution progress on Telegram and Discord, hydrates inbound images, documents, and voice notes automatically, and lets the agent send files back into chat.

## Live SSE Streaming & Tool Progress

Instead of making users stare at a typing indicator during long answers or multi-tool turns, `LiveTurnStream` renders tool activity and token deltas into a **single chat message edited in place** (`edit_direct`), rate-limited to stay safely within platform edit quotas.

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
    "fontSize": "14px"
  }
}}%%
sequenceDiagram
  participant LLM as LLM Provider (SSE)
  participant LOOP as Tool Loop
  participant STR as LiveTurnStream
  participant CH as Telegram / Discord

  LOOP->>STR: on_tool_start!("web_fetch", args)
  STR->>CH: send_direct("⏳ web_fetch ...") -> msg_id
  LOOP->>STR: on_tool_done!("web_fetch", 420ms)
  STR->>CH: edit_direct(msg_id, "✓ web_fetch (420ms)")

  loop SSE text deltas
    LLM-->>STR: on_text_delta!(chunk)
    STR->>CH: throttled edit_direct(msg_id, preview + "▌")
  end

  LOOP->>CH: Final formatted OutboundMessage edits msg_id
```

### What Happens During a Turn

1. **Tool progress** — When `show_tool_progress = true`, up to 5 recent tool calls appear with compact argument summaries (`format_tool_args_summary`) and elapsed durations (`420ms`, `2.3s`).
2. **Throttled in-place edits** — Incoming SSE text chunks are buffered and flushed at most once every `edit_interval_s` (default `0.7s`) with a trailing cursor (`▌`). Preview lengths are automatically bounded (`3800` chars on Telegram, `1850` on Discord), with automatic failure backoff if the platform rate-limits edits.
3. **Clean finalization** — When the turn finishes, `stream_message_id` hands the streamed message ID to the outbound dispatcher so the final formatted Markdown/HTML reply edits the **exact same message** without duplicating output.

### Streaming Configuration

In `krill.toml`:

```toml
[llm]
stream                    = true   # enable SSE streaming + edit-in-place replies
stream_edit_interval_s    = 0.7    # minimum seconds between chat message edits
stream_show_tool_progress = true   # show live tool call status lines
```

In Julia (`StreamingConfig`):

```julia
agent = Agent(provider;
    streaming = StreamingConfig(
        enable             = true,
        edit_interval_s    = 0.7,
        show_tool_progress = true,
        cursor             = "▌",
    ),
)
```

## Multimodal Media, Voice Transcription & Outbound Uploads

Krill handles binary attachments end-to-end across both Telegram and Discord: downloading inbound media within a strict byte cap, transcribing voice notes to text, forwarding multimodal parts to the LLM, and uploading files back to chat.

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
flowchart LR
  IN["Inbound Attachment\nphoto · PDF · voice · audio"] --> HYD["hydrate_media\nTelegram getFile / Discord stream-cap\n(max_media_bytes = 20 MB)"]
  HYD -->|"audio/* (voice note)"| STT["transcribe_audio\nPOST /audio/transcriptions"]
  HYD -->|"image/* · application/pdf"| LLM["LLM Turn\nmultimodal input"]
  STT -->|"persisted transcript"| LLM
  LLM -->|"send_file tool"| OUT["send_media_direct\nTelegram multipart / Discord file upload"]
```

### Inbound Media Hydration

- **Telegram** (`TelegramChannel` and `TelegramWebhookChannel`): normalizes photos (largest `PhotoSize`), documents, voice notes, audio, video, and stickers into `BinaryPart` items with `tg://file/<file_id>` URIs, then downloads bytes lazily via `get_file` + `download_file` enforcing `max_media_bytes` before and after download.
- **Discord** (`DiscordChannel`): normalizes message attachments into `BinaryPart` items and downloads them via `discord_download_attachment`, enforcing `max_media_bytes` both from `Content-Length` and while streaming the response body.
- **Provider compatibility**: Gemini receives native inline binary parts (including images, PDFs, and audio). For OpenAI / Codex Responses API, images and supported files are forwarded directly, while raw `audio/*` parts are safely replaced with text placeholders once transcribed so requests never fail with unsupported MIME errors.

### Voice Note Transcription (STT)

When `enable_voice_transcription = true` and an inbound `audio/*` attachment (such as a Telegram voice note or Discord audio clip) is hydrated:

1. Krill calls `transcribe_audio` against an OpenAI-compatible `POST /audio/transcriptions` endpoint (default model `gpt-4o-mini-transcribe`).
2. If `transcription_api_key` is omitted, Krill reuses `OPENAI_API_KEY` (or the OpenAI provider's key).
3. The transcript is injected into the turn **and persisted to session history**, so follow-up turns and `sessions_search` remember what was said in the voice note.

### Outbound Media Uploads (`send_file`)

When local built-in tools are enabled alongside a media-capable channel, Krill registers the `send_file` tool so the agent can send images, charts, PDFs, audio, or workspace files directly back into the invoking chat:

- Automatically infers MIME type from file extension (or accepts an explicit `media_type` and `caption`).
- Respects `builtin_restrict_to_workspace` and enforces `max_media_bytes`.
- Routes to Telegram (`send_photo`, `send_document`, `send_voice`, `send_audio`) or Discord (`discord_send_file`) matching the channel where the tool was invoked.

### Multimodal Configuration

In `krill.toml`:

```toml
[multimodal]
enable_media_download      = true
max_media_bytes            = 20971520    # 20 MB cap for inbound & outbound media
enable_voice_transcription = true
transcription_model        = "gpt-4o-mini-transcribe"
# transcription_api_key    = "$OPENAI_API_KEY"
# transcription_base_url   = "https://api.openai.com/v1"
# transcription_language   = "en"
```

In Julia (`MultimodalConfig`):

```julia
agent = Agent(provider;
    multimodal = MultimodalConfig(
        enable_media_download      = true,
        max_media_bytes            = 20 * 1024 * 1024,
        enable_voice_transcription = true,
        transcription_model        = "gpt-4o-mini-transcribe",
        transcription_language     = "en",
    ),
)
```

## Next Steps

- See [LLM Providers](providers.md) for streaming and multimodal details by provider.
- See [API Reference](../api/reference.md#Live-Streaming) for `LiveTurnStream`, `hydrate_media`, `send_media_direct`, and `transcribe_audio`.

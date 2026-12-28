# LLM Providers

Krill talks to four provider backends behind one shared `AbstractLLMProvider` interface. Switching models or backends is a `[provider]` edit in `krill.toml` — your tools, memory, streaming, and channels stay the same.

## Provider Overview

| Provider | `krill.toml` name | Endpoint | Auth | SSE Streaming | Multimodal Input | Provider-Native Tools |
| --- | --- | --- | --- | :---: | :---: | --- |
| **OpenAI** | `"openai"` | `POST /v1/responses` | `OPENAI_API_KEY` | Yes | Images, files, audio (via STT) | `web_search`, `code_interpreter` |
| **Gemini (native)** | `"gemini"` / `"google"` | `POST /v1beta/models/{m}:generateContent` | `GEMINI_API_KEY` | Yes | Images, audio, PDFs, files | `googleSearch`, `urlContext`, `codeExecution` |
| **Codex OAuth** | `"codex"` / `"openai_codex"` | ChatGPT Codex Responses SSE | `~/.codex/auth.json` (`codex login`) | Always (SSE) | Images, files, audio (via STT) | `web_search` |
| **OpenAI-Compatible** | `"openai_compat"` | `POST {base_url}/chat/completions` | Optional `api_key` + custom `headers` | Yes | Images, text | Model-dependent (`extra_body`) |
| **Gemini OpenAI-Compat** | _(Julia API)_ | Gemini `/openai/chat/completions` | `GEMINI_API_KEY` | Yes | Images, text | — |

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
  AG["Agent / Tool Loop\nchat_completion(provider, input; stream, on_delta)"]

  subgraph PROV["AbstractLLMProvider Backends"]
    OAI["OpenAIProvider\nResponses API"]
    GEM["GeminiProvider\nNative generateContent"]
    CDX["CodexProvider\nChatGPT OAuth SSE"]
    CMP["OpenAICompatProvider\nxAI · OpenRouter · Ollama · vLLM"]
  end

  RES["Normalized LLMResponse\ntext · tool_calls · usage"]

  AG --> OAI & GEM & CDX & CMP
  OAI & GEM & CDX & CMP --> RES

  style PROV fill:#0d1e35,stroke:#4063d8,stroke-width:1.5px,color:#c8d8f0
```

## OpenAI (`OpenAIProvider`)

Uses OpenAI's stateful/stateless **Responses API** (`POST /v1/responses`) with built-in web search, code interpreter, tool calling, and SSE streaming.

```toml
[provider]
name    = "openai"
model   = "gpt-5.4"
api_key = "$OPENAI_API_KEY"
# base_url = "https://api.openai.com/v1"   # optional override
```

```julia
provider = OpenAIProvider(
    api_key = ENV["OPENAI_API_KEY"],
    model   = "gpt-5.4",
)
```

When `[profile.tools] provider_builtins = true`, Krill enables OpenAI's `web_search` and `code_interpreter` automatically.

## Gemini (`GeminiProvider`)

Uses Google's native **Gemini API** (`generateContent` / `streamGenerateContent`) with native multimodal parts (including raw audio and PDFs), tool declarations, and Google Search grounding.

```toml
[provider]
name    = "gemini"          # "google" is also accepted
model   = "gemini-3.1-pro-preview"
api_key = "$GEMINI_API_KEY"
```

```julia
provider = GeminiProvider(
    api_key = ENV["GEMINI_API_KEY"],
    model   = "gemini-3-flash-preview",
)
```

When `provider_builtins = true`, Krill enables `googleSearch`, `urlContext`, and `codeExecution`.

::: tip
If you prefer calling Gemini through Google's OpenAI-compatible Chat Completions endpoint from Julia, use `GeminiOpenAICompatProvider(api_key = ENV["GEMINI_API_KEY"], model = "gemini-2.5-flash")`.
:::

## ChatGPT / Codex Subscription (`CodexProvider`)

Run Krill using your existing ChatGPT Plus/Pro OAuth credentials without a separate API key. Authenticate once with the Codex CLI so `~/.codex/auth.json` exists:

```bash
codex login
```

Then point `[provider]` at `"codex"`:

```toml
[provider]
name      = "codex"         # also accepts "openai_codex" / "openai-codex"
model     = "gpt-5.4"
# auth_path = "~/.codex/auth.json"   # optional; defaults to $CODEX_HOME/auth.json
```

```julia
provider = CodexProvider(model = "gpt-5.4")
```

Key behaviors:
- Reads OAuth tokens from `~/.codex/auth.json` (or `$CODEX_HOME/auth.json`) via `load_codex_auth`.
- Refreshes expired access tokens automatically via `auth.openai.com/oauth/token` under a thread-safe lock.
- Uses the stateless Responses SSE backend (`store = false`), so multi-turn context and tool loops work identically to `OpenAIProvider`.

## OpenAI-Compatible Endpoints (`OpenAICompatProvider`)

Connect any provider or local runtime that speaks OpenAI **Chat Completions** (`POST /chat/completions`) — including **Ollama**, **vLLM**, **LM Studio**, **xAI (Grok)**, and **OpenRouter**.

### Cloud example (xAI / OpenRouter)

```toml
[provider]
name     = "openai_compat"   # also accepts "openai-compat" / "openai_compatible"
base_url = "https://api.x.ai/v1"
model    = "grok-4"
api_key  = "$XAI_API_KEY"

# Optional extra HTTP headers or request body fields:
# [provider.headers]
# HTTP-Referer = "https://example.com"
# [provider.extra_body]
# reasoning_effort = "medium"
```

### Local model example (Ollama / vLLM / LM Studio)

For unauthenticated local servers, `api_key` can be omitted or left empty:

```toml
[provider]
name     = "openai_compat"
base_url = "http://localhost:11434/v1"
model    = "qwen2.5:14b"
```

```julia
provider = OpenAICompatProvider(
    base_url = "http://localhost:11434/v1",
    model    = "qwen2.5:14b",
)
```

## Retries and Resilience

Every provider respects `RetryConfig` for transient HTTP errors (`408`, `429`, `500`, `502`, `503`, `504`, `529`) with exponential backoff and jitter:

```julia
agent = Agent(provider;
    retry = RetryConfig(
        max_retries  = 5,
        base_delay_s = 1.0,
        max_delay_s  = 60.0,
    ),
)
```

Truncated SSE streams and malformed tool-call payloads are detected and surfaced cleanly rather than dispatching partial arguments.

## Next Steps

- See [Configuration](configuration.md) for full `krill.toml` options and environment variable expansion.
- See [Streaming & Multimodal](streaming_multimodal.md) for live SSE replies, tool progress, and media handling across providers.
- See [API Reference](../api/reference.md#LLM-Providers) for constructor signatures and `chat_completion` details.

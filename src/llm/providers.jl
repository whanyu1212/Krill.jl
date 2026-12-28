"""
    AbstractLLMProvider

Abstract supertype for LLM API providers (OpenAI, Gemini, etc.).
"""
abstract type AbstractLLMProvider end

"""
    OpenAIAPIError <: Exception

Error raised for OpenAI API failures.
`retriable=true` indicates the error is suitable for retry with backoff.
"""
struct OpenAIAPIError <: Exception
    method::String
    description::String
    code::Int
    retriable::Bool
end

function Base.showerror(io::IO, err::OpenAIAPIError)
    retry = err.retriable ? "retriable" : "non-retriable"
    print(io, "OpenAI API error in ", err.method, " (", err.code, ", ", retry, "): ", err.description)
end

"""
    OpenAIProvider(; api_key, base_url, model, request, max_retries, retry_base_seconds)

Minimal OpenAI Responses API provider backed by `HTTP.request`.
"""
struct OpenAIProvider <: AbstractLLMProvider
    api_key::String
    base_url::String
    model::String
    request::Function
    max_retries::Int
    retry_base_seconds::Float64
end

"""
    GeminiProvider(; api_key, base_url, model, request, max_retries, retry_base_seconds)

Native Gemini API provider backed by `HTTP.request` and
`POST /v1beta/models/{model}:generateContent`.

Reference: https://ai.google.dev/api/rest/v1beta/models/generateContent
"""
struct GeminiProvider <: AbstractLLMProvider
    api_key::String
    base_url::String
    model::String
    request::Function
    max_retries::Int
    retry_base_seconds::Float64
end

"""
    GeminiOpenAICompatProvider(; api_key, base_url, model, request, max_retries, retry_base_seconds, extra_body)

Gemini provider using Google's OpenAI-compatible `chat/completions` endpoint.

Reference: https://ai.google.dev/gemini-api/docs/openai
"""
struct GeminiOpenAICompatProvider <: AbstractLLMProvider
    api_key::String
    base_url::String
    model::String
    request::Function
    max_retries::Int
    retry_base_seconds::Float64
    extra_body::Union{Nothing,Dict{String,Any}}
end

"""
    OpenAICompatProvider(; base_url, model, api_key="", request, max_retries, retry_base_seconds, extra_body, headers)

Generic OpenAI-compatible `POST /chat/completions` provider for xAI (Grok),
OpenRouter, Ollama, vLLM, LM Studio, or any OpenAI Chat Completions endpoint.
`api_key` may be empty for unauthenticated local servers.
"""
struct OpenAICompatProvider <: AbstractLLMProvider
    api_key::String
    base_url::String
    model::String
    request::Function
    max_retries::Int
    retry_base_seconds::Float64
    extra_body::Union{Nothing,Dict{String,Any}}
    headers::Dict{String,String}
end

const _ChatCompletionsProvider = Union{OpenAICompatProvider,GeminiOpenAICompatProvider}

"""
    CodexProvider(; auth_path, access_token, refresh_token, account_id, base_url, token_url, client_id, model, request, max_retries, retry_base_seconds)

ChatGPT/Codex OAuth subscription provider backed by
`POST https://chatgpt.com/backend-api/codex/responses` (SSE streaming, stateless `store=false`).
Reads OAuth credentials from `~/.codex/auth.json` (or `\$CODEX_HOME/auth.json`) created by `codex login`
and refreshes expired access tokens automatically via `auth.openai.com/oauth/token`.
"""
mutable struct CodexProvider <: AbstractLLMProvider
    access_token::String
    refresh_token::Union{Nothing,String}
    id_token::Union{Nothing,String}
    account_id::Union{Nothing,String}
    auth_path::Union{Nothing,String}
    base_url::String
    token_url::String
    client_id::String
    model::String
    request::Function
    max_retries::Int
    retry_base_seconds::Float64
    auth_lock::ReentrantLock
    raw_auth_doc::Dict{String,Any}
end

function _validate_provider_args(api_key, env_name, max_retries, retry_base_seconds)
    isempty(api_key) && throw(ArgumentError("Missing $env_name (or pass api_key explicitly)"))
    max_retries < 0 && throw(ArgumentError("max_retries must be >= 0"))
    retry_base_seconds < 0 && throw(ArgumentError("retry_base_seconds must be >= 0"))
end

function _validate_retry_args(max_retries, retry_base_seconds)
    max_retries < 0 && throw(ArgumentError("max_retries must be >= 0"))
    retry_base_seconds < 0 && throw(ArgumentError("retry_base_seconds must be >= 0"))
end

function OpenAIProvider(;
    api_key::AbstractString = get(ENV, "OPENAI_API_KEY", ""),
    base_url::AbstractString = "https://api.openai.com/v1",
    model::AbstractString = "gpt-5.4-mini",
    request::Function = HTTP.request,
    max_retries::Int = 3,
    retry_base_seconds::Real = 0.5,
)
    _validate_provider_args(api_key, "OPENAI_API_KEY", max_retries, retry_base_seconds)
    return OpenAIProvider(
        String(api_key), rstrip(String(base_url), '/'), String(model),
        request, max_retries, Float64(retry_base_seconds),
    )
end

function GeminiProvider(;
    api_key::AbstractString = get(ENV, "GEMINI_API_KEY", ""),
    base_url::AbstractString = "https://generativelanguage.googleapis.com/v1beta",
    model::AbstractString = "gemini-3-flash-preview",
    request::Function = HTTP.request,
    max_retries::Int = 3,
    retry_base_seconds::Real = 0.5,
)
    _validate_provider_args(api_key, "GEMINI_API_KEY", max_retries, retry_base_seconds)
    return GeminiProvider(
        String(api_key), rstrip(String(base_url), '/'), String(model),
        request, max_retries, Float64(retry_base_seconds),
    )
end

function GeminiOpenAICompatProvider(;
    api_key::AbstractString = get(ENV, "GEMINI_API_KEY", ""),
    base_url::AbstractString = "https://generativelanguage.googleapis.com/v1beta/openai",
    model::AbstractString = "gemini-3-flash-preview",
    request::Function = HTTP.request,
    max_retries::Int = 3,
    retry_base_seconds::Real = 0.5,
    extra_body::Union{Nothing,Dict{String,Any}} = nothing,
)
    _validate_provider_args(api_key, "GEMINI_API_KEY", max_retries, retry_base_seconds)
    return GeminiOpenAICompatProvider(
        String(api_key), rstrip(String(base_url), '/'), String(model),
        request, max_retries, Float64(retry_base_seconds), extra_body,
    )
end

function OpenAICompatProvider(;
    base_url::AbstractString,
    model::AbstractString,
    api_key::AbstractString = "",
    request::Function = HTTP.request,
    max_retries::Int = 3,
    retry_base_seconds::Real = 0.5,
    extra_body::Union{Nothing,AbstractDict} = nothing,
    headers::AbstractDict = Dict{String,String}(),
)
    clean_base = rstrip(strip(String(base_url)), '/')
    isempty(clean_base) && throw(ArgumentError("OpenAICompatProvider requires a non-empty `base_url`"))
    clean_model = strip(String(model))
    isempty(clean_model) && throw(ArgumentError("OpenAICompatProvider requires a non-empty `model`"))
    _validate_retry_args(max_retries, retry_base_seconds)

    resolved_extra =
        extra_body === nothing ? nothing : Dict{String,Any}(String(k) => v for (k, v) in pairs(extra_body))
    resolved_headers = Dict{String,String}(String(k) => String(v) for (k, v) in pairs(headers))

    return OpenAICompatProvider(
        String(api_key),
        clean_base,
        clean_model,
        request,
        max_retries,
        Float64(retry_base_seconds),
        resolved_extra,
        resolved_headers,
    )
end

function CodexProvider(;
    auth_path::Union{Nothing,AbstractString} = nothing,
    access_token::Union{Nothing,AbstractString} = nothing,
    refresh_token::Union{Nothing,AbstractString} = nothing,
    id_token::Union{Nothing,AbstractString} = nothing,
    account_id::Union{Nothing,AbstractString} = nothing,
    base_url::AbstractString = DEFAULT_CODEX_BASE_URL,
    token_url::AbstractString = DEFAULT_CODEX_TOKEN_URL,
    client_id::AbstractString = DEFAULT_CODEX_CLIENT_ID,
    model::AbstractString = DEFAULT_CODEX_MODEL,
    request::Function = HTTP.request,
    max_retries::Int = 3,
    retry_base_seconds::Real = 0.5,
)
    clean_base = rstrip(strip(String(base_url)), '/')
    isempty(clean_base) && throw(ArgumentError("CodexProvider requires a non-empty `base_url`"))
    clean_model = strip(String(model))
    isempty(clean_model) && throw(ArgumentError("CodexProvider requires a non-empty `model`"))
    _validate_retry_args(max_retries, retry_base_seconds)

    loaded_path = nothing
    raw_doc = Dict{String,Any}()
    resolved_access = access_token === nothing ? "" : strip(String(access_token))
    resolved_refresh = _nonempty_string_or_nothing(refresh_token)
    resolved_id = _nonempty_string_or_nothing(id_token)
    resolved_account = _nonempty_string_or_nothing(account_id)

    if isempty(resolved_access) && resolved_refresh === nothing
        loaded_path = auth_path === nothing ? default_codex_auth_path() : expanduser(String(auth_path))
        auth = load_codex_auth(loaded_path)
        resolved_access = auth.access_token
        resolved_refresh = auth.refresh_token
        resolved_id = auth.id_token
        if resolved_account === nothing
            resolved_account = auth.account_id
        end
        raw_doc = auth.raw_doc
    elseif auth_path !== nothing
        loaded_path = expanduser(String(auth_path))
        if isfile(loaded_path)
            auth = load_codex_auth(loaded_path)
            raw_doc = auth.raw_doc
            resolved_refresh === nothing && (resolved_refresh = auth.refresh_token)
            resolved_id === nothing && (resolved_id = auth.id_token)
            resolved_account === nothing && (resolved_account = auth.account_id)
        end
    end

    if resolved_account === nothing && !isempty(resolved_access)
        resolved_account = _extract_chatgpt_account_id(resolved_access)
    end
    if resolved_account === nothing && resolved_id !== nothing
        resolved_account = _extract_chatgpt_account_id(resolved_id)
    end

    if isempty(resolved_access) && resolved_refresh === nothing
        throw(ArgumentError("CodexProvider requires OAuth tokens (`access_token`, `refresh_token`, or `auth_path`)"))
    end

    return CodexProvider(
        String(resolved_access),
        resolved_refresh,
        resolved_id,
        resolved_account,
        loaded_path,
        clean_base,
        strip(String(token_url)),
        strip(String(client_id)),
        clean_model,
        request,
        max_retries,
        Float64(retry_base_seconds),
        ReentrantLock(),
        raw_doc,
    )
end

"""
    LLMUsage

Token accounting summary for a response.
"""
struct LLMUsage
    input_tokens::Int
    output_tokens::Int
    total_tokens::Int
    reasoning_tokens::Int
    cached_tokens::Int
end

"""
    LLMToolCall

Normalized function/tool call request returned by providers.
"""
struct LLMToolCall
    id::String
    name::String
    arguments::Dict{String,Any}
end

"""
    LLMResponse

LLM response payload with extracted text plus raw OpenAI response object.
"""
struct LLMResponse
    text::String
    usage::Union{Nothing,LLMUsage}
    raw::Any
    tool_calls::Vector{LLMToolCall}
    response_id::Union{Nothing,String}
end

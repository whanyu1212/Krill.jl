"""
    get_cfg(cfg::Dict, keys...; default=nothing)

Safely navigate a nested Dict by successive keys, returning `default` if any
key is missing.
"""
function get_cfg(cfg::Dict, keys...; default = nothing)
    v = cfg
    try
        for k in keys
            v = v[k]
        end
        return v
    catch e
        e isa KeyError || rethrow()
        return default
    end
end

function _normalize_provider_name(raw::AbstractString)
    n = lowercase(strip(String(raw)))
    if n == "google"
        return "gemini"
    elseif n in ("openai-compat", "openai_compatible", "openai-compatible")
        return "openai_compat"
    elseif n in ("openai_codex", "openai-codex")
        return "codex"
    end
    return n
end

"""
    make_provider(cfg::Dict) -> AbstractLLMProvider

Construct an LLM provider from a parsed `krill.toml` config dict.
Supported `[provider].name` values:
- `"openai"` (`OpenAIProvider`, uses `api_key` or `OPENAI_API_KEY`, optional `base_url`)
- `"gemini"` / `"google"` (`GeminiProvider`, uses `api_key` or `GEMINI_API_KEY`, optional `base_url`)
- `"openai_compat"` / `"openai-compat"` / `"openai_compatible"` (`OpenAICompatProvider`, requires `base_url` and `model`; optional `api_key`, `headers`, `extra_body`)
- `"codex"` / `"openai_codex"` / `"openai-codex"` (`CodexProvider`, ChatGPT OAuth subscription via `~/.codex/auth.json` or `auth_path`)
"""
function make_provider(cfg::Dict)
    raw_name = get_cfg(cfg, "provider", "name"; default = "openai")
    name = _normalize_provider_name(String(raw_name))
    model = strip(String(get_cfg(cfg, "provider", "model"; default = "")))
    base_url = strip(String(get_cfg(cfg, "provider", "base_url"; default = "")))

    if name == "openai"
        key = String(get_cfg(cfg, "provider", "api_key"; default = get(ENV, "OPENAI_API_KEY", "")))
        isempty(key) && error("No OpenAI API key — set provider.api_key in krill.toml or OPENAI_API_KEY in .env")
        m = isempty(model) ? "gpt-5.4-nano" : model
        @info "Provider: OpenAI" model=m
        return isempty(base_url) ? OpenAIProvider(api_key = key, model = m) :
               OpenAIProvider(api_key = key, base_url = base_url, model = m)
    elseif name == "gemini"
        key = String(get_cfg(cfg, "provider", "api_key"; default = get(ENV, "GEMINI_API_KEY", "")))
        isempty(key) && error("No Gemini API key — set provider.api_key in krill.toml or GEMINI_API_KEY in .env")
        m = isempty(model) ? "gemini-2.5-flash" : model
        @info "Provider: Gemini" model=m
        return isempty(base_url) ? GeminiProvider(api_key = key, model = m) :
               GeminiProvider(api_key = key, base_url = base_url, model = m)
    elseif name == "openai_compat"
        isempty(base_url) &&
            error("provider.base_url is required for openai_compat (e.g. \"https://api.x.ai/v1\")")
        isempty(model) && error("provider.model is required for openai_compat (e.g. \"grok-4\")")
        key = String(get_cfg(cfg, "provider", "api_key"; default = ""))
        raw_headers = get_cfg(cfg, "provider", "headers"; default = Dict{String,String}())
        raw_headers isa AbstractDict || error("provider.headers must be a TOML table")
        headers = Dict{String,String}(String(k) => String(v) for (k, v) in pairs(raw_headers))
        raw_extra = get_cfg(cfg, "provider", "extra_body"; default = nothing)
        raw_extra === nothing || raw_extra isa AbstractDict || error("provider.extra_body must be a TOML table")
        extra_body =
            raw_extra === nothing ? nothing : Dict{String,Any}(String(k) => v for (k, v) in pairs(raw_extra))
        @info "Provider: OpenAICompat" base_url=base_url model=model
        return OpenAICompatProvider(
            base_url = base_url,
            model = model,
            api_key = key,
            headers = headers,
            extra_body = extra_body,
        )
    elseif name == "codex"
        m = isempty(model) ? "gpt-5.4" : model
        auth_path_raw = get_cfg(cfg, "provider", "auth_path"; default = nothing)
        auth_path =
            (auth_path_raw === nothing || isempty(strip(String(auth_path_raw)))) ? nothing :
            String(auth_path_raw)
        account_id_raw = get_cfg(cfg, "provider", "account_id"; default = nothing)
        account_id =
            (account_id_raw === nothing || isempty(strip(String(account_id_raw)))) ? nothing :
            String(account_id_raw)
        token_url_raw = get_cfg(cfg, "provider", "token_url"; default = nothing)
        client_id_raw = get_cfg(cfg, "provider", "client_id"; default = nothing)
        kwargs = Dict{Symbol,Any}(
            :model => m,
            :auth_path => auth_path,
            :account_id => account_id,
        )
        isempty(base_url) || (kwargs[:base_url] = base_url)
        (token_url_raw === nothing || isempty(strip(String(token_url_raw)))) ||
            (kwargs[:token_url] = String(token_url_raw))
        (client_id_raw === nothing || isempty(strip(String(client_id_raw)))) ||
            (kwargs[:client_id] = String(client_id_raw))
        @info "Provider: Codex (ChatGPT OAuth)" model=m
        return CodexProvider(; kwargs...)
    else
        error(
            "Unknown provider name \"$raw_name\" in krill.toml — expected \"openai\", \"gemini\", \"openai_compat\", or \"codex\"",
        )
    end
end

"""
    provider_tools(provider::AbstractLLMProvider, cfg::Dict)

Return provider-specific built-in tool definitions (web search, code interpreter, etc.)
or `nothing` if provider builtins are disabled.
"""
function provider_tools(provider::AbstractLLMProvider, cfg::Dict)
    get_cfg(cfg, "profile", "tools", "provider_builtins"; default = true) || return nothing
    if provider isa OpenAIProvider
        return Any[
            Dict("type" => "web_search"),
            Dict("type" => "code_interpreter", "container" => Dict("type" => "auto")),
        ]
    elseif provider isa GeminiProvider
        return Any[
            Dict("googleSearch" => Dict{String,Any}()),
            Dict("urlContext" => Dict{String,Any}()),
            Dict("codeExecution" => Dict{String,Any}()),
        ]
    end
    return nothing
end

"""
    provider_include_fields(provider::AbstractLLMProvider)

Return provider-specific include fields for LLM responses, or `nothing`.
"""
function provider_include_fields(provider::AbstractLLMProvider)
    provider isa OpenAIProvider ? Any["web_search_call.action.sources"] : nothing
end

module Config

using TOML

using ..ChannelInterface: AbstractChannel
using ..LLM:
    AbstractLLMProvider, OpenAIProvider, GeminiProvider, OpenAICompatProvider, CodexProvider, default_codex_auth_path
using ..MCP: MCPServer, _normalize_transport
using ..SessionPolicy: ToolProfile, RateLimitConfig, ToolPolicyConfig
using ..AgentModule: Agent, AgentHooks,
    MemoryConfig, BuiltinToolsConfig, SkillsConfig,
    ClaudeCodeConfig, CodexConfig, PromptContextConfig, SubagentConfig,
    ClawHubConfig, StreamingConfig, MultimodalConfig
using ..Channels.Telegram: TelegramChannel
using ..Channels.Discord: DiscordChannel
using ..RuntimeModule: RuntimeState, start!, shutdown!

include("dotenv.jl")
include("env_expand.jl")
include("provider.jl")
include("mcp_config.jl")
include("channels_config.jl")

export KrillConfig, load_config, start_agent!,
    load_dotenv!, expand_env, expand_env_deep!,
    get_cfg, make_provider, provider_tools, provider_include_fields,
    make_mcp_servers, build_channels

# ─── Config validation ───────────────────────────────────────────────

struct ConfigError <: Exception
    errors::Vector{String}
end

function Base.showerror(io::IO, err::ConfigError)
    println(io, "Invalid krill.toml configuration:")
    for e in err.errors
        println(io, "  - ", e)
    end
end

"""
    _validate_config(cfg::Dict)

Validate the raw parsed config dict. Throws `ConfigError` with all issues
found, so the user sees every problem at once instead of fixing them one at a time.
"""
function _validate_config(cfg::Dict)
    errors = String[]

    # [provider] section
    if !haskey(cfg, "provider") || !(cfg["provider"] isa Dict)
        push!(errors, "[provider] section is missing")
    else
        p = cfg["provider"]
        raw_name = strip(String(get(p, "name", "")))
        name = _normalize_provider_name(raw_name)
        if isempty(raw_name)
            push!(errors, "[provider] name is required (\"openai\", \"gemini\", \"openai_compat\", or \"codex\")")
        elseif !(name in ("openai", "gemini", "openai_compat", "codex"))
            push!(
                errors,
                "[provider] name \"$raw_name\" is not supported — expected \"openai\", \"gemini\", \"openai_compat\", or \"codex\"",
            )
        elseif name in ("openai", "gemini")
            api_key = String(get(p, "api_key", ""))
            if isempty(api_key)
                env_key = name == "gemini" ? "GEMINI_API_KEY" : "OPENAI_API_KEY"
                if isempty(get(ENV, env_key, ""))
                    push!(errors, "[provider] api_key is empty and $env_key is not set in environment")
                end
            end
        elseif name == "openai_compat"
            isempty(strip(String(get(p, "base_url", "")))) &&
                push!(errors, "[provider] base_url is required when name = \"openai_compat\"")
            isempty(strip(String(get(p, "model", "")))) &&
                push!(errors, "[provider] model is required when name = \"openai_compat\"")
        elseif name == "codex"
            auth_path_raw = get(p, "auth_path", nothing)
            resolved_auth =
                (auth_path_raw === nothing || isempty(strip(String(auth_path_raw)))) ?
                default_codex_auth_path() : expanduser(String(auth_path_raw))
            if !isfile(resolved_auth)
                push!(
                    errors,
                    "[provider] Codex auth file not found at $resolved_auth — run `codex login` or set provider.auth_path",
                )
            end
        end
    end

    # At least one channel enabled
    tg_enabled = get(get(cfg, "telegram", Dict()), "enabled", false) === true
    dc_enabled = get(get(cfg, "discord", Dict()), "enabled", false) === true
    if !tg_enabled && !dc_enabled
        push!(errors, "No channels enabled — set enabled = true under [telegram] or [discord]")
    end

    # Channel tokens
    if tg_enabled
        token = get(get(cfg, "telegram", Dict()), "bot_token", "")
        if isempty(token)
            push!(errors, "[telegram] bot_token is empty")
        end
    end
    if dc_enabled
        token = get(get(cfg, "discord", Dict()), "bot_token", "")
        if isempty(token)
            push!(errors, "[discord] bot_token is empty")
        end
    end

    # [profile.tools] type checks
    tc = get(get(cfg, "profile", Dict()), "tools", nothing)
    if tc isa Dict
        bool_keys = ("provider_builtins", "local_builtins", "builtin_skills", "memory",
            "memory_consolidation", "cron", "subagents", "exec", "claude_code",
            "codex", "google_workspace", "history_summarization", "clawhub")
        for k in bool_keys
            v = get(tc, k, nothing)
            if v !== nothing && !(v isa Bool)
                push!(errors, "[profile.tools] $k must be a boolean, got $(typeof(v))")
            end
        end
    end

    # [[profile.mcp]] entries
    mcp_entries = get(get(cfg, "profile", Dict()), "mcp", nothing)
    if mcp_entries isa Vector
        for (i, entry) in enumerate(mcp_entries)
            entry isa Dict || continue
            name = get(entry, "name", "")
            isempty(name) && push!(errors, "[[profile.mcp]] entry $i missing name")
            transport = get(entry, "transport", "")
            if !isempty(name) && isempty(transport)
                push!(errors, "[[profile.mcp]] \"$name\" missing transport")
            end
            if transport == "stdio" && isempty(get(entry, "command", ""))
                push!(errors, "[[profile.mcp]] \"$name\" (stdio) missing command")
            end
            if transport in ("streamable_http", "sse") && isempty(get(entry, "url", ""))
                push!(errors, "[[profile.mcp]] \"$name\" ($transport) missing url")
            end
        end
    end

    # [llm] read-size caps
    llm_cfg = get(cfg, "llm", nothing)
    if llm_cfg isa Dict
        for k in ("max_read_bytes", "max_read_output_chars")
            v = get(llm_cfg, k, nothing)
            if v !== nothing && (!(v isa Integer) || v <= 0)
                push!(errors, "[llm] $k must be a positive integer")
            end
        end
    end

    # [rate_limit]
    if haskey(cfg, "rate_limit")
        if !(cfg["rate_limit"] isa Dict)
            push!(errors, "[rate_limit] section must be a TOML table")
        else
            try
                _parse_rate_limit_config(cfg)
            catch e
                push!(errors, "[rate_limit] $(sprint(showerror, e))")
            end
        end
    end

    # [tool_policy]
    if haskey(cfg, "tool_policy")
        if !(cfg["tool_policy"] isa Dict)
            push!(errors, "[tool_policy] section must be a TOML table")
        else
            try
                _parse_tool_policy_config(cfg)
            catch e
                push!(errors, "[tool_policy] $(sprint(showerror, e))")
            end
        end
    end

    isempty(errors) || throw(ConfigError(errors))
end

"""
    KrillConfig

Fully-resolved configuration for a Krill agent runtime.
Constructed by [`load_config`](@ref) from a `krill.toml` file.
"""
struct KrillConfig
    provider::AbstractLLMProvider
    channels::Vector{AbstractChannel}
    mcp_servers::Vector{MCPServer}
    system_prompt::String
    workspace::String
    data_dir::String
    tools_cfg::Dict
    llm_tools::Any
    llm_include::Any
    raw::Dict
end

"""
    load_config(; config_path, project_root=dirname(config_path), dotenv_path=nothing) -> KrillConfig

Load a `krill.toml` configuration file, expand environment variables, and
construct all providers and channels. If `dotenv_path` is not specified,
looks for `.env` in `project_root`.
"""
function load_config(;
    config_path::AbstractString,
    project_root::AbstractString = dirname(config_path),
    dotenv_path::Union{AbstractString,Nothing} = nothing,
)
    # Load .env
    envpath = dotenv_path !== nothing ? dotenv_path : joinpath(project_root, ".env")
    load_dotenv!(envpath)

    # Parse and expand config
    isfile(config_path) ||
        error("krill.toml not found at $config_path — copy krill.toml.example and fill in your tokens")
    cfg = expand_env_deep!(TOML.parsefile(config_path))

    # Validate before constructing anything — fail fast with all issues at once
    _validate_config(cfg)

    # Resolve components
    provider = make_provider(cfg)
    channels = build_channels(cfg)
    mcp_servers = make_mcp_servers(cfg)

    workspace = let w = get_cfg(cfg, "llm", "workspace"; default = "")
        isempty(w) ? joinpath(project_root, "context") : w
    end

    data_dir = let d = get_cfg(cfg, "llm", "data_dir"; default = "")
        isempty(d) ? joinpath(homedir(), ".krill") : d
    end

    system_prompt = get_cfg(cfg, "profile", "system_prompt";
        default = "You are a helpful assistant. Be concise and friendly.")

    tools_cfg = get_cfg(cfg, "profile", "tools"; default = Dict())

    KrillConfig(
        provider,
        channels,
        mcp_servers,
        system_prompt,
        workspace,
        data_dir,
        tools_cfg,
        provider_tools(provider, cfg),
        provider_include_fields(provider),
        cfg,
    )
end

function _parse_rate_limit_config(raw::AbstractDict)
    rl_cfg = get(raw, "rate_limit", Dict())
    rl_cfg isa AbstractDict || return RateLimitConfig()
    return RateLimitConfig(
        enable = Bool(get(rl_cfg, "enable", false)),
        max_turns = Int(get(rl_cfg, "max_turns", 20)),
        window_s = Float64(get(rl_cfg, "window_s", 60.0)),
        scope = String(get(rl_cfg, "scope", "session")),
    )
end

function _parse_tool_policy_config(raw::AbstractDict)
    tp_cfg = get(raw, "tool_policy", Dict())
    tp_cfg isa AbstractDict || return ToolPolicyConfig()
    custom_profiles = Dict{String,ToolProfile}()
    raw_profiles = get(tp_cfg, "profiles", Dict())
    if raw_profiles isa AbstractDict
        for (pname, pval) in pairs(raw_profiles)
            pval isa AbstractDict || continue
            desc = String(get(pval, "description", ""))
            raw_allow = get(pval, "allow", String["*"])
            raw_deny = get(pval, "deny", String[])
            allow_vec = raw_allow isa AbstractVector ? String[String(x) for x in raw_allow] : String["*"]
            deny_vec = raw_deny isa AbstractVector ? String[String(x) for x in raw_deny] : String[]
            clean_name = lowercase(strip(String(pname)))
            isempty(clean_name) && continue
            custom_profiles[clean_name] = ToolProfile(
                clean_name;
                description = desc,
                allow = allow_vec,
                deny = deny_vec,
            )
        end
    end
    return ToolPolicyConfig(
        default_profile = String(get(tp_cfg, "default_profile", "full")),
        profiles = custom_profiles,
        persist = Bool(get(tp_cfg, "persist", true)),
    )
end

"""
    start_agent!(config::KrillConfig; hooks=nothing)

Construct an `Agent` and `RuntimeState` from the given configuration, start
the runtime, and block until interrupted. Returns the `RuntimeState`.

Pass custom `AgentHooks` via the `hooks` keyword to override the default
observability hooks.
"""
function start_agent!(config::KrillConfig;
    hooks::Union{AgentHooks,Nothing} = nothing,
)
    tc = config.tools_cfg

    if hooks === nothing
        hooks = AgentHooks(
            on_tool_call = (name, args) -> (@info "Tool called" tool=name),
            on_tool_result = (name, res) -> (@info "Tool result" tool=name chars=length(res)),
        )
    end

    mem_cfg = get(config.raw, "memory", Dict())

    agent = Agent(config.provider;
        system_prompt = config.system_prompt,
        workspace = config.workspace,
        data_dir = config.data_dir,
        max_context_tokens = Int(get_cfg(config.raw, "llm", "max_context_tokens"; default = 64_000)),
        # Provider-side tools
        llm_tools = config.llm_tools,
        llm_include = config.llm_include,
        # Grouped configs
        memory = MemoryConfig(
            enable = Bool(get(tc, "memory", true)),
            enable_consolidation = Bool(get(tc, "memory_consolidation", true)),
            consolidation_threshold_tokens = Int(get(mem_cfg, "consolidation_threshold_tokens", 2_000)),
            enable_memory_tools = Bool(get(mem_cfg, "enable_memory_tools", true)),
            max_injected_lines = Int(get(mem_cfg, "max_injected_lines", 200)),
            max_injected_chars = Int(get(mem_cfg, "max_injected_chars", 12_000)),
            enable_tool_clearing = Bool(get(mem_cfg, "enable_tool_clearing", true)),
            tool_clearing_keep_recent = Int(get(mem_cfg, "tool_clearing_keep_recent", 2)),
            tool_clearing_threshold_chars = Int(get(mem_cfg, "tool_clearing_threshold_chars", 1_500)),
            enable_embeddings = Bool(get(mem_cfg, "enable_embeddings", false)),
            embedding_provider = String(get(mem_cfg, "embedding_provider", "openai")),
            embedding_model = let m = get(mem_cfg, "embedding_model", "")
                isempty(strip(String(m))) ? nothing : strip(String(m))
            end,
            embedding_api_key = let k = get(mem_cfg, "embedding_api_key", "")
                isempty(strip(String(k))) ? nothing : strip(String(k))
            end,
            embedding_base_url = let u = get(mem_cfg, "embedding_base_url", "")
                isempty(strip(String(u))) ? nothing : strip(String(u))
            end,
            async_consolidation = Bool(get(mem_cfg, "async_consolidation", true)),
        ),
        builtin_tools = BuiltinToolsConfig(
            enable = get(tc, "local_builtins", true),
            restrict_to_workspace = get_cfg(config.raw, "llm", "builtin_restrict_to_workspace"; default = true),
            enable_exec = get(tc, "exec", false),
            max_read_bytes = Int(get_cfg(config.raw, "llm", "max_read_bytes"; default = 256 * 1024)),
            max_read_output_chars = Int(get_cfg(config.raw, "llm", "max_read_output_chars"; default = 32_000)),
        ),
        skills = SkillsConfig(
            enable = get(tc, "builtin_skills", true),
        ),
        claude_code = ClaudeCodeConfig(
            enable = get(tc, "claude_code", false),
            model = get(tc, "claude_code_model", "sonnet"),
        ),
        codex = CodexConfig(
            enable = get(tc, "codex", false),
            model = let m = get(tc, "codex_model", "")
                isempty(m) ? nothing : m
            end,
        ),
        subagents = SubagentConfig(
            enable = get(tc, "subagents", true),
        ),
        clawhub = let ch_cfg = get(config.raw, "clawhub", Dict())
            ClawHubConfig(
                enable = get(tc, "clawhub", false),
                api_url = let url = get(ch_cfg, "api_url", "")
                    isempty(url) ? "https://clawhub.ai/api/v1" : url
                end,
                auth_token = let token = get(ch_cfg, "auth_token", "")
                    isempty(token) ? nothing : token
                end,
                min_downloads = get(ch_cfg, "min_downloads", 0),
                min_stars = get(ch_cfg, "min_stars", 0),
                blocked_slugs = String.(get(ch_cfg, "blocked_slugs", String[])),
                blocked_authors = String.(get(ch_cfg, "blocked_authors", String[])),
            )
        end,
        streaming = StreamingConfig(
            enable = Bool(get_cfg(config.raw, "llm", "stream"; default = true)),
            edit_interval_s = Float64(get_cfg(config.raw, "llm", "stream_edit_interval_s"; default = 0.7)),
            show_tool_progress = Bool(get_cfg(config.raw, "llm", "stream_show_tool_progress"; default = true)),
        ),
        multimodal = let mm_cfg = get(config.raw, "multimodal", Dict())
            MultimodalConfig(
                enable_media_download = Bool(get(mm_cfg, "enable_media_download", true)),
                max_media_bytes = Int(get(mm_cfg, "max_media_bytes", 20 * 1024 * 1024)),
                enable_voice_transcription = Bool(get(mm_cfg, "enable_voice_transcription", true)),
                transcription_model = String(get(mm_cfg, "transcription_model", "gpt-4o-mini-transcribe")),
                transcription_api_key = let k = get(mm_cfg, "transcription_api_key", "")
                    isempty(strip(String(k))) ? nothing : strip(String(k))
                end,
                transcription_base_url = String(get(mm_cfg, "transcription_base_url", "https://api.openai.com/v1")),
                transcription_language = let lang = get(mm_cfg, "transcription_language", "")
                    isempty(strip(String(lang))) ? nothing : strip(String(lang))
                end,
            )
        end,
        rate_limit = _parse_rate_limit_config(config.raw),
        tool_policy = _parse_tool_policy_config(config.raw),
        # Flat flags
        enable_history_summarization = Bool(get(mem_cfg, "enable_compaction", get(tc, "history_summarization", true))),
        enable_cron = get(tc, "cron", true),
        enable_google_workspace = get(tc, "google_workspace", false),
        # Hooks
        hooks = hooks,
        # MCP
        mcp_servers = config.mcp_servers,
    )

    rt = RuntimeState(config.channels, agent)
    start!(rt)

    channel_names = join([string(typeof(ch)) for ch in config.channels], ", ")
    @info "Krill agent running" channels=channel_names

    try
        wait()
    catch e
        e isa InterruptException || rethrow()
    finally
        shutdown!(rt)
    end

    return rt
end

end # module Config

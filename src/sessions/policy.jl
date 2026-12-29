module SessionPolicy

using JSON3
using ..Sessions: sanitize_session_key

export RateLimitConfig,
    SessionRateLimiter,
    check_rate_limit!,
    rate_limit_key,
    reset_rate_limit!,
    ToolProfile,
    BUILTIN_TOOL_PROFILES,
    SessionToolPolicy,
    ToolPolicyConfig,
    ToolPolicyStore,
    tool_pattern_match,
    is_tool_allowed,
    filter_allowed_tools,
    get_session_policy,
    set_session_profile!,
    allow_session_tool!,
    deny_session_tool!,
    reset_session_policy!,
    effective_allowed_tools,
    list_tool_profiles

# ===========================================================================
# Rate Limiting
# ===========================================================================

"""
    RateLimitConfig(; enable=false, max_turns=20, window_s=60.0, scope=:session)

Sliding-window rate-limit policy applied to inbound user turns before invoking
the LLM processor. Slash commands and synthetic cron/subagent events are exempt.

| Field | Default | Meaning |
|-------|---------|---------|
| `enable` | `false` | Enable per-session or per-user rate limiting |
| `max_turns` | `20` | Maximum allowed turns per sliding window |
| `window_s` | `60.0` | Sliding window duration in seconds |
| `scope` | `:session` | Bucket key: `:session` (per chat) or `:user` (across chats) |
"""
struct RateLimitConfig
    enable::Bool
    max_turns::Int
    window_s::Float64
    scope::Symbol
end

function RateLimitConfig(;
    enable::Bool = false,
    max_turns::Int = 20,
    window_s::Real = 60.0,
    scope::Union{Symbol,AbstractString} = :session,
)
    max_turns > 0 || throw(ArgumentError("max_turns must be > 0"))
    window_s > 0 || throw(ArgumentError("window_s must be > 0"))
    sym = scope isa Symbol ? scope : Symbol(lowercase(strip(String(scope))))
    sym in (:session, :user) || throw(ArgumentError("scope must be :session or :user, got $(repr(scope))"))
    return RateLimitConfig(enable, max_turns, Float64(window_s), sym)
end

"""
    SessionRateLimiter(config::RateLimitConfig; clock=time)

Thread-safe sliding-window rate limiter keyed by session or user ID.
Pass a custom `clock` returning seconds (`Float64`) for deterministic tests.
"""
struct SessionRateLimiter
    config::RateLimitConfig
    timestamps::Dict{String,Vector{Float64}}
    lock::ReentrantLock
    clock::Function
end

function SessionRateLimiter(config::RateLimitConfig = RateLimitConfig(); clock::Function = time)
    return SessionRateLimiter(config, Dict{String,Vector{Float64}}(), ReentrantLock(), clock)
end

"""
    rate_limit_key(limiter::SessionRateLimiter, session_key, user_id) -> String

Resolve the rate-limit bucket key according to `limiter.config.scope` (`:session` or `:user`).
"""
function rate_limit_key(limiter::SessionRateLimiter, session_key::AbstractString, user_id::AbstractString)
    if limiter.config.scope === :user
        return String(user_id)
    end
    return String(session_key)
end

"""
    check_rate_limit!(limiter::SessionRateLimiter, key) -> NamedTuple

Check and record a turn attempt for `key` against the sliding window.
Returns `(allowed::Bool, remaining::Int, retry_after_s::Float64)`.
"""
function check_rate_limit!(limiter::SessionRateLimiter, key::AbstractString)
    cfg = limiter.config
    if !cfg.enable
        return (allowed = true, remaining = cfg.max_turns, retry_after_s = 0.0)
    end
    k = String(key)
    now_t = Float64(limiter.clock())
    cutoff = now_t - cfg.window_s
    return lock(limiter.lock) do
        ts = get!(limiter.timestamps, k) do
            Float64[]
        end
        # Prune timestamps outside the active window
        first_valid = 1
        n = length(ts)
        while first_valid <= n && ts[first_valid] <= cutoff
            first_valid += 1
        end
        if first_valid > 1
            deleteat!(ts, 1:(first_valid - 1))
        end
        if length(ts) >= cfg.max_turns
            retry_after = max(0.0, (ts[1] + cfg.window_s) - now_t)
            return (allowed = false, remaining = 0, retry_after_s = retry_after)
        end
        push!(ts, now_t)
        return (allowed = true, remaining = max(0, cfg.max_turns - length(ts)), retry_after_s = 0.0)
    end
end

"""
    reset_rate_limit!(limiter::SessionRateLimiter, key=nothing)

Clear rate-limit history for a specific `key`, or for all keys when `key === nothing`.
"""
function reset_rate_limit!(limiter::SessionRateLimiter, key::Union{Nothing,AbstractString} = nothing)
    lock(limiter.lock) do
        if key === nothing
            empty!(limiter.timestamps)
        else
            delete!(limiter.timestamps, String(key))
        end
    end
    return nothing
end

# ===========================================================================
# Tool Profiles & Per-Session Tool Policies
# ===========================================================================

"""
    ToolProfile(name; description="", allow=String["*"], deny=String[])

Named tool loadout defining which tools are exposed to the LLM and permitted
during tool dispatch. Entries in `allow` and `deny` support exact names (`"exec"`)
and trailing-wildcard prefixes (`"mcp_*"`, `"memory_*"`, `"*"`). Explicit `deny`
entries always override `allow`.
"""
struct ToolProfile
    name::String
    description::String
    allow::Vector{String}
    deny::Vector{String}
end

function ToolProfile(
    name::AbstractString;
    description::AbstractString = "",
    allow::AbstractVector{<:AbstractString} = String["*"],
    deny::AbstractVector{<:AbstractString} = String[],
)
    clean_name = lowercase(strip(String(name)))
    isempty(clean_name) && throw(ArgumentError("ToolProfile name must not be empty"))
    clean_allow = String[strip(String(p)) for p in allow if !isempty(strip(String(p)))]
    clean_deny = String[strip(String(p)) for p in deny if !isempty(strip(String(p)))]
    return ToolProfile(clean_name, String(description), clean_allow, clean_deny)
end

"""
Built-in named tool profiles available by default:
- `"full"`: all registered tools and provider builtins
- `"coding"`: file tools, shell `exec`, `github`, `codex`, `code_interpreter`, memory recall, skills, and `send_file`
- `"research"`: `web_search`, `web_fetch`, read-only files, MCP servers, memory recall, skills, `send_file`, and subagents
- `"minimal"`: chat plus memory recall and `read_skill` only (smallest tool schema payload)
"""
const BUILTIN_TOOL_PROFILES = Dict{String,ToolProfile}(
    "full" => ToolProfile(
        "full";
        description = "All registered tools and provider built-ins",
        allow = String["*"],
        deny = String[],
    ),
    "coding" => ToolProfile(
        "coding";
        description = "File ops, shell exec, GitHub, Codex, code interpreter, memory recall, and send_file",
        allow = String[
            "read_file",
            "write_file",
            "edit_file",
            "list_dir",
            "exec",
            "github",
            "codex",
            "code_interpreter",
            "memory_*",
            "sessions_*",
            "read_skill",
            "send_file",
        ],
        deny = String[],
    ),
    "research" => ToolProfile(
        "research";
        description = "Web search/fetch, MCP servers, read-only files, memory recall, skills, send_file, and subagents",
        allow = String[
            "web_search",
            "web_fetch",
            "read_file",
            "list_dir",
            "memory_*",
            "sessions_*",
            "read_skill",
            "mcp_*",
            "send_file",
            "spawn*",
        ],
        deny = String[],
    ),
    "minimal" => ToolProfile(
        "minimal";
        description = "Chat with memory recall and skills only (minimal schema overhead)",
        allow = String["memory_*", "sessions_*", "read_skill"],
        deny = String[],
    ),
)

"""
    tool_pattern_match(pattern, tool_name) -> Bool

Match a tool name against an allow/deny pattern. Supports `"*"` (match all),
trailing wildcard prefixes (`"mcp_*"`, `"memory_*"`), and exact string matches.
"""
function tool_pattern_match(pattern::AbstractString, tool_name::AbstractString)
    pat = strip(String(pattern))
    name = String(tool_name)
    isempty(pat) && return false
    pat == "*" && return true
    if endswith(pat, "*")
        prefix = pat[1:prevind(pat, lastindex(pat))]
        return startswith(name, prefix)
    end
    return name == pat
end

"""
    SessionToolPolicy(profile; allow=String[], deny=String[])

Per-session tool loadout and runtime allow/deny overrides.
Evaluation order:
1. Global `base_allowed` (if configured on `Agent`) cannot be bypassed.
2. Per-session `deny` overrides always block matching tools.
3. Per-session `allow` overrides permit matching tools (within `base_allowed`).
4. Active `ToolProfile` `deny` then `allow` rules decide remaining tools.
"""
struct SessionToolPolicy
    profile::String
    allow::Vector{String}
    deny::Vector{String}
end

function SessionToolPolicy(
    profile::AbstractString = "full";
    allow::AbstractVector{<:AbstractString} = String[],
    deny::AbstractVector{<:AbstractString} = String[],
)
    clean_allow = unique(String[strip(String(p)) for p in allow if !isempty(strip(String(p)))])
    clean_deny = unique(String[strip(String(p)) for p in deny if !isempty(strip(String(p)))])
    return SessionToolPolicy(lowercase(strip(String(profile))), clean_allow, clean_deny)
end

"""
    ToolPolicyConfig(; default_profile="full", profiles=Dict(), persist=true)

Configuration for named tool loadouts and per-session tool permission overrides.
Custom `profiles` are merged with [`BUILTIN_TOOL_PROFILES`](@ref) (custom entries
override built-ins of the same name). When `persist=true`, per-session `/profile`
and `/tools` updates are saved to `<data_dir>/sessions/<session>/policy.json`.
"""
struct ToolPolicyConfig
    default_profile::String
    profiles::Dict{String,ToolProfile}
    persist::Bool
end

function ToolPolicyConfig(;
    default_profile::AbstractString = "full",
    profiles::AbstractDict{<:AbstractString,ToolProfile} = Dict{String,ToolProfile}(),
    persist::Bool = true,
)
    merged = Dict{String,ToolProfile}()
    for (k, v) in BUILTIN_TOOL_PROFILES
        merged[k] = v
    end
    for (k, v) in profiles
        clean_k = lowercase(strip(String(k)))
        isempty(clean_k) && throw(ArgumentError("Tool profile name must not be empty"))
        merged[clean_k] = ToolProfile(clean_k; description = v.description, allow = v.allow, deny = v.deny)
    end
    def_name = lowercase(strip(String(default_profile)))
    haskey(merged, def_name) || throw(
        ArgumentError(
            "Unknown default_profile \"$(def_name)\". Available profiles: $(join(sort(collect(keys(merged))), ", "))",
        ),
    )
    return ToolPolicyConfig(def_name, merged, persist)
end

"""
    is_tool_allowed(policy, profiles, tool_name; base_allowed=nothing) -> Bool

Evaluate whether `tool_name` is permitted under `policy` and `profiles`.
"""
function is_tool_allowed(
    policy::SessionToolPolicy,
    profiles::Dict{String,ToolProfile},
    tool_name::AbstractString;
    base_allowed::Union{Nothing,Set{String}} = nothing,
)
    name = String(tool_name)
    if base_allowed !== nothing && !(name in base_allowed)
        return false
    end
    for pat in policy.deny
        tool_pattern_match(pat, name) && return false
    end
    for pat in policy.allow
        tool_pattern_match(pat, name) && return true
    end
    prof = get(profiles, policy.profile, nothing)
    if prof === nothing
        return true
    end
    for pat in prof.deny
        tool_pattern_match(pat, name) && return false
    end
    isempty(prof.allow) && return true
    for pat in prof.allow
        tool_pattern_match(pat, name) && return true
    end
    return false
end

"""
    filter_allowed_tools(policy, profiles, tool_names; base_allowed=nothing) -> Set{String}

Return the subset of `tool_names` permitted by `policy` and `profiles`.
"""
function filter_allowed_tools(
    policy::SessionToolPolicy,
    profiles::Dict{String,ToolProfile},
    tool_names::AbstractVector{<:AbstractString};
    base_allowed::Union{Nothing,Set{String}} = nothing,
)
    allowed = Set{String}()
    for name in tool_names
        sname = String(name)
        if is_tool_allowed(policy, profiles, sname; base_allowed = base_allowed)
            push!(allowed, sname)
        end
    end
    return allowed
end

"""
    ToolPolicyStore(config::ToolPolicyConfig=ToolPolicyConfig(); data_dir=nothing)

Thread-safe per-session tool policy store with optional atomic JSON persistence
under `<data_dir>/sessions/<sanitized_session_key>/policy.json`.
"""
struct ToolPolicyStore
    config::ToolPolicyConfig
    data_dir::Union{Nothing,String}
    cache::Dict{String,SessionToolPolicy}
    lock::ReentrantLock
end

function ToolPolicyStore(
    config::ToolPolicyConfig = ToolPolicyConfig();
    data_dir::Union{Nothing,AbstractString} = nothing,
)
    dir = data_dir === nothing ? nothing : String(data_dir)
    return ToolPolicyStore(config, dir, Dict{String,SessionToolPolicy}(), ReentrantLock())
end

function _policy_file_path(data_dir::String, session_key::AbstractString)
    return joinpath(data_dir, "sessions", sanitize_session_key(session_key), "policy.json")
end

function _parse_string_vec(raw)
    out = String[]
    raw isa AbstractVector || return out
    for item in raw
        item isa AbstractString || continue
        cleaned = strip(String(item))
        isempty(cleaned) || push!(out, cleaned)
    end
    return unique(out)
end

function _load_policy_from_disk(store::ToolPolicyStore, session_key::AbstractString)
    dir = store.data_dir
    if !store.config.persist || dir === nothing
        return nothing
    end
    path = _policy_file_path(dir, session_key)
    isfile(path) || return nothing
    parsed = try
        JSON3.read(read(path, String))
    catch e
        @warn "Failed to parse session policy.json; falling back to default" path=path exception=e
        return nothing
    end
    parsed isa AbstractDict || return nothing
    raw_prof = get(parsed, :profile, nothing)
    prof_name = if raw_prof isa AbstractString && haskey(store.config.profiles, lowercase(strip(String(raw_prof))))
        lowercase(strip(String(raw_prof)))
    else
        store.config.default_profile
    end
    allow_vec = _parse_string_vec(get(parsed, :allow, nothing))
    deny_vec = _parse_string_vec(get(parsed, :deny, nothing))
    return SessionToolPolicy(prof_name; allow = allow_vec, deny = deny_vec)
end

function _save_policy_to_disk!(store::ToolPolicyStore, session_key::AbstractString, policy::SessionToolPolicy)
    dir = store.data_dir
    if !store.config.persist || dir === nothing
        return nothing
    end
    path = _policy_file_path(dir, session_key)
    mkpath(dirname(path))
    payload = Dict{String,Any}(
        "profile" => policy.profile,
        "allow" => policy.allow,
        "deny" => policy.deny,
    )
    tmp_path = "$(path).tmp.$(getpid()).$(time_ns())"
    write(tmp_path, JSON3.write(payload))
    mv(tmp_path, path; force = true)
    return nothing
end

function _delete_policy_file!(store::ToolPolicyStore, session_key::AbstractString)
    dir = store.data_dir
    if !store.config.persist || dir === nothing
        return nothing
    end
    path = _policy_file_path(dir, session_key)
    isfile(path) && rm(path; force = true)
    return nothing
end

function _get_policy_unlocked(store::ToolPolicyStore, key::String)
    cached = get(store.cache, key, nothing)
    cached !== nothing && return cached
    loaded = _load_policy_from_disk(store, key)
    pol = loaded === nothing ? SessionToolPolicy(store.config.default_profile) : loaded
    store.cache[key] = pol
    return pol
end

"""
    get_session_policy(store::ToolPolicyStore, session_key) -> SessionToolPolicy

Return the active [`SessionToolPolicy`](@ref) for `session_key`, loading from disk
if persisted or returning the configured default profile.
"""
function get_session_policy(store::ToolPolicyStore, session_key::AbstractString)
    key = String(session_key)
    return lock(store.lock) do
        return _get_policy_unlocked(store, key)
    end
end

"""
    set_session_profile!(store::ToolPolicyStore, session_key, profile_name) -> SessionToolPolicy

Switch `session_key` to the named `ToolProfile` (preserving existing per-session
allow/deny overrides). Throws `ArgumentError` if `profile_name` is unknown.
"""
function set_session_profile!(
    store::ToolPolicyStore,
    session_key::AbstractString,
    profile_name::AbstractString,
)
    clean_prof = lowercase(strip(String(profile_name)))
    haskey(store.config.profiles, clean_prof) || throw(
        ArgumentError(
            "Unknown tool profile \"$(clean_prof)\". Available: $(join(sort(collect(keys(store.config.profiles))), ", "))",
        ),
    )
    key = String(session_key)
    return lock(store.lock) do
        cur = _get_policy_unlocked(store, key)
        updated = SessionToolPolicy(clean_prof; allow = cur.allow, deny = cur.deny)
        store.cache[key] = updated
        _save_policy_to_disk!(store, key, updated)
        return updated
    end
end

"""
    allow_session_tool!(store::ToolPolicyStore, session_key, pattern) -> SessionToolPolicy

Explicitly allow `pattern` (tool name or prefix wildcard) for `session_key`,
removing it from the session's deny list if present.
"""
function allow_session_tool!(
    store::ToolPolicyStore,
    session_key::AbstractString,
    pattern::AbstractString,
)
    pat = strip(String(pattern))
    isempty(pat) && throw(ArgumentError("tool pattern must not be empty"))
    key = String(session_key)
    return lock(store.lock) do
        cur = _get_policy_unlocked(store, key)
        new_deny = String[p for p in cur.deny if p != pat]
        new_allow = copy(cur.allow)
        pat in new_allow || push!(new_allow, pat)
        updated = SessionToolPolicy(cur.profile; allow = new_allow, deny = new_deny)
        store.cache[key] = updated
        _save_policy_to_disk!(store, key, updated)
        return updated
    end
end

"""
    deny_session_tool!(store::ToolPolicyStore, session_key, pattern) -> SessionToolPolicy

Explicitly deny `pattern` (tool name or prefix wildcard) for `session_key`,
removing it from the session's allow list if present.
"""
function deny_session_tool!(
    store::ToolPolicyStore,
    session_key::AbstractString,
    pattern::AbstractString,
)
    pat = strip(String(pattern))
    isempty(pat) && throw(ArgumentError("tool pattern must not be empty"))
    key = String(session_key)
    return lock(store.lock) do
        cur = _get_policy_unlocked(store, key)
        new_allow = String[p for p in cur.allow if p != pat]
        new_deny = copy(cur.deny)
        pat in new_deny || push!(new_deny, pat)
        updated = SessionToolPolicy(cur.profile; allow = new_allow, deny = new_deny)
        store.cache[key] = updated
        _save_policy_to_disk!(store, key, updated)
        return updated
    end
end

"""
    reset_session_policy!(store::ToolPolicyStore, session_key) -> SessionToolPolicy

Reset `session_key` back to `store.config.default_profile` with empty allow/deny
overrides and remove any persisted `policy.json`.
"""
function reset_session_policy!(store::ToolPolicyStore, session_key::AbstractString)
    key = String(session_key)
    return lock(store.lock) do
        reset_pol = SessionToolPolicy(store.config.default_profile)
        store.cache[key] = reset_pol
        _delete_policy_file!(store, key)
        return reset_pol
    end
end

"""
    effective_allowed_tools(store::ToolPolicyStore, session_key, all_tool_names; base_allowed=nothing) -> Set{String}

Compute the effective set of permitted tools for `session_key` from `all_tool_names`.
"""
function effective_allowed_tools(
    store::ToolPolicyStore,
    session_key::AbstractString,
    all_tool_names::AbstractVector{<:AbstractString};
    base_allowed::Union{Nothing,Set{String}} = nothing,
)
    pol = get_session_policy(store, session_key)
    return filter_allowed_tools(pol, store.config.profiles, all_tool_names; base_allowed = base_allowed)
end

"""
    list_tool_profiles(store::ToolPolicyStore) -> Vector{ToolProfile}

Return all configured [`ToolProfile`](@ref) definitions sorted by name.
"""
function list_tool_profiles(store::ToolPolicyStore)
    names = sort(collect(keys(store.config.profiles)))
    return ToolProfile[store.config.profiles[n] for n in names]
end

end # module SessionPolicy

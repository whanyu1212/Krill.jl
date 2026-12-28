module Memory

using Dates
using JSON3

using ..Sessions: sanitize_session_key

export MemoryStore,
    MemoryState,
    get_memory_lock!,
    memory_dir,
    memory_path,
    history_path,
    memory_state_path,
    memory_topics_dir,
    memory_topic_path,
    sanitize_topic_slug,
    list_memory_topics,
    load_memory,
    save_memory!,
    load_memory_topic,
    save_memory_topic!,
    append_memory_note!,
    append_history!,
    load_memory_state,
    save_memory_state!,
    update_memory_state!,
    bound_memory_for_prompt

"""
    MemoryState

Per-session memory bookkeeping.
- `last_consolidated`: last archived turn index/offset.
- `consolidation_failures`: consecutive LLM failures for fallback logic.
- `compaction_summary`: persisted rolling compaction summary for dropped turns.
- `compacted_up_to`: count of turns folded into `compaction_summary`.
- `compacted_turn_ids`: exact `message_id` strings of turns already folded into `compaction_summary`.
"""
struct MemoryState
    last_consolidated::Int
    consolidation_failures::Int
    compaction_summary::String
    compacted_up_to::Int
    compacted_turn_ids::Vector{String}
end

MemoryState() = MemoryState(0, 0, "", 0, String[])
MemoryState(last_consolidated::Int) = MemoryState(last_consolidated, 0, "", 0, String[])
MemoryState(last_consolidated::Int, consolidation_failures::Int) =
    MemoryState(last_consolidated, consolidation_failures, "", 0, String[])
MemoryState(
    last_consolidated::Int,
    consolidation_failures::Int,
    compaction_summary::String,
    compacted_up_to::Int,
) = MemoryState(last_consolidated, consolidation_failures, compaction_summary, compacted_up_to, String[])

"""
    MemoryStore(; workspace="workspace")

Persists per-session memory files under:
`workspace/memory/<sanitized_session_key>/`.

Thread-safe per-session coordination via `get_memory_lock!`.
"""
struct MemoryStore
    workspace::String
    locks::Dict{String,ReentrantLock}
    lock_map_lock::ReentrantLock
end

function MemoryStore(; workspace::AbstractString = "workspace")
    return MemoryStore(String(workspace), Dict{String,ReentrantLock}(), ReentrantLock())
end

"""
    get_memory_lock!(store, session_key) -> ReentrantLock

Get or create the per-session lock protecting `MEMORY.md` and `state.json`
against concurrent writes between live turns and async consolidation.
"""
function get_memory_lock!(store::MemoryStore, session_key::AbstractString)
    key = sanitize_session_key(session_key)
    lock(store.lock_map_lock) do
        return get!(store.locks, key) do
            ReentrantLock()
        end
    end
end

"""
    memory_dir(store, session_key) -> String

Return the session memory directory, creating it if needed.
"""
function memory_dir(store::MemoryStore, session_key::AbstractString)
    dir = joinpath(store.workspace, "memory", sanitize_session_key(session_key))
    mkpath(dir)
    return dir
end

memory_path(store::MemoryStore, session_key::AbstractString) = joinpath(memory_dir(store, session_key), "MEMORY.md")
history_path(store::MemoryStore, session_key::AbstractString) = joinpath(memory_dir(store, session_key), "HISTORY.md")
memory_state_path(store::MemoryStore, session_key::AbstractString) =
    joinpath(memory_dir(store, session_key), "state.json")

"""
    sanitize_topic_slug(topic) -> String

Validate and normalize a topic slug into a safe filename stem (`[a-z0-9_-]`).
Throws `ArgumentError` for empty or path-traversal inputs.
"""
function sanitize_topic_slug(topic::AbstractString)
    raw = strip(String(topic))
    isempty(raw) && throw(ArgumentError("topic name cannot be empty"))
    (contains(raw, "..") || contains(raw, "/") || contains(raw, "\\")) &&
        throw(ArgumentError("topic name cannot contain path separators or '..': $(raw)"))
    stem = endswith(lowercase(raw), ".md") ? raw[1:(end - 3)] : raw
    slug = lowercase(replace(strip(stem), r"[^A-Za-z0-9_\-]+" => "_"))
    slug = strip(slug, ['_', '-'])
    isempty(slug) && throw(ArgumentError("topic name must contain alphanumeric characters: $(raw)"))
    return String(slug)
end

"""
    memory_topics_dir(store, session_key) -> String

Return the `topics/` directory for a session, creating it if needed.
"""
function memory_topics_dir(store::MemoryStore, session_key::AbstractString)
    dir = joinpath(memory_dir(store, session_key), "topics")
    mkpath(dir)
    return dir
end

"""
    memory_topic_path(store, session_key, topic) -> String

Return the path to a session topic Markdown file (`topics/<slug>.md`).
"""
function memory_topic_path(store::MemoryStore, session_key::AbstractString, topic::AbstractString)
    slug = sanitize_topic_slug(topic)
    return joinpath(memory_topics_dir(store, session_key), slug * ".md")
end

"""
    list_memory_topics(store, session_key) -> Vector{String}

Return sorted topic slugs stored under a session's `topics/` directory.
"""
function list_memory_topics(store::MemoryStore, session_key::AbstractString)
    dir = joinpath(store.workspace, "memory", sanitize_session_key(session_key), "topics")
    isdir(dir) || return String[]
    topics = String[]
    for entry in readdir(dir)
        endswith(entry, ".md") || continue
        isfile(joinpath(dir, entry)) || continue
        push!(topics, entry[1:(end - 3)])
    end
    sort!(topics)
    return topics
end

"""
    load_memory(store, session_key) -> String

Read `MEMORY.md` for a session. Returns an empty string if missing.
"""
function load_memory(store::MemoryStore, session_key::AbstractString)
    return lock(get_memory_lock!(store, session_key)) do
        path = memory_path(store, session_key)
        isfile(path) || return ""
        return read(path, String)
    end
end

"""
    save_memory!(store, session_key, content)

Overwrite a session's `MEMORY.md`.
"""
function save_memory!(store::MemoryStore, session_key::AbstractString, content::AbstractString)
    lock(get_memory_lock!(store, session_key)) do
        path = memory_path(store, session_key)
        open(path, "w") do io
            write(io, String(content))
        end
    end
    return nothing
end

"""
    load_memory_topic(store, session_key, topic) -> String

Read a session topic note (`topics/<slug>.md`). Returns empty string if missing.
"""
function load_memory_topic(store::MemoryStore, session_key::AbstractString, topic::AbstractString)
    slug = sanitize_topic_slug(topic)
    path = joinpath(store.workspace, "memory", sanitize_session_key(session_key), "topics", slug * ".md")
    isfile(path) || return ""
    return read(path, String)
end

"""
    save_memory_topic!(store, session_key, topic, content)

Overwrite a session topic note (`topics/<slug>.md`).
"""
function save_memory_topic!(
    store::MemoryStore,
    session_key::AbstractString,
    topic::AbstractString,
    content::AbstractString,
)
    lock(get_memory_lock!(store, session_key)) do
        path = memory_topic_path(store, session_key, topic)
        open(path, "w") do io
            write(io, String(content))
        end
    end
    return nothing
end

"""
    append_memory_note!(store, session_key, note; topic=nothing, timestamp=now(UTC))

Append a timestamped note to either a topic file (`topics/<slug>.md`) or `MEMORY.md`.
"""
function append_memory_note!(
    store::MemoryStore,
    session_key::AbstractString,
    note::AbstractString;
    topic::Union{Nothing,AbstractString} = nothing,
    timestamp::DateTime = now(UTC),
)
    text = strip(String(note))
    isempty(text) && throw(ArgumentError("memory note cannot be empty"))
    return lock(get_memory_lock!(store, session_key)) do
        path = topic === nothing ? memory_path(store, session_key) : memory_topic_path(store, session_key, topic)
        has_content = isfile(path) && filesize(path) > 0
        date_tag = Dates.format(timestamp, dateformat"yyyy-mm-dd")
        open(path, "a") do io
            has_content && println(io)
            println(io, "- [", date_tag, "] ", text)
        end
        return path
    end
end

"""
    append_history!(store, session_key, entry; timestamp=now(UTC))

Append a timestamped block to `HISTORY.md`.
"""
function append_history!(
    store::MemoryStore,
    session_key::AbstractString,
    entry::AbstractString;
    timestamp::DateTime = now(UTC),
)
    text = strip(String(entry))
    isempty(text) && return nothing

    lock(get_memory_lock!(store, session_key)) do
        path = history_path(store, session_key)
        has_content = isfile(path) && filesize(path) > 0
        open(path, "a") do io
            has_content && println(io)
            println(io, "## ", string(timestamp))
            println(io)
            println(io, text)
        end
    end
    return nothing
end

function _load_memory_state_unlocked(store::MemoryStore, session_key::AbstractString)
    path = memory_state_path(store, session_key)
    isfile(path) || return MemoryState()
    try
        obj = JSON3.read(read(path, String))
        obj isa AbstractDict || return MemoryState()
        raw_last = haskey(obj, :last_consolidated) ? obj[:last_consolidated] : 0
        last = raw_last isa Integer ? max(0, Int(raw_last)) : 0
        raw_failures = haskey(obj, :consolidation_failures) ? obj[:consolidation_failures] : 0
        failures = raw_failures isa Integer ? max(0, Int(raw_failures)) : 0
        raw_summary = haskey(obj, :compaction_summary) ? obj[:compaction_summary] : nothing
        summary = raw_summary isa AbstractString ? String(raw_summary) : ""
        raw_compacted = haskey(obj, :compacted_up_to) ? obj[:compacted_up_to] : 0
        compacted_up_to = raw_compacted isa Integer ? max(0, Int(raw_compacted)) : 0
        raw_ids = haskey(obj, :compacted_turn_ids) ? obj[:compacted_turn_ids] : nothing
        compacted_ids = if raw_ids isa AbstractVector
            String[string(x) for x in raw_ids]
        else
            String[]
        end
        return MemoryState(last, failures, summary, compacted_up_to, compacted_ids)
    catch e
        @debug "Failed to load memory state, using defaults" path exception=e
        return MemoryState()
    end
end

function _save_memory_state_unlocked!(store::MemoryStore, session_key::AbstractString, state::MemoryState)
    state.last_consolidated < 0 && throw(ArgumentError("last_consolidated must be >= 0"))
    state.consolidation_failures < 0 && throw(ArgumentError("consolidation_failures must be >= 0"))
    state.compacted_up_to < 0 && throw(ArgumentError("compacted_up_to must be >= 0"))
    path = memory_state_path(store, session_key)
    payload = Dict{String,Any}(
        "last_consolidated" => state.last_consolidated,
        "consolidation_failures" => state.consolidation_failures,
        "compaction_summary" => state.compaction_summary,
        "compacted_up_to" => state.compacted_up_to,
        "compacted_turn_ids" => state.compacted_turn_ids,
    )
    open(path, "w") do io
        write(io, JSON3.write(payload))
    end
    return nothing
end

"""
    load_memory_state(store, session_key) -> MemoryState

Load memory state for a session. Missing or invalid files return defaults.
"""
function load_memory_state(store::MemoryStore, session_key::AbstractString)
    return lock(get_memory_lock!(store, session_key)) do
        return _load_memory_state_unlocked(store, session_key)
    end
end

"""
    save_memory_state!(store, session_key, state)

Persist per-session memory state metadata.
"""
function save_memory_state!(store::MemoryStore, session_key::AbstractString, state::MemoryState)
    lock(get_memory_lock!(store, session_key)) do
        _save_memory_state_unlocked!(store, session_key, state)
    end
    return nothing
end

"""
    update_memory_state!(fn, store, session_key) -> MemoryState

Atomically reload the latest `MemoryState` under the per-session memory lock,
apply `fn(state) -> new_state`, persist `new_state`, and return it.
Prevents overlapping compaction and async consolidation writers from clobbering
each other's bookkeeping fields.
"""
function update_memory_state!(fn::Function, store::MemoryStore, session_key::AbstractString)
    return lock(get_memory_lock!(store, session_key)) do
        current = _load_memory_state_unlocked(store, session_key)
        updated = fn(current)::MemoryState
        _save_memory_state_unlocked!(store, session_key, updated)
        return updated
    end
end

"""
    bound_memory_for_prompt(text; max_lines=200, max_chars=12_000, topics=String[], scope=:session) -> String

Bound an injected `MEMORY.md` document to at most `max_lines` and `max_chars`
so always-injected memory remains compact and acts as an index. When `topics`
are present, appends a compact progressive-disclosure list pointing to
`memory_get` / `memory_search`.
"""
function bound_memory_for_prompt(
    text::AbstractString;
    max_lines::Int = 200,
    max_chars::Int = 12_000,
    topics::AbstractVector{<:AbstractString} = String[],
    scope::Symbol = :session,
)
    max_lines > 0 || throw(ArgumentError("max_lines must be > 0"))
    max_chars > 0 || throw(ArgumentError("max_chars must be > 0"))

    clean = strip(String(text))
    truncated = false
    lines = isempty(clean) ? String[] : split(clean, '\n')
    if length(lines) > max_lines
        lines = lines[1:max_lines]
        truncated = true
    end
    bounded = join(lines, "\n")

    if length(bounded) > max_chars
        bounded = String(first(bounded, max_chars))
        # Avoid cutting mid-line when possible
        last_nl = findlast('\n', bounded)
        if last_nl !== nothing && last_nl > firstindex(bounded)
            bounded = strip(bounded[1:prevind(bounded, last_nl)])
        end
        truncated = true
    end

    parts = String[]
    isempty(bounded) || push!(parts, bounded)
    if truncated
        prefix = scope === :global ? "global:MEMORY.md" : "MEMORY.md"
        push!(
            parts,
            "[... truncated to $(max_lines) lines / $(max_chars) chars — use memory_get(\"$(prefix)\") or memory_search for more]",
        )
    end
    if !isempty(topics)
        prefix = scope === :global ? "global:topics/" : "topics/"
        listing = join(["`$(prefix)$(t).md`" for t in topics], ", ")
        push!(parts, "_Available topic notes (use `memory_get` or `memory_search`): $(listing)_")
    end
    return join(parts, "\n\n")
end

end

module MemoryTools

using Dates

using ..Tools: ToolDef, ToolRegistry, register_tool!
using ..Sessions: SessionStore
using ..Memory:
    MemoryStore,
    history_path,
    sanitize_topic_slug,
    load_memory,
    save_memory!,
    load_memory_topic,
    save_memory_topic!,
    append_memory_note!,
    list_memory_topics
using ..GlobalMemory:
    GlobalMemoryStore,
    load_global_memory,
    save_global_memory!,
    load_global_topic,
    save_global_topic!,
    append_global_note!,
    list_global_topics
using ..MemorySearch:
    SearchResult,
    search_memory,
    search_sessions,
    read_session_window

export register_memory_tools!

function _routing_session_and_user(
    default_session_key::Union{Nothing,String},
    default_user_id::Union{Nothing,String},
)
    ctx = get(task_local_storage(), :_krill_tool_routing_context, nothing)
    sk = if ctx !== nothing && hasproperty(ctx, :session_key) && ctx.session_key !== nothing
        String(ctx.session_key)
    else
        default_session_key
    end
    uid = if ctx !== nothing && hasproperty(ctx, :user_id) && ctx.user_id !== nothing
        String(ctx.user_id)
    else
        default_user_id
    end
    return sk, uid
end

function _parse_iso_datetime(raw::Union{Nothing,AbstractString}; end_of_day::Bool = false)
    raw === nothing && return nothing
    s = strip(String(raw))
    isempty(s) && return nothing
    # Accept YYYY-MM-DD or full ISO timestamp
    if occursin(r"^\d{4}-\d{2}-\d{2}$", s)
        d = Date(s, dateformat"yyyy-mm-dd")
        return end_of_day ? DateTime(d, Time(23, 59, 59)) : DateTime(d, Time(0, 0, 0))
    end
    clean = endswith(s, "Z") ? s[1:(end - 1)] : s
    return DateTime(clean)
end

function _truncate_snippet(text::AbstractString, max_chars::Int = 500)
    s = strip(String(text))
    length(s) <= max_chars && return s
    return String(first(s, max(1, max_chars - 3))) * "..."
end

function _format_memory_hits(hits::Vector{SearchResult})
    isempty(hits) && return "No matching memory entries found."
    lines = String["Found $(length(hits)) memory match(es):"]
    for (i, hit) in enumerate(hits)
        d = hit.doc
        score_str = string(round(hit.score; digits = 4))
        header = "[$(i)] $(d.source) (lines $(d.line_start)-$(d.line_end), score=$(score_str))"
        push!(lines, "")
        push!(lines, header)
        push!(lines, _truncate_snippet(d.text, 600))
    end
    return join(lines, "\n")
end

function _format_session_hits(hits::Vector{SearchResult})
    isempty(hits) && return "No matching session transcript turns found."
    lines = String["Found $(length(hits)) transcript match(es):"]
    for (i, hit) in enumerate(hits)
        d = hit.doc
        ts = d.timestamp === nothing ? "unknown" : Dates.format(d.timestamp, dateformat"yyyy-mm-dd HH:MM:SS") * "Z"
        role = get(d.metadata, "role", "unknown")
        turn_idx = get(d.metadata, "turn_index", d.line_start)
        score_str = string(round(hit.score; digits = 4))
        header = "[$(i)] session=$(d.source) turn=#$(turn_idx) $(ts) ($(role), score=$(score_str))"
        push!(lines, "")
        push!(lines, header)
        push!(lines, _truncate_snippet(d.text, 500))
    end
    push!(lines, "")
    push!(lines, "Use `sessions_read` with the turn number (and optional session_key) to view surrounding context.")
    return join(lines, "\n")
end

function _slice_lines(content::AbstractString, start_line::Int, max_lines::Int)
    lines = split(String(content), '\n')
    total = length(lines)
    start_line > total && return "(Requested start_line $(start_line) exceeds file length of $(total) lines.)"
    hi = min(total, start_line + max_lines - 1)
    out = String["Lines $(start_line)-$(hi) of $(total):"]
    for ln in start_line:hi
        push!(out, "$(ln): $(lines[ln])")
    end
    return join(out, "\n")
end

function _read_memory_target(
    memory_store::Union{Nothing,MemoryStore},
    global_memory_store::Union{Nothing,GlobalMemoryStore},
    session_key::Union{Nothing,String},
    user_id::Union{Nothing,String},
    raw_path::AbstractString,
)
    p = strip(String(raw_path))
    isempty(p) && throw(ArgumentError("path cannot be empty"))

    if startswith(p, "global:")
        global_memory_store === nothing && return nothing, "Global memory store is not enabled."
        (user_id === nothing || isempty(user_id)) && return nothing, "No active user_id for global memory lookup."
        rel = strip(p[8:end])
        if rel == "MEMORY.md" || rel == "memory.md"
            return load_global_memory(global_memory_store, user_id), nothing
        elseif startswith(rel, "topics/")
            topic = rel[8:end]
            return load_global_topic(global_memory_store, user_id, topic), nothing
        else
            throw(
                ArgumentError(
                    "Invalid global memory path: $(p). Expected \"global:MEMORY.md\" or \"global:topics/<slug>.md\".",
                ),
            )
        end
    end

    memory_store === nothing && return nothing, "Session memory store is not enabled."
    (session_key === nothing || isempty(session_key)) && return nothing, "No active session_key for memory lookup."

    if p == "MEMORY.md" || p == "memory.md"
        return load_memory(memory_store, session_key), nothing
    elseif p == "HISTORY.md" || p == "history.md"
        hpath = history_path(memory_store, session_key)
        return (isfile(hpath) ? read(hpath, String) : ""), nothing
    elseif startswith(p, "topics/")
        topic = p[8:end]
        return load_memory_topic(memory_store, session_key, topic), nothing
    else
        throw(
            ArgumentError(
                "Invalid memory path: $(p). Expected \"MEMORY.md\", \"HISTORY.md\", \"topics/<slug>.md\", \"global:MEMORY.md\", or \"global:topics/<slug>.md\".",
            ),
        )
    end
end

"""
    register_memory_tools!(registry; memory_store, session_store, global_memory_store, embed_fn, default_session_key, default_user_id, replace) -> Vector{ToolDef}

Register persistent memory and lossless transcript recall tools:
- `memory_search`: pure-Julia BM25 (+ optional RRF embeddings) over curated memory & topic notes
- `memory_get`: read a specific memory/topic/history file by logical path and line range
- `memory_write`: durably save or append notes to session or global memory / topic files
- `sessions_search`: pure-Julia BM25 search over immutable raw `history.jsonl` transcripts
- `sessions_read`: read verbatim surrounding turns from a session transcript
"""
function register_memory_tools!(
    registry::ToolRegistry;
    memory_store::Union{Nothing,MemoryStore} = nothing,
    session_store::Union{Nothing,SessionStore} = nothing,
    global_memory_store::Union{Nothing,GlobalMemoryStore} = nothing,
    embed_fn::Union{Nothing,Function} = nothing,
    default_session_key::Union{Nothing,AbstractString} = nothing,
    default_user_id::Union{Nothing,AbstractString} = nothing,
    replace::Bool = false,
)
    defs = ToolDef[]
    def_sk = default_session_key === nothing ? nothing : String(default_session_key)
    def_uid = default_user_id === nothing ? nothing : String(default_user_id)

    if memory_store !== nothing || global_memory_store !== nothing
        # 1. memory_search
        mem_search_tool = ToolDef(
            name = "memory_search",
            description = "Search curated session memory (MEMORY.md, topics/*.md, HISTORY.md) and global user memory using BM25 lexical search (and hybrid embeddings when enabled). Use before answering questions about prior decisions, preferences, or project notes.",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "query" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Keywords, identifiers, or question to search for in memory.",
                    ),
                    "top_k" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "Maximum number of results to return (1-20, default 6).",
                    ),
                    "include_history" => Dict{String,Any}(
                        "type" => "boolean",
                        "description" => "Whether to include archived HISTORY.md chunks (default true).",
                    ),
                ),
                "required" => Any["query"],
            ),
            execute = args -> begin
                query = strip(String(get(args, "query", "")))
                isempty(query) && return "Error: query cannot be empty."
                top_k = clamp(Int(get(args, "top_k", 6)), 1, 20)
                inc_hist = Bool(get(args, "include_history", true))
                sk, uid = _routing_session_and_user(def_sk, def_uid)
                hits = search_memory(
                    memory_store,
                    query;
                    session_key = sk,
                    global_memory_store = global_memory_store,
                    user_id = uid,
                    include_history = inc_hist,
                    top_k = top_k,
                    embed_fn = embed_fn,
                )
                return _format_memory_hits(hits)
            end,
        )
        register_tool!(registry, mem_search_tool; replace = replace)
        push!(defs, mem_search_tool)

        # 2. memory_get
        mem_get_tool = ToolDef(
            name = "memory_get",
            description = "Read a memory file by logical path (\"MEMORY.md\", \"HISTORY.md\", \"topics/<slug>.md\", \"global:MEMORY.md\", or \"global:topics/<slug>.md\") or pass path=\"list\" to list available topic notes.",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "path" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Logical memory path (e.g. \"MEMORY.md\", \"topics/deploy.md\", \"global:MEMORY.md\", or \"list\").",
                    ),
                    "start_line" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "1-indexed start line (default 1).",
                    ),
                    "max_lines" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "Maximum number of lines to return (default 120).",
                    ),
                ),
                "required" => Any["path"],
            ),
            execute = args -> begin
                raw_path = strip(String(get(args, "path", "")))
                sk, uid = _routing_session_and_user(def_sk, def_uid)
                if lowercase(raw_path) == "list"
                    out = String[]
                    if memory_store !== nothing && sk !== nothing
                        topics = list_memory_topics(memory_store, sk)
                        push!(
                            out,
                            "Session topics: " *
                            (isempty(topics) ? "(none)" : join(["topics/$(t).md" for t in topics], ", ")),
                        )
                    end
                    if global_memory_store !== nothing && uid !== nothing
                        gtopics = list_global_topics(global_memory_store, uid)
                        push!(
                            out,
                            "Global topics: " * (
                                isempty(gtopics) ? "(none)" : join(["global:topics/$(t).md" for t in gtopics], ", ")
                            ),
                        )
                    end
                    return isempty(out) ? "No memory stores configured." : join(out, "\n")
                end

                start_line = max(1, Int(get(args, "start_line", 1)))
                max_lines = clamp(Int(get(args, "max_lines", 120)), 1, 500)
                content, err_msg = _read_memory_target(memory_store, global_memory_store, sk, uid, raw_path)
                err_msg !== nothing && return err_msg
                isempty(strip(content)) && return "$(raw_path) is empty or does not exist."
                return "$(raw_path)\n" * _slice_lines(content, start_line, max_lines)
            end,
        )
        register_tool!(registry, mem_get_tool; replace = replace)
        push!(defs, mem_get_tool)

        # 3. memory_write
        mem_write_tool = ToolDef(
            name = "memory_write",
            description = "Durably save a note to persistent memory. Use for stable user preferences, key project facts, architecture decisions, or when the user asks you to remember something. Prefer topic files (e.g. topic=\"deployment\") for detailed notes so MEMORY.md stays compact.",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "content" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Concise Markdown fact or note to persist. Do not store raw secrets/API keys unless explicitly requested.",
                    ),
                    "scope" => Dict{String,Any}(
                        "type" => "string",
                        "enum" => Any["session", "global"],
                        "description" => "\"session\" (default, current chat/project) or \"global\" (cross-session user profile).",
                    ),
                    "topic" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Optional topic slug (e.g. \"deploy\", \"preferences\") to save under topics/<slug>.md instead of MEMORY.md.",
                    ),
                    "mode" => Dict{String,Any}(
                        "type" => "string",
                        "enum" => Any["append", "replace"],
                        "description" => "\"append\" (default, adds a dated bullet) or \"replace\" (overwrites the target file).",
                    ),
                ),
                "required" => Any["content"],
            ),
            execute = args -> begin
                content = strip(String(get(args, "content", "")))
                isempty(content) && return "Error: content cannot be empty."
                scope = lowercase(strip(String(get(args, "scope", "session"))))
                mode = lowercase(strip(String(get(args, "mode", "append"))))
                raw_topic = get(args, "topic", nothing)
                topic =
                    (raw_topic === nothing || isempty(strip(String(raw_topic)))) ? nothing : strip(String(raw_topic))
                sk, uid = _routing_session_and_user(def_sk, def_uid)

                if scope == "global"
                    global_memory_store === nothing && return "Error: global memory store is not enabled."
                    (uid === nothing || isempty(uid)) && return "Error: no active user_id for global memory write."
                    slug = topic === nothing ? nothing : sanitize_topic_slug(topic)
                    if mode == "replace"
                        if slug === nothing
                            save_global_memory!(global_memory_store, uid, content)
                            return "Saved global:MEMORY.md (replaced)."
                        else
                            save_global_topic!(global_memory_store, uid, slug, content)
                            return "Saved global:topics/$(slug).md (replaced)."
                        end
                    elseif mode == "append"
                        append_global_note!(global_memory_store, uid, content; topic = slug)
                        target = slug === nothing ? "global:MEMORY.md" : "global:topics/$(slug).md"
                        return "Appended note to $(target)."
                    else
                        throw(ArgumentError("mode must be \"append\" or \"replace\""))
                    end
                elseif scope == "session"
                    memory_store === nothing && return "Error: session memory store is not enabled."
                    (sk === nothing || isempty(sk)) && return "Error: no active session_key for memory write."
                    slug = topic === nothing ? nothing : sanitize_topic_slug(topic)
                    if mode == "replace"
                        if slug === nothing
                            save_memory!(memory_store, sk, content)
                            return "Saved MEMORY.md (replaced)."
                        else
                            save_memory_topic!(memory_store, sk, slug, content)
                            return "Saved topics/$(slug).md (replaced)."
                        end
                    elseif mode == "append"
                        append_memory_note!(memory_store, sk, content; topic = slug)
                        target = slug === nothing ? "MEMORY.md" : "topics/$(slug).md"
                        return "Appended note to $(target)."
                    else
                        throw(ArgumentError("mode must be \"append\" or \"replace\""))
                    end
                else
                    throw(ArgumentError("scope must be \"session\" or \"global\""))
                end
            end,
        )
        register_tool!(registry, mem_write_tool; replace = replace)
        push!(defs, mem_write_tool)
    end

    if session_store !== nothing
        # 4. sessions_search
        sess_search_tool = ToolDef(
            name = "sessions_search",
            description = "Search verbatim past conversation transcripts (history.jsonl) using BM25 lexical search. Best for finding exact commit SHAs, CLI flags, filenames, error messages, numbers, or earlier discussions that were compacted out of the active window.",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "query" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Keywords, exact IDs, filenames, or phrase to search in past transcripts.",
                    ),
                    "all_sessions" => Dict{String,Any}(
                        "type" => "boolean",
                        "description" => "If true, search across all saved sessions; if false (default), search only the current session.",
                    ),
                    "since" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Optional inclusive start date/time filter (YYYY-MM-DD or ISO-8601 UTC).",
                    ),
                    "until" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Optional inclusive end date/time filter (YYYY-MM-DD or ISO-8601 UTC).",
                    ),
                    "top_k" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "Maximum number of hits to return (1-20, default 8).",
                    ),
                ),
                "required" => Any["query"],
            ),
            execute = args -> begin
                query = strip(String(get(args, "query", "")))
                isempty(query) && return "Error: query cannot be empty."
                all_s = Bool(get(args, "all_sessions", false))
                top_k = clamp(Int(get(args, "top_k", 8)), 1, 20)
                since_dt = _parse_iso_datetime(get(args, "since", nothing); end_of_day = false)
                until_dt = _parse_iso_datetime(get(args, "until", nothing); end_of_day = true)
                sk, _ = _routing_session_and_user(def_sk, def_uid)
                hits = search_sessions(
                    session_store,
                    query;
                    session_key = sk,
                    all_sessions = all_s,
                    since = since_dt,
                    until = until_dt,
                    top_k = top_k,
                )
                return _format_session_hits(hits)
            end,
        )
        register_tool!(registry, sess_search_tool; replace = replace)
        push!(defs, sess_search_tool)

        # 5. sessions_read
        sess_read_tool = ToolDef(
            name = "sessions_read",
            description = "Read a verbatim window of conversation turns around a specific turn index from a session's history.jsonl transcript.",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "turn" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "1-indexed turn number to center the window on (from sessions_search).",
                    ),
                    "session_key" => Dict{String,Any}(
                        "type" => "string",
                        "description" => "Optional session key (defaults to the current session).",
                    ),
                    "before" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "Number of preceding turns to include (default 3).",
                    ),
                    "after" => Dict{String,Any}(
                        "type" => "integer",
                        "description" => "Number of following turns to include (default 3).",
                    ),
                ),
                "required" => Any["turn"],
            ),
            execute = args -> begin
                turn = Int(get(args, "turn", 0))
                turn >= 1 || return "Error: turn must be >= 1."
                before = clamp(Int(get(args, "before", 3)), 0, 20)
                after = clamp(Int(get(args, "after", 3)), 0, 20)
                raw_sk = get(args, "session_key", nothing)
                cur_sk, _ = _routing_session_and_user(def_sk, def_uid)
                sk = (raw_sk === nothing || isempty(strip(String(raw_sk)))) ? cur_sk : strip(String(raw_sk))
                (sk === nothing || isempty(sk)) && return "Error: no session_key provided or active."
                return read_session_window(session_store, sk, turn; before = before, after = after)
            end,
        )
        register_tool!(registry, sess_read_tool; replace = replace)
        push!(defs, sess_read_tool)
    end

    return defs
end

end # module MemoryTools

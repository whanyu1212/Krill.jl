module MemorySearch

using Dates
using HTTP
using JSON3
using SHA

using ..Sessions: SessionStore, TurnRecord, load_history, list_sessions, sanitize_session_key
using ..Memory:
    MemoryStore,
    load_memory,
    history_path,
    list_memory_topics,
    load_memory_topic
using ..GlobalMemory:
    GlobalMemoryStore,
    load_global_memory,
    list_global_topics,
    load_global_topic

export BM25Document,
    BM25Index,
    SearchResult,
    tokenize_text,
    add_document!,
    bm25_index,
    bm25_search,
    cosine_similarity,
    rrf_fuse,
    chunk_markdown,
    compute_embeddings,
    make_cached_embedder,
    search_sessions,
    read_session_window,
    search_memory

# ---------------------------------------------------------------------------
# Code- and identifier-aware tokenizer
# ---------------------------------------------------------------------------

function _is_cjk(c::Char)
    cp = UInt32(c)
    return (0x4E00 <= cp <= 0x9FFF) ||
           (0x3400 <= cp <= 0x4DBF) ||
           (0x3040 <= cp <= 0x30FF) ||
           (0xAC00 <= cp <= 0xD7AF)
end

function _emit_camel_splits!(tokens::Vector{String}, raw_piece::AbstractString)
    # Split camelCase / PascalCase / ACRONYMWord boundaries on ASCII identifiers
    # e.g. "MemoryStore" -> ["memory", "store"], "HTTPClient" -> ["http", "client"]
    parts = String[]
    buf = IOBuffer()
    chars = collect(raw_piece)
    n = length(chars)
    for i in 1:n
        c = chars[i]
        if i > 1 && isuppercase(c)
            prev = chars[i - 1]
            next_is_lower = i < n && islowercase(chars[i + 1])
            if islowercase(prev) || isdigit(prev) || (isuppercase(prev) && next_is_lower)
                s = String(take!(buf))
                isempty(s) || push!(parts, lowercase(s))
            end
        end
        write(buf, c)
    end
    rem = String(take!(buf))
    isempty(rem) || push!(parts, lowercase(rem))
    if length(parts) > 1
        for p in parts
            length(p) >= 2 && push!(tokens, p)
        end
    end
    return nothing
end

"""
    tokenize_text(text) -> Vector{String}

Tokenize text for BM25 lexical search while preserving exact technical
identifiers (`CVE-2026-4113`, `deploy.yml`, `48effe6`, `ring_buffer_slots`)
alongside their sub-tokens and camelCase splits. Also generates CJK character
unigrams and bigrams so non-space-delimited scripts are searchable.
"""
function tokenize_text(text::AbstractString)
    tokens = String[]
    s = String(text)
    isempty(s) && return tokens

    # 1. Extract CJK runs as unigrams + bigrams
    cjk_buf = Char[]
    function flush_cjk!()
        isempty(cjk_buf) && return nothing
        for c in cjk_buf
            push!(tokens, string(c))
        end
        for i in 1:(length(cjk_buf) - 1)
            push!(tokens, string(cjk_buf[i], cjk_buf[i + 1]))
        end
        empty!(cjk_buf)
        return nothing
    end

    for c in s
        if _is_cjk(c)
            push!(cjk_buf, c)
        else
            flush_cjk!()
        end
    end
    flush_cjk!()

    # 2. Extract word/identifier spans (preserving internal '-', '_', '.', '/', ':')
    for m in eachmatch(r"[A-Za-z0-9\p{L}\p{N}](?:[A-Za-z0-9\p{L}\p{N}_\-\./:]*[A-Za-z0-9\p{L}\p{N}])?", s)
        raw = m.match
        # Skip pure CJK spans already handled above
        all(_is_cjk, raw) && continue

        lower = lowercase(raw)
        push!(tokens, lower)

        # If it's a compound identifier, also emit sub-parts so both
        # "CVE-2026-4113" and "4113" (or "deploy.yml" and "deploy") match.
        if occursin(r"[_\-\./:]", raw)
            for sub in split(raw, r"[_\-\./:]+"; keepempty = false)
                sub_lower = lowercase(sub)
                if sub_lower != lower && !isempty(sub_lower)
                    push!(tokens, sub_lower)
                end
                _emit_camel_splits!(tokens, sub)
            end
        else
            _emit_camel_splits!(tokens, raw)
        end
    end

    return tokens
end

# ---------------------------------------------------------------------------
# Pure-Julia Okapi BM25 inverted index
# ---------------------------------------------------------------------------

"""
    BM25Document

A single searchable unit (a Markdown chunk or a raw session turn).
"""
struct BM25Document
    id::String
    text::String
    source::String
    source_type::Symbol
    line_start::Int
    line_end::Int
    timestamp::Union{Nothing,DateTime}
    metadata::Dict{String,Any}
end

function BM25Document(
    id::AbstractString,
    text::AbstractString;
    source::AbstractString = String(id),
    source_type::Symbol = :memory,
    line_start::Int = 1,
    line_end::Int = 1,
    timestamp::Union{Nothing,DateTime} = nothing,
    metadata::Dict{String,Any} = Dict{String,Any}(),
)
    return BM25Document(
        String(id),
        String(text),
        String(source),
        source_type,
        line_start,
        line_end,
        timestamp,
        metadata,
    )
end

"""
    SearchResult

Ranked hit returned by BM25 or hybrid search.
"""
struct SearchResult
    doc::BM25Document
    score::Float64
    bm25_score::Float64
    semantic_score::Float64
end

"""
    BM25Index(; k1=1.5, b=0.75)

Pure-Julia Okapi BM25 inverted index with zero external dependencies.
Supports incremental document insertion via [`add_document!`](@ref).
"""
mutable struct BM25Index
    k1::Float64
    b::Float64
    docs::Vector{BM25Document}
    doc_lengths::Vector{Int}
    total_length::Int
    postings::Dict{String,Vector{Tuple{Int,Int}}}
end

function BM25Index(; k1::Real = 1.5, b::Real = 0.75)
    k1 >= 0 || throw(ArgumentError("k1 must be >= 0"))
    0.0 <= b <= 1.0 || throw(ArgumentError("b must be in [0, 1]"))
    return BM25Index(Float64(k1), Float64(b), BM25Document[], Int[], 0, Dict{String,Vector{Tuple{Int,Int}}}())
end

"""
    add_document!(idx, doc)

Insert a document into a [`BM25Index`](@ref) incrementally.
"""
function add_document!(idx::BM25Index, doc::BM25Document)
    tokens = tokenize_text(doc.text)
    push!(idx.docs, doc)
    doc_id = length(idx.docs)
    len = length(tokens)
    push!(idx.doc_lengths, len)
    idx.total_length += len

    if len > 0
        tf_map = Dict{String,Int}()
        for tok in tokens
            tf_map[tok] = get(tf_map, tok, 0) + 1
        end
        for (term, tf) in tf_map
            plist = get!(idx.postings, term) do
                Tuple{Int,Int}[]
            end
            push!(plist, (doc_id, tf))
        end
    end
    return idx
end

"""
    bm25_index(docs; k1=1.5, b=0.75) -> BM25Index

Build a [`BM25Index`](@ref) from a vector of [`BM25Document`](@ref)s.
"""
function bm25_index(docs::AbstractVector{BM25Document}; k1::Real = 1.5, b::Real = 0.75)
    idx = BM25Index(; k1 = k1, b = b)
    for doc in docs
        add_document!(idx, doc)
    end
    return idx
end

function _matches_filters(
    doc::BM25Document,
    source_types::Union{Nothing,AbstractSet{Symbol}},
    since::Union{Nothing,DateTime},
    until::Union{Nothing,DateTime},
)
    if source_types !== nothing && !(doc.source_type in source_types)
        return false
    end
    if since !== nothing && (doc.timestamp === nothing || doc.timestamp < since)
        return false
    end
    if until !== nothing && (doc.timestamp === nothing || doc.timestamp > until)
        return false
    end
    return true
end

"""
    bm25_search(idx, query; top_k=8, source_types=nothing, since=nothing, until=nothing, min_score=0.0) -> Vector{SearchResult}

Score and rank documents in `idx` against `query` using Okapi BM25 with
non-negative Robertson-Sparck Jones IDF:

    IDF(t) = log(1 + (N - n_t + 0.5) / (n_t + 0.5))
"""
function bm25_search(
    idx::BM25Index,
    query::AbstractString;
    top_k::Int = 8,
    source_types::Union{Nothing,AbstractVector{Symbol},AbstractSet{Symbol}} = nothing,
    since::Union{Nothing,DateTime} = nothing,
    until::Union{Nothing,DateTime} = nothing,
    min_score::Real = 0.0,
)
    top_k > 0 || throw(ArgumentError("top_k must be > 0"))
    N = length(idx.docs)
    N == 0 && return SearchResult[]

    q_tokens = unique(tokenize_text(query))
    isempty(q_tokens) && return SearchResult[]

    allowed_types =
        source_types === nothing ? nothing :
        (source_types isa AbstractSet{Symbol} ? source_types : Set{Symbol}(source_types))

    avgdl = idx.total_length > 0 ? (idx.total_length / N) : 1.0
    k1 = idx.k1
    b = idx.b

    scores = Dict{Int,Float64}()
    for term in q_tokens
        plist = get(idx.postings, term, nothing)
        plist === nothing && continue
        df = length(plist)
        idf = log(1.0 + (N - df + 0.5) / (df + 0.5))
        for (doc_i, tf) in plist
            dl = idx.doc_lengths[doc_i]
            denom = tf + k1 * (1.0 - b + b * (dl / avgdl))
            term_score = idf * (tf * (k1 + 1.0)) / denom
            scores[doc_i] = get(scores, doc_i, 0.0) + term_score
        end
    end

    results = SearchResult[]
    for (doc_i, sc) in scores
        sc >= min_score || continue
        doc = idx.docs[doc_i]
        _matches_filters(doc, allowed_types, since, until) || continue
        push!(results, SearchResult(doc, sc, sc, 0.0))
    end

    # Sort descending by BM25 score, breaking ties by recency (newer first) then doc id
    sort!(
        results;
        by = r -> begin
            ts = r.doc.timestamp
            (
                -r.score,
                ts === nothing ? typemax(Int64) : -Dates.value(ts),
                r.doc.id,
            )
        end,
    )

    return length(results) > top_k ? results[1:top_k] : results
end

# ---------------------------------------------------------------------------
# Cosine similarity, RRF fusion, and optional embeddings
# ---------------------------------------------------------------------------

"""
    cosine_similarity(a, b) -> Float64

Compute cosine similarity between two equal-length numeric vectors.
Returns `0.0` if either vector has zero norm.
"""
function cosine_similarity(a::AbstractVector{<:Real}, b::AbstractVector{<:Real})
    length(a) == length(b) || throw(ArgumentError("embedding vectors must have equal length"))
    dot_ab = 0.0
    norm_a = 0.0
    norm_b = 0.0
    @inbounds for i in eachindex(a, b)
        ai = Float64(a[i])
        bi = Float64(b[i])
        dot_ab += ai * bi
        norm_a += ai * ai
        norm_b += bi * bi
    end
    denom = sqrt(norm_a) * sqrt(norm_b)
    return denom == 0.0 ? 0.0 : dot_ab / denom
end

"""
    rrf_fuse(bm25_results, semantic_results; k=60.0, bm25_weight=1.0, semantic_weight=1.0, top_k=8) -> Vector{SearchResult}

Combine lexical BM25 rankings and dense semantic rankings using Reciprocal
Rank Fusion: `score(d) = bm25_weight / (k + r_bm25) + semantic_weight / (k + r_sem)`.
"""
function rrf_fuse(
    bm25_results::AbstractVector{SearchResult},
    semantic_results::AbstractVector{SearchResult};
    k::Real = 60.0,
    bm25_weight::Real = 1.0,
    semantic_weight::Real = 1.0,
    top_k::Int = 8,
)
    k > 0 || throw(ArgumentError("RRF k must be > 0"))
    top_k > 0 || throw(ArgumentError("top_k must be > 0"))

    by_id = Dict{String,Tuple{BM25Document,Float64,Float64,Float64}}()

    for (rank, r) in enumerate(bm25_results)
        contrib = Float64(bm25_weight) / (Float64(k) + rank)
        existing = get(by_id, r.doc.id, nothing)
        if existing === nothing
            by_id[r.doc.id] = (r.doc, contrib, r.bm25_score, 0.0)
        else
            by_id[r.doc.id] = (existing[1], existing[2] + contrib, max(existing[3], r.bm25_score), existing[4])
        end
    end

    for (rank, r) in enumerate(semantic_results)
        contrib = Float64(semantic_weight) / (Float64(k) + rank)
        existing = get(by_id, r.doc.id, nothing)
        if existing === nothing
            by_id[r.doc.id] = (r.doc, contrib, 0.0, r.semantic_score)
        else
            by_id[r.doc.id] = (existing[1], existing[2] + contrib, existing[3], max(existing[4], r.semantic_score))
        end
    end

    fused = SearchResult[SearchResult(v[1], v[2], v[3], v[4]) for v in values(by_id)]
    sort!(fused; by = r -> (
        -r.score,
        -r.bm25_score,
        r.doc.id,
    ))
    return length(fused) > top_k ? fused[1:top_k] : fused
end

"""
    compute_embeddings(texts; provider="openai", api_key, model=nothing, base_url=nothing, request=HTTP.request) -> Vector{Vector{Float64}}

Fetch dense text embeddings from either OpenAI (`/embeddings`) or Gemini
(`:batchEmbedContents`) using the existing HTTP stack.
"""
function compute_embeddings(
    texts::AbstractVector{<:AbstractString};
    provider::AbstractString = "openai",
    api_key::AbstractString,
    model::Union{Nothing,AbstractString} = nothing,
    base_url::Union{Nothing,AbstractString} = nothing,
    request::Function = HTTP.request,
)
    isempty(texts) && return Vector{Float64}[]
    prov = lowercase(strip(String(provider)))
    key = strip(String(api_key))
    isempty(key) && throw(ArgumentError("api_key cannot be empty for embeddings"))

    if prov == "openai" || prov == "openai_compat"
        resolved_model = model === nothing ? "text-embedding-3-small" : String(model)
        root = base_url === nothing ? "https://api.openai.com/v1" : rstrip(String(base_url), '/')
        url = root * "/embeddings"
        headers = [
            "Authorization" => "Bearer " * key,
            "Content-Type" => "application/json",
        ]
        body = JSON3.write(Dict{String,Any}(
            "model" => resolved_model,
            "input" => String.(texts),
        ))
        resp = request("POST", url, headers, body)
        resp.status == 200 || error("embedding request failed with HTTP $(resp.status): $(String(resp.body))")
        parsed = JSON3.read(String(resp.body))
        parsed isa AbstractDict || error("embedding response is not a JSON object")
        data = get(parsed, :data, nothing)
        data isa AbstractVector || error("embedding response missing data array")
        # OpenAI returns items with :index and :embedding
        indexed = Vector{Tuple{Int,Vector{Float64}}}()
        for item in data
            item isa AbstractDict || continue
            idx = Int(get(item, :index, length(indexed)))
            vec = Float64[Float64(x) for x in item[:embedding]]
            push!(indexed, (idx, vec))
        end
        sort!(indexed; by = first)
        return Vector{Float64}[v for (_, v) in indexed]
    elseif prov == "gemini"
        resolved_model = model === nothing ? "text-embedding-004" : String(model)
        model_path = startswith(resolved_model, "models/") ? resolved_model : "models/" * resolved_model
        root = base_url === nothing ? "https://generativelanguage.googleapis.com/v1beta" : rstrip(String(base_url), '/')
        url = "$(root)/$(model_path):batchEmbedContents"
        headers = [
            "x-goog-api-key" => key,
            "Content-Type" => "application/json",
        ]
        reqs = [
            Dict{String,Any}(
                "model" => model_path,
                "content" => Dict{String,Any}(
                    "parts" => Any[Dict{String,Any}("text" => String(t))],
                ),
            ) for t in texts
        ]
        body = JSON3.write(Dict{String,Any}("requests" => reqs))
        resp = request("POST", url, headers, body)
        resp.status == 200 || error("Gemini embedding request failed with HTTP $(resp.status): $(String(resp.body))")
        parsed = JSON3.read(String(resp.body))
        parsed isa AbstractDict || error("Gemini embedding response is not a JSON object")
        embeddings = get(parsed, :embeddings, nothing)
        embeddings isa AbstractVector || error("Gemini embedding response missing embeddings array")
        out = Vector{Float64}[]
        for emb in embeddings
            emb isa AbstractDict || continue
            push!(out, Float64[Float64(x) for x in emb[:values]])
        end
        return out
    else
        throw(ArgumentError("Unsupported embedding provider: $(provider) (expected \"openai\" or \"gemini\")"))
    end
end

"""
    make_cached_embedder(; cache_path, provider="openai", api_key, model=nothing, base_url=nothing, request=HTTP.request) -> Function

Return an embedding callback `texts::Vector{String} -> Vector{Vector{Float64}}`
backed by a SHA-256 disk cache so unchanged memory chunks are never re-embedded.
"""
function make_cached_embedder(;
    cache_path::AbstractString,
    provider::AbstractString = "openai",
    api_key::AbstractString,
    model::Union{Nothing,AbstractString} = nothing,
    base_url::Union{Nothing,AbstractString} = nothing,
    request::Function = HTTP.request,
)
    cache_lock = ReentrantLock()
    cache = Dict{String,Vector{Float64}}()
    cpath = String(cache_path)

    if isfile(cpath)
        try
            parsed = JSON3.read(read(cpath, String))
            if parsed isa AbstractDict
                for (k, v) in pairs(parsed)
                    v isa AbstractVector || continue
                    cache[String(k)] = Float64[Float64(x) for x in v]
                end
            end
        catch e
            @debug "Failed to load embedding cache, starting fresh" path=cpath exception=e
        end
    end

    return function (texts::AbstractVector{<:AbstractString})
        strs = String.(texts)
        hashes = [bytes2hex(sha256(t)) for t in strs]

        missing_indices = Int[]
        missing_texts = String[]
        lock(cache_lock) do
            for (i, h) in enumerate(hashes)
                if !haskey(cache, h)
                    push!(missing_indices, i)
                    push!(missing_texts, strs[i])
                end
            end
        end

        if !isempty(missing_texts)
            vecs = compute_embeddings(
                missing_texts;
                provider = provider,
                api_key = api_key,
                model = model,
                base_url = base_url,
                request = request,
            )
            lock(cache_lock) do
                for (j, orig_i) in enumerate(missing_indices)
                    cache[hashes[orig_i]] = vecs[j]
                end
                try
                    mkpath(dirname(cpath))
                    open(cpath, "w") do io
                        write(io, JSON3.write(cache))
                    end
                catch e
                    @debug "Failed to persist embedding cache" path=cpath exception=e
                end
            end
        end

        return lock(cache_lock) do
            Vector{Float64}[cache[h] for h in hashes]
        end
    end
end

# ---------------------------------------------------------------------------
# Markdown chunking (with line numbers and heading context)
# ---------------------------------------------------------------------------

function _flush_markdown_chunk!(
    docs::Vector{BM25Document},
    buf_lines::Vector{String},
    source::String,
    source_type::Symbol,
    current_heading::String,
    chunk_start::Int,
    chunk_end::Int,
    chunk_num::Int,
)::Int
    body = String(strip(join(buf_lines, "\n")))
    empty!(buf_lines)
    isempty(body) && return chunk_num
    next_num = chunk_num + 1
    full_text = if !isempty(current_heading) && !startswith(body, "#")
        current_heading * "\n" * body
    else
        body
    end
    id = "$(source)#L$(chunk_start)-L$(chunk_end)"
    push!(
        docs,
        BM25Document(
            id,
            full_text;
            source = source,
            source_type = source_type,
            line_start = chunk_start,
            line_end = chunk_end,
            metadata = Dict{String,Any}("heading" => current_heading, "chunk" => next_num),
        ),
    )
    return next_num
end

"""
    chunk_markdown(content; source, source_type=:memory, max_chunk_chars=1_200) -> Vector{BM25Document}

Split a Markdown document into heading-aware chunks with accurate 1-indexed
`line_start` / `line_end` ranges for `memory_search` and `memory_get`.
"""
function chunk_markdown(
    content::AbstractString;
    source::AbstractString,
    source_type::Symbol = :memory,
    max_chunk_chars::Int = 1_200,
)
    max_chunk_chars > 0 || throw(ArgumentError("max_chunk_chars must be > 0"))
    text = String(content)
    isempty(strip(text)) && return BM25Document[]

    src = String(source)
    lines = split(text, '\n')
    docs = BM25Document[]

    current_heading = ""
    buf_lines = String[]
    chunk_start = 1
    chunk_end = 0
    chunk_num = 0

    for (ln, raw_line) in enumerate(lines)
        line = String(raw_line)
        is_heading = occursin(r"^\s{0,3}#{1,6}\s+", line)

        if is_heading
            chunk_num = _flush_markdown_chunk!(
                docs, buf_lines, src, source_type, current_heading, chunk_start, chunk_end, chunk_num,
            )
            current_heading = String(strip(line))
            chunk_start = ln
            chunk_end = ln
            push!(buf_lines, line)
            continue
        end

        if isempty(buf_lines)
            isempty(strip(line)) && continue
            chunk_start = ln
        end

        projected_len = sum(length, buf_lines; init = 0) + length(buf_lines) + length(line)
        if !isempty(buf_lines) && projected_len > max_chunk_chars
            chunk_num = _flush_markdown_chunk!(
                docs, buf_lines, src, source_type, current_heading, chunk_start, chunk_end, chunk_num,
            )
            isempty(strip(line)) && continue
            chunk_start = ln
        end

        push!(buf_lines, line)
        chunk_end = ln
    end
    _flush_markdown_chunk!(docs, buf_lines, src, source_type, current_heading, chunk_start, chunk_end, chunk_num)

    return docs
end

# ---------------------------------------------------------------------------
# High-level search helpers: sessions + memory
# ---------------------------------------------------------------------------

function _load_session_history_by_dir_name(store::SessionStore, dir_name::AbstractString)
    path = joinpath(store.workspace, "sessions", String(dir_name), "history.jsonl")
    isfile(path) || return TurnRecord[]
    # load_history sanitizes session_key; dir_name is already sanitized so this is safe
    return load_history(store, dir_name)
end

"""
    search_sessions(store, query; session_key=nothing, all_sessions=false, since=nothing, until=nothing, top_k=8) -> Vector{SearchResult}

Run pure-Julia BM25 search over immutable raw `history.jsonl` transcripts.
When `all_sessions=true` (or `session_key === nothing`), searches all persisted
sessions in `store`; otherwise searches only `session_key`.
"""
function search_sessions(
    store::SessionStore,
    query::AbstractString;
    session_key::Union{Nothing,AbstractString} = nothing,
    all_sessions::Bool = false,
    since::Union{Nothing,DateTime} = nothing,
    until::Union{Nothing,DateTime} = nothing,
    top_k::Int = 8,
)
    target_sessions = if all_sessions || session_key === nothing
        list_sessions(store)
    else
        String[sanitize_session_key(session_key)]
    end
    isempty(target_sessions) && return SearchResult[]

    idx = BM25Index()
    for sk in target_sessions
        turns = try
            _load_session_history_by_dir_name(store, sk)
        catch e
            @debug "Skipping unreadable session history during search" session=sk exception=e
            TurnRecord[]
        end
        for (turn_idx, turn) in enumerate(turns)
            doc = BM25Document(
                "session:$(sk)#$(turn_idx)",
                turn.text;
                source = sk,
                source_type = :session_turn,
                line_start = turn_idx,
                line_end = turn_idx,
                timestamp = turn.timestamp,
                metadata = Dict{String,Any}(
                    "session_key" => sk,
                    "turn_index" => turn_idx,
                    "role" => String(turn.role),
                ),
            )
            add_document!(idx, doc)
        end
    end

    return bm25_search(idx, query; top_k = top_k, since = since, until = until)
end

"""
    read_session_window(store, session_key, center_turn; before=3, after=3, max_chars=8_000) -> String

Read verbatim turns `[center_turn - before, center_turn + after]` from a
session's `history.jsonl` transcript.
"""
function read_session_window(
    store::SessionStore,
    session_key::AbstractString,
    center_turn::Int;
    before::Int = 3,
    after::Int = 3,
    max_chars::Int = 8_000,
)
    center_turn > 0 || throw(ArgumentError("center_turn must be >= 1"))
    before >= 0 || throw(ArgumentError("before must be >= 0"))
    after >= 0 || throw(ArgumentError("after must be >= 0"))
    max_chars > 0 || throw(ArgumentError("max_chars must be > 0"))

    turns = load_history(store, session_key)
    isempty(turns) && return "No history found for session $(session_key)."

    lo = clamp(center_turn - before, 1, length(turns))
    hi = clamp(center_turn + after, 1, length(turns))
    if lo > hi
        return "Turn $(center_turn) is out of range (session has $(length(turns)) turns)."
    end

    lines = String[
        "Session $(session_key) — turns $(lo)..$(hi) of $(length(turns)):",
        "",
    ]
    total = sum(length, lines)
    for i in lo:hi
        t = turns[i]
        marker = i == center_turn ? ">>> " : "    "
        ts = Dates.format(t.timestamp, dateformat"yyyy-mm-dd HH:MM:SS")
        entry = "$(marker)[#$(i)] $(ts)Z $(t.role): $(t.text)"
        if total + length(entry) + 1 > max_chars
            remaining = max(0, max_chars - total - 24)
            if remaining > 0
                push!(lines, String(first(entry, remaining)) * "... [truncated]")
            end
            break
        end
        push!(lines, entry)
        total += length(entry) + 1
    end
    return join(lines, "\n")
end

function _collect_memory_documents(
    memory_store::Union{Nothing,MemoryStore},
    session_key::Union{Nothing,AbstractString},
    global_memory_store::Union{Nothing,GlobalMemoryStore},
    user_id::Union{Nothing,AbstractString};
    include_history::Bool = true,
)
    docs = BM25Document[]

    if memory_store !== nothing && session_key !== nothing && !isempty(strip(String(session_key)))
        mem = load_memory(memory_store, session_key)
        append!(docs, chunk_markdown(mem; source = "MEMORY.md", source_type = :memory))

        for topic in list_memory_topics(memory_store, session_key)
            content = load_memory_topic(memory_store, session_key, topic)
            append!(docs, chunk_markdown(content; source = "topics/$(topic).md", source_type = :topic))
        end

        if include_history
            hpath = history_path(memory_store, session_key)
            if isfile(hpath)
                hist = try
                    read(hpath, String)
                catch _
                    ""
                end
                append!(docs, chunk_markdown(hist; source = "HISTORY.md", source_type = :history))
            end
        end
    end

    if global_memory_store !== nothing && user_id !== nothing && !isempty(strip(String(user_id)))
        gmem = load_global_memory(global_memory_store, user_id)
        append!(docs, chunk_markdown(gmem; source = "global:MEMORY.md", source_type = :global_memory))

        for topic in list_global_topics(global_memory_store, user_id)
            content = load_global_topic(global_memory_store, user_id, topic)
            append!(docs, chunk_markdown(content; source = "global:topics/$(topic).md", source_type = :global_topic))
        end
    end

    return docs
end

"""
    search_memory(memory_store, query; session_key=nothing, global_memory_store=nothing, user_id=nothing, include_history=true, top_k=8, embed_fn=nothing) -> Vector{SearchResult}

Search curated memory files (`MEMORY.md`, `topics/*.md`, `HISTORY.md`, and
global user profile/topics) using pure-Julia BM25, optionally fused via RRF
with dense embeddings when `embed_fn` is provided.
"""
function search_memory(
    memory_store::Union{Nothing,MemoryStore},
    query::AbstractString;
    session_key::Union{Nothing,AbstractString} = nothing,
    global_memory_store::Union{Nothing,GlobalMemoryStore} = nothing,
    user_id::Union{Nothing,AbstractString} = nothing,
    include_history::Bool = true,
    top_k::Int = 8,
    embed_fn::Union{Nothing,Function} = nothing,
)
    top_k > 0 || throw(ArgumentError("top_k must be > 0"))
    docs = _collect_memory_documents(
        memory_store,
        session_key,
        global_memory_store,
        user_id;
        include_history = include_history,
    )
    isempty(docs) && return SearchResult[]

    idx = bm25_index(docs)
    candidate_k = embed_fn === nothing ? top_k : max(top_k * 3, 20)
    bm25_hits = bm25_search(idx, query; top_k = candidate_k)

    embed_fn === nothing && return bm25_hits

    # Hybrid path: embed query + documents and fuse with RRF; fall back to BM25 on error
    semantic_hits = try
        texts = String[String(query); [d.text for d in docs]]
        vecs = embed_fn(texts)
        if length(vecs) != length(texts)
            error("embed_fn returned $(length(vecs)) vectors for $(length(texts)) inputs")
        end
        qvec = vecs[1]
        sem = SearchResult[]
        for (i, d) in enumerate(docs)
            sim = cosine_similarity(qvec, vecs[i + 1])
            sim > 0.0 && push!(sem, SearchResult(d, sim, 0.0, sim))
        end
        sort!(sem; by = r -> (-r.semantic_score, r.doc.id))
        length(sem) > candidate_k ? sem[1:candidate_k] : sem
    catch e
        @warn "Hybrid memory embedding search failed; falling back to BM25" exception=(e, catch_backtrace())
        return length(bm25_hits) > top_k ? bm25_hits[1:top_k] : bm25_hits
    end

    return rrf_fuse(bm25_hits, semantic_hits; top_k = top_k)
end

end # module MemorySearch

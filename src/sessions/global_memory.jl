module GlobalMemory

using Dates
using JSON3

using ..LLM: AbstractLLMProvider, chat_completion
using ..Memory: sanitize_topic_slug

export GlobalMemoryStore,
    global_memory_path,
    global_memory_topics_dir,
    global_memory_topic_path,
    list_global_topics,
    load_global_memory,
    save_global_memory!,
    load_global_topic,
    save_global_topic!,
    append_global_note!,
    consolidate_global_memory!

const GLOBAL_MEMORY_CONSOLIDATION_INSTRUCTIONS = """
You maintain a persistent user profile across all conversations.
Merge the new fact into the existing profile using these rules:
- Deduplicate: if the fact is already captured, keep only one version.
- Resolve contradictions: prefer the newer information.
- Organize: group related facts into coherent sections (preferences, background, interests, tools, etc.).
- Be concise: remove stale or redundant entries.
- Do not include secrets or credentials.
Output only the updated profile in Markdown. No preamble or commentary.
"""

"""
    GlobalMemoryStore(; data_dir="~/.krill")

Persists per-user global memory under:
`data_dir/global_memory/<user_id>/MEMORY.md`

Keyed by `user_id` (not session key), so memory is shared across
channels (Telegram, Discord) for the same user.
"""
struct GlobalMemoryStore
    data_dir::String
end

function GlobalMemoryStore(; data_dir::AbstractString = joinpath(homedir(), ".krill"))
    return GlobalMemoryStore(String(data_dir))
end

function _global_memory_dir(store::GlobalMemoryStore, user_id::AbstractString)
    safe = replace(String(user_id), r"[^A-Za-z0-9_\-]" => "_")
    dir = joinpath(store.data_dir, "global_memory", safe)
    mkpath(dir)
    return dir
end

"""
    global_memory_path(store, user_id) -> String

Return the path to the global MEMORY.md for a user.
"""
function global_memory_path(store::GlobalMemoryStore, user_id::AbstractString)
    return joinpath(_global_memory_dir(store, user_id), "MEMORY.md")
end

"""
    global_memory_topics_dir(store, user_id) -> String

Return the `topics/` directory for a user's global memory, creating it if needed.
"""
function global_memory_topics_dir(store::GlobalMemoryStore, user_id::AbstractString)
    dir = joinpath(_global_memory_dir(store, user_id), "topics")
    mkpath(dir)
    return dir
end

"""
    global_memory_topic_path(store, user_id, topic) -> String

Return the path to a user's global topic note (`topics/<slug>.md`).
"""
function global_memory_topic_path(store::GlobalMemoryStore, user_id::AbstractString, topic::AbstractString)
    slug = sanitize_topic_slug(topic)
    return joinpath(global_memory_topics_dir(store, user_id), slug * ".md")
end

"""
    list_global_topics(store, user_id) -> Vector{String}

Return sorted global topic slugs stored for `user_id`.
"""
function list_global_topics(store::GlobalMemoryStore, user_id::AbstractString)
    safe = replace(String(user_id), r"[^A-Za-z0-9_\-]" => "_")
    dir = joinpath(store.data_dir, "global_memory", safe, "topics")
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
    load_global_memory(store, user_id) -> String

Read the global MEMORY.md for a user. Returns an empty string if missing.
"""
function load_global_memory(store::GlobalMemoryStore, user_id::AbstractString)
    path = global_memory_path(store, user_id)
    isfile(path) || return ""
    return read(path, String)
end

"""
    save_global_memory!(store, user_id, content)

Overwrite the global MEMORY.md for a user.
"""
function save_global_memory!(
    store::GlobalMemoryStore,
    user_id::AbstractString,
    content::AbstractString,
)
    path = global_memory_path(store, user_id)
    open(path, "w") do io
        write(io, String(content))
    end
    return nothing
end

"""
    load_global_topic(store, user_id, topic) -> String

Read a user's global topic note (`topics/<slug>.md`). Returns empty string if missing.
"""
function load_global_topic(store::GlobalMemoryStore, user_id::AbstractString, topic::AbstractString)
    slug = sanitize_topic_slug(topic)
    safe = replace(String(user_id), r"[^A-Za-z0-9_\-]" => "_")
    path = joinpath(store.data_dir, "global_memory", safe, "topics", slug * ".md")
    isfile(path) || return ""
    return read(path, String)
end

"""
    save_global_topic!(store, user_id, topic, content)

Overwrite a user's global topic note (`topics/<slug>.md`).
"""
function save_global_topic!(
    store::GlobalMemoryStore,
    user_id::AbstractString,
    topic::AbstractString,
    content::AbstractString,
)
    path = global_memory_topic_path(store, user_id, topic)
    open(path, "w") do io
        write(io, String(content))
    end
    return nothing
end

"""
    append_global_note!(store, user_id, note; topic=nothing, timestamp=now(UTC))

Append a timestamped note to either a global topic file or the user's global `MEMORY.md`.
"""
function append_global_note!(
    store::GlobalMemoryStore,
    user_id::AbstractString,
    note::AbstractString;
    topic::Union{Nothing,AbstractString} = nothing,
    timestamp::DateTime = now(UTC),
)
    text = strip(String(note))
    isempty(text) && throw(ArgumentError("memory note cannot be empty"))
    path = topic === nothing ? global_memory_path(store, user_id) : global_memory_topic_path(store, user_id, topic)
    has_content = isfile(path) && filesize(path) > 0
    date_tag = Dates.format(timestamp, dateformat"yyyy-mm-dd")
    open(path, "a") do io
        has_content && println(io)
        println(io, "- [", date_tag, "] ", text)
    end
    return path
end

"""
    consolidate_global_memory!(provider, store, user_id, new_fact; max_output_tokens=800)

Merge `new_fact` into the user's existing global memory using the LLM.
The result is a clean, deduplicated, reorganized profile written back to MEMORY.md.

Returns the updated memory content, or throws on LLM failure.
"""
function consolidate_global_memory!(
    provider::AbstractLLMProvider,
    store::GlobalMemoryStore,
    user_id::AbstractString,
    new_fact::AbstractString;
    max_output_tokens::Union{Nothing,Integer} = 800,
)
    existing = load_global_memory(store, user_id)
    existing_block = isempty(strip(existing)) ? "(empty)" : strip(existing)

    prompt = join(
        String[
            "Current profile:",
            existing_block,
            "",
            "New fact to incorporate:",
            strip(String(new_fact)),
            "",
            "Rewrite the profile now.",
        ], "\n")

    input = Any[Dict{String,Any}(
        "role" => "user",
        "content" => Any[Dict{String,Any}(
            "type" => "input_text",
            "text" => prompt,
        )],
    )]

    response = chat_completion(
        provider,
        input;
        instructions = GLOBAL_MEMORY_CONSOLIDATION_INSTRUCTIONS,
        max_output_tokens = max_output_tokens,
    )

    consolidated = strip(response.text)
    isempty(consolidated) && error("global memory consolidation returned empty content")

    save_global_memory!(store, user_id, consolidated)
    return consolidated
end

end

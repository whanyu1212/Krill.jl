_estimate_tokens(text::AbstractString) = max(1, cld(length(codeunits(text)), 4))

function _estimate_content_tokens(content_items::Vector{Any})
    tokens = 0
    for item in content_items
        if haskey(item, "type") && (item["type"] == "input_text" || item["type"] == "output_text")
            tokens += _estimate_tokens(String(get(item, "text", "")))
        elseif haskey(item, "type") && item["type"] == "input_image"
            tokens += 512
        elseif haskey(item, "type") && item["type"] == "input_file"
            tokens += 1024
        else
            tokens += 32
        end
    end
    return tokens
end

function _turn_to_input_message(turn::TurnRecord)
    role = turn.role === :assistant ? "assistant" : "user"
    # OpenAI Responses requires assistant history text as `output_text`.
    text_part_type = turn.role === :assistant ? "output_text" : "input_text"
    return Dict{String,Any}(
        "role" => role,
        "content" => Any[Dict{String,Any}(
            "type" => text_part_type,
            "text" => turn.text,
        )],
    )
end

function _binary_to_input_item(part::BinaryPart)
    media = lowercase(strip(part.media_type))
    is_internal_url = part.url !== nothing && startswith(part.url, "tg://")
    external_url = is_internal_url ? nothing : part.url

    if startswith(media, "image/")
        item = Dict{String,Any}("type" => "input_image", "mime_type" => part.media_type)
        if part.bytes !== nothing
            item["image_url"] = "data:$(part.media_type);base64,$(base64encode(part.bytes))"
            return item
        elseif external_url !== nothing
            item["image_url"] = external_url
            return item
        end
        fname = something(part.filename, "image")
        return Dict{String,Any}(
            "type" => "input_text",
            "text" => "[Attachment: $(fname) ($(part.media_type)) — media unavailable]",
        )
    end

    item = Dict{String,Any}("type" => "input_file", "mime_type" => part.media_type)
    if part.bytes !== nothing
        item["file_data"] = base64encode(part.bytes)
        if part.filename !== nothing
            item["filename"] = part.filename
        end
        return item
    elseif external_url !== nothing
        if startswith(external_url, "file-") || startswith(external_url, "file_")
            item["file_id"] = external_url
        elseif startswith(external_url, "http://") || startswith(external_url, "https://")
            item["file_url"] = external_url
        else
            item["file_id"] = external_url
        end
        return item
    end
    fname = something(part.filename, "file")
    return Dict{String,Any}(
        "type" => "input_text",
        "text" => "[Attachment: $(fname) ($(part.media_type)) — media unavailable]",
    )
end

function _input_content_from_parts(parts::Vector{ContentPart})
    content = Any[]
    for part in parts
        if part isa TextPart
            push!(content, Dict{String,Any}(
                "type" => "input_text",
                "text" => part.text,
            ))
        elseif part isa BinaryPart
            item = _binary_to_input_item(part)
            item === nothing || push!(content, item)
        end
    end
    return content
end

function _resolve_instructions(system_prompt, session_key::AbstractString)
    if system_prompt === nothing
        return nothing
    elseif system_prompt isa Function
        return String(system_prompt(session_key))
    end
    return String(system_prompt)
end

function _append_memory_instructions(
    instructions::Union{Nothing,AbstractString},
    memory_text::Union{Nothing,AbstractString},
)
    memory_text === nothing && return instructions
    clean_memory = strip(String(memory_text))
    isempty(clean_memory) && return instructions

    memory_section = "## Session Memory\n" * clean_memory
    if instructions === nothing
        return memory_section
    end

    base = strip(String(instructions))
    isempty(base) && return memory_section
    return base * "\n\n---\n\n" * memory_section
end

function _slice_max_bytes(s::String, max_bytes::Int)
    max_bytes <= 0 && return ""
    ncodeunits(s) <= max_bytes && return s
    last_good = 0
    i = firstindex(s)
    while i <= ncodeunits(s)
        ni = nextind(s, i)
        if ni - 1 > max_bytes
            break
        end
        last_good = i
        i = ni
    end
    return last_good == 0 ? "" : s[1:last_good]
end

function _truncate_to_token_budget(text::AbstractString, max_tokens::Int)
    max_tokens <= 0 && return ""
    s = String(text)
    _estimate_tokens(s) <= max_tokens && return s
    max_bytes = 4 * max_tokens
    suffix = "\n\n[truncated]"
    if max_bytes <= ncodeunits(suffix)
        return _slice_max_bytes(s, max_bytes)
    end
    prefix = _slice_max_bytes(s, max_bytes - ncodeunits(suffix))
    return prefix * suffix
end

"""
    build_context(system_prompt, history, current_msg; max_context_tokens=64_000, memory_text=nothing, history_summarizer=nothing)

Build a Responses API `input` message array from session history and the current message.
Budgets the full prompt instruction stack (system prompt, bootstrap docs, skills, memory)
together with selected messages against `max_context_tokens`. Oversized instructions are
truncated before message selection, and oldest turns are dropped when the remaining budget
is exceeded; if a `history_summarizer` is provided, dropped turns are summarized and
appended within the remaining budget.
Returns a named tuple `(instructions, messages)`.
"""
function build_context(
    system_prompt,
    history::Vector{TurnRecord},
    current_msg::InboundMessage;
    max_context_tokens::Int = 64_000,
    memory_text::Union{Nothing,AbstractString} = nothing,
    history_summarizer::Union{Nothing,Function} = nothing,
)
    max_context_tokens <= 0 && throw(ArgumentError("max_context_tokens must be > 0"))

    instructions = _resolve_instructions(system_prompt, current_msg.session_key)
    instructions = _append_memory_instructions(instructions, memory_text)

    current_content = _input_content_from_parts(current_msg.content_parts)
    if isempty(current_content)
        current_content = Any[Dict{String,Any}(
            "type" => "input_text",
            "text" => message_text(current_msg),
        )]
    end

    current_message = Dict{String,Any}(
        "role" => "user",
        "content" => current_content,
    )

    current_tokens = _estimate_content_tokens(current_content)
    instruction_budget = max(0, max_context_tokens - current_tokens)

    if instructions !== nothing
        instr_tokens = _estimate_tokens(instructions)
        if instr_tokens > instruction_budget
            @warn "instructions exceed context token budget; truncating" instructions_tokens=instr_tokens budget_tokens=instruction_budget max_context_tokens=max_context_tokens
            if instruction_budget == 0
                instructions = nothing
            else
                truncated = _truncate_to_token_budget(instructions, instruction_budget)
                instructions = isempty(truncated) ? nothing : truncated
            end
        end
    end

    instructions_tokens = instructions === nothing ? 0 : _estimate_tokens(instructions)
    used = instructions_tokens + current_tokens
    selected = Dict{String,Any}[]
    dropped = TurnRecord[]

    for turn in Iterators.reverse(history)
        msg = _turn_to_input_message(turn)
        turn_tokens = _estimate_content_tokens(msg["content"])
        if used + turn_tokens > max_context_tokens
            push!(dropped, turn)
            continue
        end
        push!(selected, msg)
        used += turn_tokens
    end

    reverse!(selected)
    reverse!(dropped)

    # If turns were dropped and a summarizer is available, summarize them
    # and append as a context note within the remaining token budget.
    if !isempty(dropped) && history_summarizer !== nothing
        summary = try
            history_summarizer(dropped)
        catch e
            @warn "history summarizer failed; dropped turns lost" count=length(dropped) exception=(e, catch_backtrace())
            nothing
        end
        if summary !== nothing && !isempty(strip(summary))
            summary_budget = max(0, max_context_tokens - used)
            if summary_budget > 0
                summary_block = "\n\n## Earlier Conversation Summary\nThe following is a summary of earlier conversation that no longer fits in the context window:\n\n$(strip(summary))"
                if instructions === nothing
                    candidate = strip(summary_block)
                    instructions = _truncate_to_token_budget(candidate, summary_budget)
                else
                    candidate = _truncate_to_token_budget(summary_block, summary_budget)
                    isempty(candidate) || (instructions = instructions * candidate)
                end
            end
        end
    end

    push!(selected, current_message)
    return (instructions = instructions, messages = Any[selected...])
end

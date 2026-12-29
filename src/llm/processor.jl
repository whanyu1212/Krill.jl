const _HISTORY_SUMMARY_INSTRUCTIONS = """Summarize the following conversation turns into a concise rolling summary.
Focus on: key topics discussed, decisions made, exact technical identifiers (commit SHAs, paths, flags, ports, IDs), important facts mentioned, and unresolved questions.
If a prior summary is provided, merge the new turns into it cleanly without losing still-relevant details.
Keep the summary factual and concise. Output only the summary text, no preamble."""

function _format_turns_for_summary(turns::Vector{TurnRecord}, max_chars::Int)
    lines = String[]
    total_chars = 0
    per_turn_limit = max(100, max_chars ÷ max(1, length(turns)))
    for turn in turns
        prefix = turn.role === :assistant ? "Assistant" : "User"
        text = turn.text
        if length(text) > per_turn_limit
            text = String(first(text, per_turn_limit)) * "…"
        end
        line = "$(prefix): $(text)"
        total_chars += length(line)
        total_chars > max_chars * 2 && break
        push!(lines, line)
    end
    return join(lines, "\n")
end

function _make_history_summarizer(
    provider::AbstractLLMProvider;
    max_chars::Int = 2_000,
    memory_store::Union{Nothing,MemoryStore} = nothing,
    session_key::Union{Nothing,AbstractString} = nothing,
    history_turn_ids::Union{Nothing,Set{String}} = nothing,
)
    return function (dropped_turns::Vector{TurnRecord})
        isempty(dropped_turns) && return nothing

        prior_summary = ""
        known_ids = String[]
        known_id_set = Set{String}()

        if memory_store !== nothing && session_key !== nothing
            prior_state = try
                load_memory_state(memory_store, session_key)
            catch _
                nothing
            end
            if prior_state !== nothing && !isempty(strip(prior_state.compaction_summary))
                persisted_ids = prior_state.compacted_turn_ids
                checkpoint_valid =
                    !isempty(persisted_ids) &&
                    (history_turn_ids === nothing || any(id -> id in history_turn_ids, persisted_ids))
                if checkpoint_valid
                    prior_summary = strip(prior_state.compaction_summary)
                    append!(known_ids, persisted_ids)
                    union!(known_id_set, persisted_ids)
                end
            end
        end

        delta_turns = if isempty(known_id_set)
            dropped_turns
        else
            TurnRecord[t for t in dropped_turns if !(string(t.message_id) in known_id_set)]
        end

        # Exact cache hit: every dropped turn identity is already folded into prior_summary
        if isempty(delta_turns) && !isempty(prior_summary)
            return prior_summary
        end

        conversation_text = _format_turns_for_summary(delta_turns, max_chars)
        prompt_text = if isempty(prior_summary)
            conversation_text
        else
            "Prior rolling summary:\n$(prior_summary)\n\nAdditional older turns to fold in:\n$(conversation_text)"
        end

        messages = Any[Dict{String,Any}(
            "role" => "user",
            "content" => Any[Dict{String,Any}(
                "type" => "input_text",
                "text" => prompt_text,
            )],
        )]

        response = chat_completion(provider, messages;
            instructions = _HISTORY_SUMMARY_INSTRUCTIONS,
            max_output_tokens = 500,
        )
        summary = strip(response.text)
        isempty(summary) && return nothing

        # Atomically reload latest state.json under session lock so concurrent
        # dreaming consolidation bookkeeping (last_consolidated / failures) is preserved.
        if memory_store !== nothing && session_key !== nothing
            merged_ids = copy(known_ids)
            for t in delta_turns
                tid = string(t.message_id)
                if !(tid in known_id_set)
                    push!(merged_ids, tid)
                    push!(known_id_set, tid)
                end
            end
            try
                update_memory_state!(memory_store, session_key) do st
                    return MemoryState(
                        st.last_consolidated,
                        st.consolidation_failures,
                        summary,
                        length(merged_ids),
                        merged_ids,
                    )
                end
            catch e
                @debug "failed to persist rolling compaction checkpoint" session_key=session_key exception=e
            end
        end

        return summary
    end
end

function _load_bounded_session_memory(
    memory_store::MemoryStore,
    session_key::AbstractString;
    max_lines::Int,
    max_chars::Int,
)
    raw = load_memory(memory_store, session_key)
    topics = list_memory_topics(memory_store, session_key)
    isempty(strip(raw)) && isempty(topics) && return ""
    return bound_memory_for_prompt(
        raw;
        max_lines = max_lines,
        max_chars = max_chars,
        topics = topics,
        scope = :session,
    )
end

function _load_bounded_global_memory(
    global_memory_store,
    user_id::AbstractString;
    max_lines::Int,
    max_chars::Int,
)
    global_memory_store === nothing && return nothing
    parent_mod = parentmodule(@__MODULE__)
    isdefined(parent_mod, :GlobalMemory) || return nothing
    gm = getfield(parent_mod, :GlobalMemory)
    raw = gm.load_global_memory(global_memory_store, user_id)
    topics = gm.list_global_topics(global_memory_store, user_id)
    isempty(strip(raw)) && isempty(topics) && return nothing
    return bound_memory_for_prompt(
        raw;
        max_lines = max_lines,
        max_chars = max_chars,
        topics = topics,
        scope = :global,
    )
end

function _invoke_instructions_builder(
    @nospecialize(builder::Function),
    msg::InboundMessage,
    base_instructions::Union{Nothing,AbstractString},
    memory_text::Union{Nothing,AbstractString},
)
    if applicable(builder, msg, base_instructions, memory_text)
        return builder(msg, base_instructions, memory_text)
    end
    if applicable(builder, msg, base_instructions)
        return builder(msg, base_instructions)
    end
    return builder(msg, base_instructions, memory_text)
end

function _extract_tool_item_name(item)
    if item isa ToolDef
        return item.name
    elseif item isa AbstractDict
        if haskey(item, "name")
            n = item["name"]
            n isa AbstractString && return String(n)
        elseif haskey(item, :name)
            n = item[:name]
            n isa AbstractString && return String(n)
        end
        raw_type = get(item, "type", get(item, :type, nothing))
        if raw_type isa AbstractString
            t = String(raw_type)
            if t == "web_search" || startswith(t, "web_search")
                return "web_search"
            elseif t == "code_interpreter"
                return "code_interpreter"
            end
        end
        if haskey(item, "googleSearch") || haskey(item, :googleSearch) ||
           haskey(item, "urlContext") || haskey(item, :urlContext)
            return "web_search"
        elseif haskey(item, "codeExecution") || haskey(item, :codeExecution)
            return "code_interpreter"
        end
    end
    return nothing
end

function _collect_available_tool_names(resolved_tools, resolved_registry::Union{Nothing,ToolRegistry})
    names = String[]
    seen = Set{String}()
    if resolved_registry !== nothing
        for n in tool_names(resolved_registry)
            if !(n in seen)
                push!(seen, n)
                push!(names, n)
            end
        end
    end
    if resolved_tools isa AbstractVector
        for item in resolved_tools
            n = _extract_tool_item_name(item)
            if n !== nothing && !(n in seen)
                push!(seen, n)
                push!(names, n)
            end
        end
    end
    return names
end

function _filter_tools_for_allowed(resolved_tools, allowed::Union{Nothing,Set{String}})
    (resolved_tools === nothing || allowed === nothing) && return resolved_tools
    if resolved_tools isa AbstractVector
        filtered = Any[]
        for item in resolved_tools
            name = _extract_tool_item_name(item)
            if name === nothing || (name in allowed)
                push!(filtered, item)
            end
        end
        return isempty(filtered) ? nothing : filtered
    end
    return resolved_tools
end

"""
    make_llm_processor(provider; kwargs...) -> Function

Create a session processor compatible with `run_session_loop!`.
Supports text/image/file inputs (from `content_parts`) and Responses API tools options.
When `memory_store` is provided, bounded session memory (and topic index) is loaded
and appended to context instructions for each turn.
When `instructions_builder` is provided, it receives
`(msg, base_instructions, memory_text, global_memory_text)` and can compose per-turn
instructions (for runtime metadata/bootstrap docs/memory policy).
When `enable_history_summarization` is true, turns dropped due to context window
limits are compacted incrementally and checkpointed in session `state.json`.
When `tool_filter` is provided, it is invoked per turn as
`tool_filter(msg, available_tool_names) -> Union{Nothing,Set{String}}` to dynamically
filter both the tool schemas sent to the LLM and the permitted dispatch set.
"""
function make_llm_processor(
    provider::AbstractLLMProvider;
    system_prompt::Union{Nothing,AbstractString,Function} = "You are a helpful assistant.",
    instructions_builder::Union{Nothing,Function} = nothing,
    memory_store::Union{Nothing,MemoryStore} = nothing,
    global_memory_store = nothing,
    max_context_tokens::Int = 64_000,
    max_injected_memory_lines::Int = 200,
    max_injected_memory_chars::Int = 12_000,
    reasoning = nothing,
    tools = nothing,
    tool_registry::Union{Nothing,ToolRegistry} = nothing,
    tool_choice = nothing,
    include = nothing,
    max_output_tokens::Union{Nothing,Integer} = nothing,
    temperature::Union{Nothing,Real} = nothing,
    top_p::Union{Nothing,Real} = nothing,
    stream::Bool = false,
    parallel_tool_calls::Union{Nothing,Bool} = nothing,
    metadata::Union{Nothing,Dict{String,Any}} = nothing,
    max_tool_iterations::Int = 10,
    max_tool_output_chars::Int = 8_000,
    enable_tool_clearing::Bool = true,
    tool_clearing_keep_recent::Int = 2,
    tool_clearing_threshold_chars::Int = 1_500,
    tool_progress::Union{Nothing,Function} = nothing,
    tool_result_progress::Union{Nothing,Function} = nothing,
    on_delta::Union{Nothing,Function} = nothing,
    stream_message_id::Union{Nothing,Function} = nothing,
    stop_check::Union{Nothing,Function} = nothing,
    allowed_tools::Union{Nothing,AbstractVector{<:AbstractString}} = nothing,
    tool_filter::Union{Nothing,Function} = nothing,
    enable_history_summarization::Bool = false,
    history_summarization_max_chars::Int = 2_000,
    hooks = nothing,   # expected: AgentHooks or nothing
    retry = nothing,   # expected: RetryConfig or nothing
)
    resolved_tools, resolved_registry = _resolve_tools_and_registry(tools, tool_registry)
    resolved_allowed = allowed_tools === nothing ? nothing : Set{String}(String.(allowed_tools))
    available_tool_names = _collect_available_tool_names(resolved_tools, resolved_registry)

    return function (msg::InboundMessage, history::Vector{TurnRecord})
        memory_text = if memory_store === nothing
            nothing
        else
            try
                _load_bounded_session_memory(
                    memory_store,
                    msg.session_key;
                    max_lines = max_injected_memory_lines,
                    max_chars = max_injected_memory_chars,
                )
            catch e
                @warn "failed to load session memory for context build" session_key=msg.session_key exception=(
                    e,
                    catch_backtrace(),
                )
                nothing
            end
        end

        global_memory_text = if global_memory_store === nothing
            nothing
        else
            try
                _load_bounded_global_memory(
                    global_memory_store,
                    msg.user_id;
                    max_lines = max_injected_memory_lines,
                    max_chars = max_injected_memory_chars,
                )
            catch e
                @warn "failed to load global memory for context build" user_id=msg.user_id exception=(
                    e,
                    catch_backtrace(),
                )
                nothing
            end
        end

        system_prompt_for_turn = system_prompt
        memory_for_context = memory_text
        if instructions_builder !== nothing
            try
                base_instructions = _resolve_instructions(system_prompt, msg.session_key)
                built = if applicable(instructions_builder, msg, base_instructions, memory_text, global_memory_text)
                    instructions_builder(msg, base_instructions, memory_text, global_memory_text)
                else
                    _invoke_instructions_builder(instructions_builder, msg, base_instructions, memory_text)
                end
                system_prompt_for_turn = built
                # Memory is already incorporated by the builder path.
                memory_for_context = nothing
            catch e
                @warn "failed to build prompt instructions; falling back to system_prompt" session_key=msg.session_key exception=(
                    e,
                    catch_backtrace(),
                )
                system_prompt_for_turn = system_prompt
                memory_for_context = memory_text
            end
        end

        turn_summarizer = if enable_history_summarization
            _make_history_summarizer(
                provider;
                max_chars = history_summarization_max_chars,
                memory_store = memory_store,
                session_key = msg.session_key,
                history_turn_ids = Set{String}(string(t.message_id) for t in history),
            )
        else
            nothing
        end

        ctx = build_context(system_prompt_for_turn, history, msg;
            max_context_tokens = max_context_tokens,
            memory_text = memory_for_context,
            history_summarizer = turn_summarizer,
        )
        _instructions_chars = ctx.instructions === nothing ? 0 : length(ctx.instructions)
        _n_messages = length(ctx.messages)
        @info "turn prompt" session_key=msg.session_key instructions_chars=_instructions_chars context_messages=_n_messages
        @debug "turn prompt instructions" session_key=msg.session_key instructions=ctx.instructions

        resolved_tool_progress = if tool_progress === nothing
            nothing
        else
            (tool_name, arguments) -> tool_progress(msg, tool_name, arguments)
        end
        resolved_tool_result_progress = if tool_result_progress === nothing
            nothing
        else
            (tool_name, ok, duration_ms) -> tool_result_progress(msg, tool_name, ok, duration_ms)
        end
        resolved_on_delta = if on_delta === nothing
            nothing
        else
            delta -> on_delta(msg, delta)
        end

        turn_allowed = resolved_allowed
        if tool_filter !== nothing
            dynamic_allowed = try
                tool_filter(msg, available_tool_names)
            catch e
                @warn "tool_filter failed; falling back to base allowed_tools" session_key=msg.session_key exception=(
                    e,
                    catch_backtrace(),
                )
                nothing
            end
            if dynamic_allowed !== nothing
                dyn_set = dynamic_allowed isa Set{String} ? dynamic_allowed : Set{String}(String.(dynamic_allowed))
                turn_allowed = turn_allowed === nothing ? dyn_set : intersect(turn_allowed, dyn_set)
            end
        end
        turn_tools = _filter_tools_for_allowed(resolved_tools, turn_allowed)

        routing_ctx = (
            channel = msg.channel,
            session_key = msg.session_key,
            chat_id = msg.chat_id,
            user_id = msg.user_id,
        )
        response, tool_events = task_local_storage(:_krill_tool_routing_context, routing_ctx) do
            _chat_with_tool_loop(
                provider,
                ctx.messages;
                instructions = ctx.instructions,
                reasoning = reasoning,
                tools = turn_tools,
                tool_choice = tool_choice,
                include = include,
                max_output_tokens = max_output_tokens,
                temperature = temperature,
                top_p = top_p,
                stream = stream,
                parallel_tool_calls = parallel_tool_calls,
                metadata = metadata,
                tool_registry = resolved_registry,
                tool_progress = resolved_tool_progress,
                tool_result_progress = resolved_tool_result_progress,
                on_delta = resolved_on_delta,
                stop_check = if stop_check === nothing
                    nothing
                else
                    () -> stop_check(msg)
                end,
                max_tool_iterations = max_tool_iterations,
                max_tool_output_chars = max_tool_output_chars,
                enable_tool_clearing = enable_tool_clearing,
                tool_clearing_keep_recent = tool_clearing_keep_recent,
                tool_clearing_threshold_chars = tool_clearing_threshold_chars,
                allowed_tools = turn_allowed,
                session_key = msg.session_key,
                hooks = hooks,
                retry_config = retry,
            )
        end

        usage = response.usage === nothing ? nothing : _usage_dict(response.usage)
        out_metadata = Dict{String,Any}()
        isempty(tool_events) || (out_metadata["tool_events"] = tool_events)
        if stream_message_id !== nothing
            sid = _safe_call(stream_message_id, "stream_message_id callback", nothing, msg)
            if sid !== nothing && !isempty(String(sid))
                out_metadata["streamed_message_id"] = String(sid)
            end
        end
        return (
            text = response.text,
            format = :markdown,
            usage = usage,
            raw = response.raw,
            metadata = isempty(out_metadata) ? nothing : out_metadata,
        )
    end
end

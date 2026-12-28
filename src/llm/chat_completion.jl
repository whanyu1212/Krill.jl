function _maybe_add!(payload::Dict{String,Any}, key::String, value)
    value === nothing && return
    payload[key] = value
end

function _reasoning_effort_from(reasoning)
    reasoning === nothing && return nothing
    if reasoning isa Dict
        if haskey(reasoning, "effort")
            return String(reasoning["effort"])
        elseif haskey(reasoning, :effort)
            return String(reasoning[:effort])
        end
    end
    return nothing
end

"""
    chat_completion(provider, input; kwargs...) -> LLMResponse

Call OpenAI's `POST /v1/responses` endpoint.
`input` should be either a string or a Responses API input message array.

Reference: https://platform.openai.com/docs/api-reference/responses
"""
function _sanitize_responses_input_for_openai(input)
    input isa AbstractVector || return input
    changed = false
    out = Any[]
    for item in input
        if item isa AbstractDict && haskey(item, "content") && item["content"] isa AbstractVector
            new_content = Any[]
            item_changed = false
            for part in item["content"]
                if part isa AbstractDict &&
                   String(get(part, "type", "")) == "input_file" &&
                   startswith(lowercase(strip(String(get(part, "mime_type", "")))), "audio/")
                    fname = String(get(part, "filename", "voice.ogg"))
                    mime = String(get(part, "mime_type", "audio/ogg"))
                    push!(
                        new_content,
                        Dict{String,Any}(
                            "type" => "input_text",
                            "text" => "[Audio attachment: $(fname) ($(mime))]",
                        ),
                    )
                    item_changed = true
                    changed = true
                else
                    push!(new_content, part)
                end
            end
            if item_changed
                copied = Dict{String,Any}(String(k) => v for (k, v) in pairs(item))
                copied["content"] = new_content
                push!(out, copied)
            else
                push!(out, item)
            end
        else
            push!(out, item)
        end
    end
    return changed ? out : input
end

function chat_completion(
    provider::OpenAIProvider,
    input;
    model::Union{Nothing,AbstractString} = nothing,
    instructions::Union{Nothing,AbstractString} = nothing,
    reasoning = nothing,
    tools = nothing,
    tool_choice = nothing,
    include = nothing,
    max_output_tokens::Union{Nothing,Integer} = nothing,
    temperature::Union{Nothing,Real} = nothing,
    top_p::Union{Nothing,Real} = nothing,
    stream::Bool = false,
    parallel_tool_calls::Union{Nothing,Bool} = nothing,
    metadata::Union{Nothing,Dict{String,Any}} = nothing,
    previous_response_id::Union{Nothing,AbstractString} = nothing,
    retry_config = nothing,
    on_delta::Union{Nothing,Function} = nothing,
)
    payload = Dict{String,Any}(
        "model" => isnothing(model) ? provider.model : String(model),
        "input" => _sanitize_responses_input_for_openai(input),
    )

    _maybe_add!(payload, "instructions", instructions === nothing ? nothing : String(instructions))
    _maybe_add!(payload, "reasoning", reasoning)
    _maybe_add!(payload, "tools", _tools_with_openai_defaults(tools))
    _maybe_add!(payload, "tool_choice", tool_choice)
    _maybe_add!(payload, "include", include)
    _maybe_add!(payload, "max_output_tokens", max_output_tokens === nothing ? nothing : Int(max_output_tokens))
    _maybe_add!(payload, "temperature", temperature === nothing ? nothing : Float64(temperature))
    _maybe_add!(payload, "top_p", top_p === nothing ? nothing : Float64(top_p))
    _maybe_add!(payload, "parallel_tool_calls", parallel_tool_calls)
    _maybe_add!(payload, "metadata", metadata)
    _maybe_add!(
        payload,
        "previous_response_id",
        previous_response_id === nothing ? nothing : String(previous_response_id),
    )
    if stream
        payload["stream"] = true
        parser = _ResponsesSSEParser("POST /responses"; on_delta = on_delta)
        _post_responses_stream(provider, payload, line -> _feed_sse_line!(parser, line); retry_config = retry_config)
        return _finish_sse(parser)
    end

    body = _post_responses(provider, payload; retry_config = retry_config)
    return _parse_and_build_response(provider, body, "POST /responses")
end

function chat_completion(
    provider::GeminiProvider,
    input;
    model::Union{Nothing,AbstractString} = nothing,
    instructions::Union{Nothing,AbstractString} = nothing,
    reasoning = nothing,
    tools = nothing,
    tool_choice = nothing,
    include = nothing,
    max_output_tokens::Union{Nothing,Integer} = nothing,
    temperature::Union{Nothing,Real} = nothing,
    top_p::Union{Nothing,Real} = nothing,
    stream::Bool = false,
    parallel_tool_calls::Union{Nothing,Bool} = nothing,
    metadata::Union{Nothing,Dict{String,Any}} = nothing,
    previous_response_id::Union{Nothing,AbstractString} = nothing,
    retry_config = nothing,
    on_delta::Union{Nothing,Function} = nothing,
)
    include === nothing || @debug "Gemini native API ignores `include` field"
    parallel_tool_calls === nothing || @debug "Gemini native API ignores `parallel_tool_calls` field"
    metadata === nothing || @debug "Gemini native API ignores `metadata` field"
    previous_response_id === nothing || @debug "Gemini native API ignores `previous_response_id` field"

    effective_model = isnothing(model) ? provider.model : String(model)
    contents = if input isa AbstractString
        Any[
            Dict{String,Any}(
            "role" => "user",
            "parts" => Any[Dict{String,Any}("text" => String(input))],
        ),
        ]
    else
        _responses_messages_to_gemini_contents(Vector{Any}(input))
    end

    payload = Dict{String,Any}(
        "contents" => contents,
    )

    if instructions !== nothing && !isempty(strip(String(instructions)))
        payload["systemInstruction"] = Dict{String,Any}(
            "parts" => Any[Dict{String,Any}("text" => String(instructions))],
        )
    end

    gemini_tools = _tools_openai_to_gemini(tools)
    _maybe_add!(payload, "tools", gemini_tools)
    _maybe_add!(payload, "toolConfig", _tool_config_for_gemini(tool_choice))

    # Gemini requires include_server_side_tool_invocations when mixing built-in
    # tools (googleSearch, codeExecution, urlContext, etc.) with function calling.
    if _has_mixed_gemini_tools(gemini_tools)
        tc = get!(Dict{String,Any}, payload, "toolConfig")
        tc["includeServerSideToolInvocations"] = true
    end

    thinking_config = _ensure_gemini_thought_signatures(
        _thinking_config_for_gemini(reasoning),
        tools,
    )
    _maybe_add!(
        payload,
        "generationConfig",
        _gemini_generation_config(
            max_output_tokens = max_output_tokens,
            temperature = temperature,
            top_p = top_p,
            thinking_config = thinking_config,
        ),
    )

    if stream && on_delta !== nothing
        endpoint = "POST /models/$(effective_model):streamGenerateContent"
        parser = _GeminiSSEParser(provider, endpoint; on_delta = on_delta)
        _post_generate_content_stream(
            provider,
            effective_model,
            payload,
            line -> _feed_sse_line!(parser, line);
            retry_config = retry_config,
        )
        return _finish_sse(parser)
    end

    body = _post_generate_content(provider, effective_model, payload; retry_config = retry_config)
    return _parse_and_build_response(provider, body, "POST /models/$(effective_model):generateContent")
end

function chat_completion(
    provider::_ChatCompletionsProvider,
    input;
    model::Union{Nothing,AbstractString} = nothing,
    instructions::Union{Nothing,AbstractString} = nothing,
    reasoning = nothing,
    tools = nothing,
    tool_choice = nothing,
    include = nothing,
    max_output_tokens::Union{Nothing,Integer} = nothing,
    temperature::Union{Nothing,Real} = nothing,
    top_p::Union{Nothing,Real} = nothing,
    stream::Bool = false,
    parallel_tool_calls::Union{Nothing,Bool} = nothing,
    metadata::Union{Nothing,Dict{String,Any}} = nothing,
    previous_response_id::Union{Nothing,AbstractString} = nothing,
    retry_config = nothing,
    on_delta::Union{Nothing,Function} = nothing,
)
    include === nothing || @debug "OpenAI-compatible chat/completions ignores `include` field"
    previous_response_id === nothing || @debug "OpenAI-compatible chat/completions ignores `previous_response_id` field"

    messages = if input isa AbstractString
        _responses_messages_to_chat_messages(
            instructions,
            Any[Dict{String,Any}(
                "role" => "user",
                "content" => Any[Dict{String,Any}("type" => "input_text", "text" => String(input))],
            )],
        )
    else
        _responses_messages_to_chat_messages(instructions, Vector{Any}(input))
    end

    payload = Dict{String,Any}(
        "model" => isnothing(model) ? provider.model : String(model),
        "messages" => messages,
    )

    chat_tools = _tools_responses_to_chat(tools)
    _maybe_add!(payload, "tools", chat_tools)
    chat_tools !== nothing && _maybe_add!(payload, "tool_choice", _tool_choice_responses_to_chat(tool_choice))
    _maybe_add!(payload, "max_tokens", max_output_tokens === nothing ? nothing : Int(max_output_tokens))
    _maybe_add!(payload, "temperature", temperature === nothing ? nothing : Float64(temperature))
    _maybe_add!(payload, "top_p", top_p === nothing ? nothing : Float64(top_p))
    _maybe_add!(payload, "parallel_tool_calls", parallel_tool_calls)
    _maybe_add!(payload, "metadata", metadata)

    effort = _reasoning_effort_from(reasoning)
    _maybe_add!(payload, "reasoning_effort", effort)
    if provider.extra_body !== nothing
        if provider isa OpenAICompatProvider
            for (k, v) in provider.extra_body
                payload[String(k)] = v
            end
        else
            payload["extra_body"] = provider.extra_body
        end
    end
    if stream
        payload["stream"] = true
        parser = _ChatSSEParser(provider, "POST /chat/completions"; on_delta = on_delta)
        _post_chat_completions_stream(
            provider,
            payload,
            line -> _feed_sse_line!(parser, line);
            retry_config = retry_config,
        )
        return _finish_sse(parser)
    end

    body = _post_chat_completions(provider, payload; retry_config = retry_config)
    return _parse_and_build_response(provider, body, "POST /chat/completions")
end

function chat_completion(
    provider::CodexProvider,
    input;
    model::Union{Nothing,AbstractString} = nothing,
    instructions::Union{Nothing,AbstractString} = nothing,
    reasoning = nothing,
    tools = nothing,
    tool_choice = nothing,
    include = nothing,
    max_output_tokens::Union{Nothing,Integer} = nothing,
    temperature::Union{Nothing,Real} = nothing,
    top_p::Union{Nothing,Real} = nothing,
    stream::Bool = true,
    parallel_tool_calls::Union{Nothing,Bool} = nothing,
    metadata::Union{Nothing,Dict{String,Any}} = nothing,
    previous_response_id::Union{Nothing,AbstractString} = nothing,
    retry_config = nothing,
    on_delta::Union{Nothing,Function} = nothing,
)
    include === nothing || @debug "Codex subscription backend ignores `include` field"
    previous_response_id === nothing ||
        @debug "Codex subscription backend is stateless (store=false); ignoring `previous_response_id`"
    max_output_tokens === nothing || @debug "Codex subscription backend ignores `max_output_tokens`"
    temperature === nothing || @debug "Codex subscription backend ignores `temperature`"
    top_p === nothing || @debug "Codex subscription backend ignores `top_p`"
    metadata === nothing || @debug "Codex subscription backend ignores `metadata`"

    # ChatGPT Codex backend requires input as an array of items, non-empty instructions,
    # store=false, and stream=true unconditionally.
    input_items = if input isa AbstractString
        Any[Dict{String,Any}(
            "role" => "user",
            "content" => Any[Dict{String,Any}("type" => "input_text", "text" => String(input))],
        )]
    else
        _sanitize_responses_input_for_openai(Any[input...])
    end

    effective_instructions = if instructions === nothing || isempty(strip(String(instructions)))
        DEFAULT_CODEX_INSTRUCTIONS
    else
        String(instructions)
    end

    payload = Dict{String,Any}(
        "model" => isnothing(model) ? provider.model : String(model),
        "instructions" => effective_instructions,
        "input" => input_items,
        "store" => false,
        "stream" => true,
    )

    _maybe_add!(payload, "reasoning", reasoning)
    _maybe_add!(payload, "tools", _tools_with_openai_defaults(tools))
    _maybe_add!(payload, "tool_choice", tool_choice)
    _maybe_add!(payload, "parallel_tool_calls", parallel_tool_calls)

    parser = _ResponsesSSEParser("POST /responses"; on_delta = on_delta)
    _post_codex_responses_stream(provider, payload, line -> _feed_sse_line!(parser, line); retry_config = retry_config)
    return _finish_sse(parser)
end

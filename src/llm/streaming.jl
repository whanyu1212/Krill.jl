# Incremental SSE stream parsers for OpenAI Responses / Codex, OpenAI Chat Completions,
# and Gemini streamGenerateContent. Each parser accepts lines incrementally via
# `_feed_sse_line!` (invoking `on_delta(chunk)` in real time as text arrives) and
# produces a normalized `LLMResponse` via `_finish_sse`.

function _invoke_on_delta(on_delta::Union{Nothing,Function}, delta::AbstractString)
    on_delta === nothing && return nothing
    isempty(delta) && return nothing
    try
        on_delta(String(delta))
    catch e
        @debug "on_delta callback failed" exception=e
    end
    return nothing
end

# ─── 1. OpenAI Responses / Codex SSE ─────────────────────────────────

mutable struct _ResponsesSSEParser
    endpoint_label::String
    on_delta::Union{Nothing,Function}
    raw_buf::IOBuffer
    data_lines::Vector{String}
    emitted_delta::Bool
end

function _ResponsesSSEParser(endpoint_label::String; on_delta::Union{Nothing,Function} = nothing)
    return _ResponsesSSEParser(endpoint_label, on_delta, IOBuffer(), String[], false)
end

function _process_responses_sse_event!(p::_ResponsesSSEParser, raw_data::String)
    (isempty(raw_data) || raw_data == "[DONE]") && return nothing
    ev = try
        JSON3.read(raw_data)
    catch _
        return nothing
    end
    ev isa AbstractDict || return nothing
    etype = haskey(ev, :type) ? string(ev[:type]) : ""
    if etype == "response.output_text.delta" && haskey(ev, :delta)
        delta = ev[:delta]
        if delta isa AbstractString
            p.emitted_delta = true
            _invoke_on_delta(p.on_delta, String(delta))
        end
    end
    return nothing
end

function _feed_sse_line!(p::_ResponsesSSEParser, raw_line::AbstractString)
    line = endswith(raw_line, '\r') ? raw_line[1:(end - 1)] : String(raw_line)
    write(p.raw_buf, line, '\n')
    if isempty(line)
        if !isempty(p.data_lines)
            _process_responses_sse_event!(p, join(p.data_lines, "\n"))
            empty!(p.data_lines)
        end
    elseif startswith(line, "data:")
        push!(p.data_lines, strip(line[6:end]))
    end
    return nothing
end

function _finish_sse(p::_ResponsesSSEParser)
    if !isempty(p.data_lines)
        _process_responses_sse_event!(p, join(p.data_lines, "\n"))
        empty!(p.data_lines)
    end
    raw = String(take!(p.raw_buf))
    resp = _parse_codex_sse_response(raw, p.endpoint_label)
    # If server returned plain JSON or output only in completed item without deltas, emit final text once
    if !p.emitted_delta && !isempty(resp.text)
        _invoke_on_delta(p.on_delta, resp.text)
    end
    return resp
end

# ─── 2. OpenAI-Compatible Chat Completions SSE ───────────────────────

mutable struct _ChatSSEParser
    provider::_ChatCompletionsProvider
    endpoint_label::String
    on_delta::Union{Nothing,Function}
    raw_buf::IOBuffer
    data_lines::Vector{String}
    response_id::Union{Nothing,String}
    text_buf::IOBuffer
    tool_calls_by_idx::Dict{Int,Dict{String,Any}}
    usage::Union{Nothing,LLMUsage}
    saw_sse_event::Bool
    saw_done::Bool
    saw_finish_reason::Bool
    emitted_delta::Bool
end

function _ChatSSEParser(
    provider::_ChatCompletionsProvider,
    endpoint_label::String;
    on_delta::Union{Nothing,Function} = nothing,
)
    return _ChatSSEParser(
        provider,
        endpoint_label,
        on_delta,
        IOBuffer(),
        String[],
        nothing,
        IOBuffer(),
        Dict{Int,Dict{String,Any}}(),
        nothing,
        false,
        false,
        false,
        false,
    )
end

function _process_chat_sse_event!(p::_ChatSSEParser, raw_data::String)
    isempty(raw_data) && return nothing
    if raw_data == "[DONE]"
        p.saw_done = true
        return nothing
    end
    parsed = try
        JSON3.read(raw_data)
    catch _
        return nothing
    end
    parsed isa AbstractDict || return nothing
    p.saw_sse_event = true

    if haskey(parsed, :error) && parsed[:error] !== nothing
        msg = _extract_error_description(raw_data, "Chat Completions stream error")
        throw(OpenAIAPIError(p.endpoint_label, msg, 0, false))
    end
    if haskey(parsed, :id) && parsed[:id] !== nothing
        p.response_id = string(parsed[:id])
    end
    if haskey(parsed, :usage) && parsed[:usage] !== nothing
        u = _extract_chat_usage(parsed)
        u !== nothing && (p.usage = u)
    end
    haskey(parsed, :choices) || return nothing
    choices = parsed[:choices]
    isempty(choices) && return nothing
    choice = choices[1]
    if haskey(choice, :finish_reason) && choice[:finish_reason] !== nothing &&
       !isempty(strip(string(choice[:finish_reason])))
        p.saw_finish_reason = true
    end
    haskey(choice, :delta) || return nothing
    delta = choice[:delta]
    delta isa AbstractDict || return nothing

    if haskey(delta, :content) && delta[:content] isa AbstractString
        chunk = String(delta[:content])
        if !isempty(chunk)
            write(p.text_buf, chunk)
            p.emitted_delta = true
            _invoke_on_delta(p.on_delta, chunk)
        end
    end

    if haskey(delta, :tool_calls) && delta[:tool_calls] isa AbstractVector
        for tc in delta[:tool_calls]
            tc isa AbstractDict || continue
            idx = haskey(tc, :index) ? Int(tc[:index]) : length(p.tool_calls_by_idx)
            entry = get!(
                p.tool_calls_by_idx,
                idx,
                Dict{String,Any}("id" => "", "name" => "", "arguments" => ""),
            )
            if haskey(tc, :id) && tc[:id] !== nothing && !isempty(String(tc[:id]))
                entry["id"] = String(tc[:id])
            end
            if haskey(tc, :function) && tc[:function] isa AbstractDict
                fn = tc[:function]
                if haskey(fn, :name) && fn[:name] !== nothing && !isempty(String(fn[:name]))
                    entry["name"] = String(entry["name"]) * String(fn[:name])
                end
                if haskey(fn, :arguments) && fn[:arguments] !== nothing
                    entry["arguments"] = String(entry["arguments"]) * String(fn[:arguments])
                end
            end
        end
    end
    return nothing
end

function _feed_sse_line!(p::_ChatSSEParser, raw_line::AbstractString)
    line = endswith(raw_line, '\r') ? raw_line[1:(end - 1)] : String(raw_line)
    write(p.raw_buf, line, '\n')
    if isempty(line)
        if !isempty(p.data_lines)
            _process_chat_sse_event!(p, join(p.data_lines, "\n"))
            empty!(p.data_lines)
        end
    elseif startswith(line, "data:")
        push!(p.data_lines, strip(line[6:end]))
    end
    return nothing
end

function _finish_sse(p::_ChatSSEParser)
    if !isempty(p.data_lines)
        _process_chat_sse_event!(p, join(p.data_lines, "\n"))
        empty!(p.data_lines)
    end
    raw = String(take!(p.raw_buf))
    trimmed = strip(raw)

    # Plain JSON fallback if endpoint ignored `stream=true` and returned a regular JSON body
    if !p.saw_sse_event && startswith(trimmed, "{")
        resp = _parse_and_build_response(p.provider, trimmed, p.endpoint_label)
        if !p.emitted_delta && !isempty(resp.text)
            _invoke_on_delta(p.on_delta, resp.text)
        end
        return resp
    end

    p.saw_sse_event ||
        throw(OpenAIAPIError(p.endpoint_label, "No valid SSE events in chat/completions stream", 0, true))
    (p.saw_done || p.saw_finish_reason) ||
        throw(OpenAIAPIError(p.endpoint_label, "Chat Completions SSE stream ended before completion", 0, true))

    calls = LLMToolCall[]
    for idx in sort(collect(keys(p.tool_calls_by_idx)))
        entry = p.tool_calls_by_idx[idx]
        name = String(entry["name"])
        isempty(name) && continue
        cid = isempty(String(entry["id"])) ? "call_$(length(calls) + 1)" : String(entry["id"])
        args_str = String(entry["arguments"])
        if !isempty(strip(args_str))
            try
                JSON3.read(args_str)
            catch _
                throw(
                    OpenAIAPIError(
                        p.endpoint_label,
                        "Chat Completions SSE stream ended with incomplete tool call arguments",
                        0,
                        true,
                    ),
                )
            end
        end
        push!(calls, LLMToolCall(cid, name, _parse_tool_arguments(args_str)))
    end

    text = String(take!(p.text_buf))
    raw_out = Dict{String,Any}("id" => p.response_id, "streamed" => true)
    return LLMResponse(text, p.usage, raw_out, calls, p.response_id)
end

# ─── 3. Gemini streamGenerateContent?alt=sse ─────────────────────────

mutable struct _GeminiSSEParser
    provider::GeminiProvider
    endpoint_label::String
    on_delta::Union{Nothing,Function}
    raw_buf::IOBuffer
    data_lines::Vector{String}
    response_id::Union{Nothing,String}
    text_buf::IOBuffer
    accumulated_parts::Vector{Any}
    tool_calls::Vector{LLMToolCall}
    usage::Union{Nothing,LLMUsage}
    saw_sse_event::Bool
    saw_done::Bool
    saw_finish_reason::Bool
    emitted_delta::Bool
end

function _GeminiSSEParser(
    provider::GeminiProvider,
    endpoint_label::String;
    on_delta::Union{Nothing,Function} = nothing,
)
    return _GeminiSSEParser(
        provider,
        endpoint_label,
        on_delta,
        IOBuffer(),
        String[],
        nothing,
        IOBuffer(),
        Any[],
        LLMToolCall[],
        nothing,
        false,
        false,
        false,
        false,
    )
end

function _process_gemini_sse_event!(p::_GeminiSSEParser, raw_data::String)
    isempty(raw_data) && return nothing
    if raw_data == "[DONE]"
        p.saw_done = true
        return nothing
    end
    parsed = try
        JSON3.read(raw_data)
    catch _
        return nothing
    end
    parsed isa AbstractDict || return nothing
    p.saw_sse_event = true

    if haskey(parsed, :error) && parsed[:error] !== nothing
        msg = _extract_error_description(raw_data, "Gemini stream error")
        throw(OpenAIAPIError(p.endpoint_label, msg, 0, false))
    end
    if haskey(parsed, :responseId) && parsed[:responseId] !== nothing
        p.response_id = string(parsed[:responseId])
    elseif haskey(parsed, :id) && parsed[:id] !== nothing
        p.response_id = string(parsed[:id])
    end
    if haskey(parsed, :usageMetadata)
        u = _extract_gemini_usage(parsed)
        u !== nothing && (p.usage = u)
    end

    haskey(parsed, :candidates) || return nothing
    candidates = parsed[:candidates]
    candidates isa AbstractVector || return nothing
    for candidate in candidates
        if haskey(candidate, :finishReason) && candidate[:finishReason] !== nothing &&
           !isempty(strip(string(candidate[:finishReason])))
            p.saw_finish_reason = true
        end
        haskey(candidate, :content) || continue
        content = candidate[:content]
        haskey(content, :parts) || continue
        for part in content[:parts]
            plain_part = _to_plain(part)
            push!(p.accumulated_parts, plain_part)
            if haskey(part, :text) && part[:text] isa AbstractString
                is_thought = haskey(part, :thought) && part[:thought] == true
                if !is_thought
                    chunk = String(part[:text])
                    if !isempty(chunk)
                        write(p.text_buf, chunk)
                        p.emitted_delta = true
                        _invoke_on_delta(p.on_delta, chunk)
                    end
                end
            elseif haskey(part, :functionCall)
                fc = part[:functionCall]
                name = haskey(fc, :name) ? String(fc[:name]) : ""
                isempty(name) && continue
                call_id =
                    haskey(fc, :id) ? String(fc[:id]) :
                    (haskey(fc, :callId) ? String(fc[:callId]) : "call_" * string(length(p.tool_calls) + 1))
                args = haskey(fc, :args) ? _parse_tool_arguments(fc[:args]) : Dict{String,Any}()
                push!(p.tool_calls, LLMToolCall(call_id, name, args))
            end
        end
    end
    return nothing
end

function _feed_sse_line!(p::_GeminiSSEParser, raw_line::AbstractString)
    line = endswith(raw_line, '\r') ? raw_line[1:(end - 1)] : String(raw_line)
    write(p.raw_buf, line, '\n')
    if isempty(line)
        if !isempty(p.data_lines)
            _process_gemini_sse_event!(p, join(p.data_lines, "\n"))
            empty!(p.data_lines)
        end
    elseif startswith(line, "data:")
        push!(p.data_lines, strip(line[6:end]))
    end
    return nothing
end

function _finish_sse(p::_GeminiSSEParser)
    if !isempty(p.data_lines)
        _process_gemini_sse_event!(p, join(p.data_lines, "\n"))
        empty!(p.data_lines)
    end
    raw = String(take!(p.raw_buf))
    trimmed = strip(raw)

    if !p.saw_sse_event && startswith(trimmed, "{")
        resp = _parse_and_build_response(p.provider, trimmed, p.endpoint_label)
        if !p.emitted_delta && !isempty(resp.text)
            _invoke_on_delta(p.on_delta, resp.text)
        end
        return resp
    end

    p.saw_sse_event || throw(OpenAIAPIError(p.endpoint_label, "No valid SSE events in Gemini stream", 0, true))
    (p.saw_done || p.saw_finish_reason) ||
        throw(OpenAIAPIError(p.endpoint_label, "Gemini SSE stream ended before completion", 0, true))

    raw_doc = Dict{String,Any}(
        "candidates" =>
            Any[Dict{String,Any}("content" => Dict{String,Any}("role" => "model", "parts" => p.accumulated_parts))],
    )
    p.response_id === nothing || (raw_doc["responseId"] = p.response_id)
    # Re-read through JSON3 so Gemini raw functionCall continuation helpers work identically
    parsed_raw = JSON3.read(JSON3.write(raw_doc))
    return LLMResponse(String(take!(p.text_buf)), p.usage, parsed_raw, p.tool_calls, p.response_id)
end

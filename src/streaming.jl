module Streaming

using ..ChannelInterface:
    AbstractChannel, channel_name, send_direct, edit_direct, supports_editing, extract_message_id

export LiveTurnStream,
    format_tool_args_summary,
    render_stream_preview,
    on_tool_start!,
    on_tool_done!,
    on_text_delta!,
    flush_stream!,
    stream_message_id

const _MAX_VISIBLE_TOOL_STEPS = 5

"""
    format_tool_args_summary(arguments::AbstractDict; max_chars=80) -> String

Extract a concise, UTF-8-safe human-readable summary of tool arguments for live
tool-progress indicators.
"""
function format_tool_args_summary(arguments::AbstractDict; max_chars::Int = 80)
    raw = if haskey(arguments, "task")
        string(arguments["task"])
    elseif haskey(arguments, "command")
        string(arguments["command"])
    elseif haskey(arguments, "query")
        string(arguments["query"])
    elseif haskey(arguments, "url")
        string(arguments["url"])
    elseif haskey(arguments, "path")
        string(arguments["path"])
    elseif haskey(arguments, "chat_id")
        "chat $(string(arguments["chat_id"]))"
    else
        ""
    end
    cleaned = strip(replace(raw, r"\s+" => " "))
    isempty(cleaned) && return ""
    if length(cleaned) > max_chars
        return String(first(cleaned, max(1, max_chars - 1))) * "…"
    end
    return String(cleaned)
end

function _format_duration_compact(duration_ms::Int)
    if duration_ms < 1000
        return "$(max(0, duration_ms))ms"
    end
    return "$(round(duration_ms / 1000.0; digits = 1))s"
end

function _default_max_preview_chars(ch::AbstractChannel)
    cname = try
        channel_name(ch)
    catch _
        :unknown
    end
    return cname === :discord ? 1850 : 3800
end

"""
    LiveTurnStream(channel, chat_id; min_edit_interval_s=0.7, max_preview_chars, cursor="▌", show_tool_progress=true)

Per-turn controller that renders live tool-execution steps and streamed LLM text
deltas into a single chat message edited in place (`edit_direct`), rate-limited
by `min_edit_interval_s`. Once the turn completes, callers retrieve
[`stream_message_id`](@ref) so the final formatted `OutboundMessage` edits that
same message cleanly without duplicating output.
"""
mutable struct LiveTurnStream
    channel::AbstractChannel
    chat_id::String
    message_id::Union{Nothing,String}
    tool_steps::Vector{NamedTuple{(:name, :summary, :status, :duration_ms),Tuple{String,String,Symbol,Int}}}
    text_buf::IOBuffer
    last_edit_time::Float64
    consecutive_failures::Int
    last_rendered::String
    min_edit_interval_s::Float64
    max_preview_chars::Int
    cursor::String
    show_tool_progress::Bool
    lock::ReentrantLock
end

function LiveTurnStream(
    channel::AbstractChannel,
    chat_id::AbstractString;
    min_edit_interval_s::Real = 0.7,
    max_preview_chars::Int = _default_max_preview_chars(channel),
    cursor::AbstractString = "▌",
    show_tool_progress::Bool = true,
)
    min_edit_interval_s < 0 && throw(ArgumentError("min_edit_interval_s must be >= 0"))
    max_preview_chars <= 0 && throw(ArgumentError("max_preview_chars must be > 0"))
    return LiveTurnStream(
        channel,
        String(chat_id),
        nothing,
        NamedTuple{(:name, :summary, :status, :duration_ms),Tuple{String,String,Symbol,Int}}[],
        IOBuffer(),
        0.0,
        0,
        "",
        Float64(min_edit_interval_s),
        max_preview_chars,
        String(cursor),
        show_tool_progress,
        ReentrantLock(),
    )
end

function _truncate_utf8_chars(text::AbstractString, max_chars::Int)
    s = String(text)
    length(s) <= max_chars && return s
    keep = max(1, max_chars - 1)
    return String(first(s, keep)) * "…"
end

function _render_preview_unlocked(stream::LiveTurnStream)
    parts = String[]

    if stream.show_tool_progress && !isempty(stream.tool_steps)
        steps = stream.tool_steps
        visible = length(steps) > _MAX_VISIBLE_TOOL_STEPS ? steps[(end - _MAX_VISIBLE_TOOL_STEPS + 1):end] : steps
        lines = String[]
        if length(steps) > _MAX_VISIBLE_TOOL_STEPS
            omitted = length(steps) - _MAX_VISIBLE_TOOL_STEPS
            push!(lines, "… ($(omitted) earlier step$(omitted == 1 ? "" : "s"))")
        end
        for step in visible
            if step.status === :running
                if isempty(step.summary)
                    push!(lines, "⏳ Running $(step.name)…")
                else
                    push!(lines, "⏳ Running $(step.name): $(step.summary)")
                end
            elseif step.status === :ok
                push!(lines, "✓ $(step.name) ($(_format_duration_compact(step.duration_ms)))")
            else
                push!(lines, "✗ $(step.name) ($(_format_duration_compact(step.duration_ms)))")
            end
        end
        push!(parts, join(lines, "\n"))
    end

    text = String(copy(stream.text_buf.data[1:stream.text_buf.size]))
    if !isempty(text)
        body = isempty(stream.cursor) ? text : (text * stream.cursor)
        push!(parts, body)
    end

    isempty(parts) && return ""
    rendered = join(parts, "\n\n")
    return _truncate_utf8_chars(rendered, stream.max_preview_chars)
end

"""
    render_stream_preview(stream::LiveTurnStream) -> String

Render the current live preview text (tool-progress header + streamed text + cursor).
"""
function render_stream_preview(stream::LiveTurnStream)
    return lock(stream.lock) do
        _render_preview_unlocked(stream)
    end
end

"""
    stream_message_id(stream::LiveTurnStream) -> Union{Nothing,String}

Return the platform message ID of the live preview message, or `nothing` if no
live message was sent during this turn.
"""
function stream_message_id(stream::LiveTurnStream)
    return lock(stream.lock) do
        stream.message_id
    end
end

function _effective_edit_interval(stream::LiveTurnStream)
    stream.consecutive_failures <= 0 && return stream.min_edit_interval_s
    base = max(stream.min_edit_interval_s, 0.5)
    factor = min(8, 1 << (stream.consecutive_failures - 1))
    return base * factor
end

function _flush_unlocked!(stream::LiveTurnStream; force::Bool = false, now_s::Float64 = time())
    supports_editing(stream.channel) || return nothing
    rendered = _render_preview_unlocked(stream)
    isempty(rendered) && return nothing
    rendered == stream.last_rendered && return nothing

    if stream.last_edit_time > 0.0
        if stream.consecutive_failures > 0
            (now_s - stream.last_edit_time) < _effective_edit_interval(stream) && return nothing
        elseif !force
            (now_s - stream.last_edit_time) < stream.min_edit_interval_s && return nothing
        end
    end

    if stream.message_id === nothing
        res = try
            send_direct(stream.channel, stream.chat_id, rendered; parse_mode = nothing)
        catch e
            stream.last_edit_time = now_s
            stream.consecutive_failures += 1
            @debug "Live stream initial send failed" chat_id=stream.chat_id failures=stream.consecutive_failures exception=e
            return nothing
        end
        mid = extract_message_id(stream.channel, res)
        stream.message_id = mid
        stream.last_rendered = rendered
        stream.last_edit_time = now_s
        stream.consecutive_failures = 0
    else
        try
            edit_direct(stream.channel, stream.chat_id, stream.message_id, rendered; parse_mode = nothing)
            stream.last_rendered = rendered
            stream.last_edit_time = now_s
            stream.consecutive_failures = 0
        catch e
            stream.last_edit_time = now_s
            stream.consecutive_failures += 1
            @debug "Live stream edit failed" chat_id=stream.chat_id message_id=stream.message_id failures=stream.consecutive_failures exception=e
        end
    end
    return nothing
end

"""
    flush_stream!(stream::LiveTurnStream; force=false)

Push the latest preview state to the channel if changed (and throttle allows, or `force=true`).
"""
function flush_stream!(stream::LiveTurnStream; force::Bool = false)
    lock(stream.lock) do
        _flush_unlocked!(stream; force = force)
    end
    return nothing
end

"""
    on_tool_start!(stream::LiveTurnStream, tool_name, arguments)

Record a running tool call and immediately update the live preview message.
Clears any pre-tool text buffer so the post-tool final response streams cleanly.
"""
function on_tool_start!(stream::LiveTurnStream, tool_name::AbstractString, arguments::AbstractDict)
    summary = format_tool_args_summary(arguments)
    if !supports_editing(stream.channel)
        stream.show_tool_progress || return nothing
        fallback = isempty(summary) ? "⏳ Running $(tool_name)…" : "⏳ Running $(tool_name): $(summary)"
        try
            send_direct(stream.channel, stream.chat_id, fallback; parse_mode = nothing)
        catch e
            @debug "Fallback tool progress send failed" chat_id=stream.chat_id exception=e
        end
        return nothing
    end

    lock(stream.lock) do
        # Clear any pre-tool preamble so post-tool streamed output reflects the final answer
        truncate(stream.text_buf, 0)
        if stream.show_tool_progress
            push!(
                stream.tool_steps,
                (name = String(tool_name), summary = summary, status = :running, duration_ms = 0),
            )
            _flush_unlocked!(stream; force = true)
        end
    end
    return nothing
end

"""
    on_tool_done!(stream::LiveTurnStream, tool_name, ok::Bool, duration_ms::Integer)

Mark the most recent running invocation of `tool_name` as completed (`:ok` or `:error`)
and update the live preview message.
"""
function on_tool_done!(stream::LiveTurnStream, tool_name::AbstractString, ok::Bool, duration_ms::Integer)
    (stream.show_tool_progress && supports_editing(stream.channel)) || return nothing
    lock(stream.lock) do
        tname = String(tool_name)
        for idx in length(stream.tool_steps):-1:1
            step = stream.tool_steps[idx]
            if step.name == tname && step.status === :running
                stream.tool_steps[idx] = (
                    name = step.name,
                    summary = step.summary,
                    status = ok ? :ok : :error,
                    duration_ms = Int(duration_ms),
                )
                break
            end
        end
        _flush_unlocked!(stream; force = true)
    end
    return nothing
end

"""
    on_text_delta!(stream::LiveTurnStream, delta::AbstractString)

Append an incremental LLM text chunk and flush the live preview according to the
configured edit throttle.
"""
function on_text_delta!(stream::LiveTurnStream, delta::AbstractString)
    isempty(delta) && return nothing
    supports_editing(stream.channel) || return nothing
    lock(stream.lock) do
        write(stream.text_buf, delta)
        now_s = time()
        should_send_initial =
            stream.message_id === nothing &&
            (
                stream.text_buf.size >= 16 || occursin('\n', delta) ||
                (now_s - stream.last_edit_time) >= stream.min_edit_interval_s
            )
        if should_send_initial
            _flush_unlocked!(stream; force = true, now_s = now_s)
        elseif stream.message_id !== nothing
            _flush_unlocked!(stream; force = false, now_s = now_s)
        end
    end
    return nothing
end

end

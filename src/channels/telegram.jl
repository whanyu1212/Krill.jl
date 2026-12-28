module Telegram

using HTTP
using JSON3
using Dates
using UUIDs
using ...Types: InboundMessage, OutboundMessage, TextPart, BinaryPart, ContentPart, message_text
using ...MessageHub: MessageHubState
using ...Dedup: BoundedDedup
using ...ChannelInterface: AbstractChannel, make_inbound_handler
import ...ChannelInterface:
    channel_name, make_sender, normalize,
    start_channel!, stop_channel!, send_typing, send_direct,
    edit_direct, supports_editing, extract_message_id,
    hydrate_media, send_media_direct, is_allowed

export TelegramClient,
    TelegramAPIError,
    TelegramChannel,
    TelegramWebhookChannel,
    get_updates,
    get_file,
    download_file,
    send_message,
    edit_message,
    send_photo,
    send_document,
    send_voice,
    send_audio,
    send_chat_action,
    set_webhook,
    delete_webhook,
    run_polling,
    normalize_update,
    make_telegram_sender

"""
    TelegramClient(token; base_url=nothing, request=HTTP.request)

HTTP client for the Telegram Bot API.
`request` is injectable for testing (any function with the same signature as `HTTP.request`).
"""
struct TelegramClient
    token::String
    base_url::String
    request::Function
end

function TelegramClient(
    token::AbstractString;
    base_url::Union{Nothing,AbstractString} = nothing,
    request::Function = HTTP.request,
)
    resolved_base_url = isnothing(base_url) ? "https://api.telegram.org/bot$(token)" : String(base_url)
    return TelegramClient(String(token), resolved_base_url, request)
end

"""
    TelegramAPIError <: Exception

Raised when a Telegram Bot API call fails at either the HTTP or API level.
"""
struct TelegramAPIError <: Exception
    method::String
    description::String
    code::Int
end

function Base.showerror(io::IO, err::TelegramAPIError)
    print(io, "Telegram API error in ", err.method, " (", err.code, "): ", err.description)
end

function _api_call(client::TelegramClient, method::AbstractString; payload::Dict{String,Any} = Dict{String,Any}())
    url = "$(client.base_url)/$(method)"
    headers = ["Content-Type" => "application/json"]
    response = try
        client.request("POST", url, headers, JSON3.write(payload))
    catch e
        if e isa HTTP.Exceptions.StatusError && e.response isa HTTP.Response
            e.response
        else
            rethrow()
        end
    end

    if response.status < 200 || response.status >= 300
        description = "HTTP status $(response.status)"
        code = Int(response.status)
        try
            body_str = String(response.body)
            if !isempty(body_str)
                err_parsed = JSON3.read(body_str)
                if err_parsed isa AbstractDict
                    if haskey(err_parsed, :description) && err_parsed[:description] !== nothing
                        description = string(err_parsed[:description])
                    end
                    if haskey(err_parsed, :error_code)
                        ec = err_parsed[:error_code]
                        ec isa Integer && (code = Int(ec))
                    end
                end
            end
        catch _
        end
        throw(TelegramAPIError(String(method), description, code))
    end

    parsed = JSON3.read(String(response.body))
    parsed isa AbstractDict ||
        throw(TelegramAPIError(String(method), "Invalid Telegram API response", Int(response.status)))
    ok = haskey(parsed, :ok) && parsed[:ok] === true
    if !ok
        raw_desc = haskey(parsed, :description) ? parsed[:description] : nothing
        description = raw_desc === nothing ? "Unknown Telegram API failure" : string(raw_desc)
        raw_code = haskey(parsed, :error_code) ? parsed[:error_code] : nothing
        code = raw_code isa Integer ? Int(raw_code) : Int(response.status)
        throw(TelegramAPIError(String(method), description, code))
    end

    return parsed[:result]
end

"""
    get_updates(client; offset=0, timeout=30, limit=nothing, allowed_updates=nothing)

Long-poll for new updates from the Telegram Bot API.
Returns the raw array of update objects.
"""
function get_updates(
    client::TelegramClient;
    offset::Integer = 0,
    timeout::Integer = 30,
    limit::Union{Nothing,Integer} = nothing,
    allowed_updates::Union{Nothing,Vector{String}} = nothing,
)
    payload = Dict{String,Any}(
        "offset" => Int(offset),
        "timeout" => Int(timeout),
    )
    if !isnothing(limit)
        payload["limit"] = Int(limit)
    end
    if !isnothing(allowed_updates)
        payload["allowed_updates"] = allowed_updates
    end

    return _api_call(client, "getUpdates"; payload = payload)
end

"""
    send_message(client, chat_id, text; parse_mode="HTML", disable_web_page_preview=false)

Send a text message to `chat_id`. Returns the sent message object from Telegram.
"""
function send_message(
    client::TelegramClient,
    chat_id,
    text::AbstractString;
    parse_mode::Union{Nothing,AbstractString} = "HTML",
    disable_web_page_preview::Bool = false,
)
    payload = Dict{String,Any}(
        "chat_id" => chat_id,
        "text" => String(text),
        "disable_web_page_preview" => disable_web_page_preview,
    )

    if !isnothing(parse_mode)
        payload["parse_mode"] = String(parse_mode)
    end

    return _api_call(client, "sendMessage"; payload = payload)
end

"""
    edit_message(client, chat_id, message_id, text; parse_mode="HTML", disable_web_page_preview=false)

Edit an existing text message in `chat_id` via Telegram's `editMessageText` API.
Returns the updated message object, or `nothing` if Telegram reports that the message
content is unchanged (`"message is not modified"`).
"""
function edit_message(
    client::TelegramClient,
    chat_id,
    message_id,
    text::AbstractString;
    parse_mode::Union{Nothing,AbstractString} = "HTML",
    disable_web_page_preview::Bool = false,
)
    payload = Dict{String,Any}(
        "chat_id" => chat_id,
        "message_id" => message_id isa Integer ? Int(message_id) : parse(Int, strip(string(message_id))),
        "text" => String(text),
        "disable_web_page_preview" => disable_web_page_preview,
    )
    if !isnothing(parse_mode)
        payload["parse_mode"] = String(parse_mode)
    end
    try
        return _api_call(client, "editMessageText"; payload = payload)
    catch err
        if err isa TelegramAPIError && err.code == 400 &&
           occursin("message is not modified", lowercase(err.description))
            return nothing
        end
        rethrow()
    end
end

"""
    send_chat_action(client, chat_id, action="typing")

Send a chat action (for example `"typing"`) to indicate bot activity.
Returns the API result.
"""
function send_chat_action(
    client::TelegramClient,
    chat_id,
    action::AbstractString = "typing",
)
    payload = Dict{String,Any}(
        "chat_id" => chat_id,
        "action" => String(action),
    )
    return _api_call(client, "sendChatAction"; payload = payload)
end

function _sanitize_multipart_filename(name::AbstractString)
    cleaned = replace(String(name), r"[\"\r\n]" => "_")
    return isempty(strip(cleaned)) ? "attachment.bin" : cleaned
end

function _build_multipart_body(
    fields::Vector{Pair{String,String}},
    file_field::AbstractString,
    filename::AbstractString,
    media_type::AbstractString,
    bytes::Vector{UInt8},
)
    boundary = "----KrillBoundary" * replace(string(uuid4()), "-" => "")
    buf = IOBuffer()
    for (k, v) in fields
        write(buf, "--", boundary, "\r\n")
        write(buf, "Content-Disposition: form-data; name=\"", k, "\"\r\n\r\n")
        write(buf, v, "\r\n")
    end
    safe_name = _sanitize_multipart_filename(filename)
    write(buf, "--", boundary, "\r\n")
    write(
        buf,
        "Content-Disposition: form-data; name=\"",
        String(file_field),
        "\"; filename=\"",
        safe_name,
        "\"\r\n",
    )
    write(buf, "Content-Type: ", String(media_type), "\r\n\r\n")
    write(buf, bytes)
    write(buf, "\r\n--", boundary, "--\r\n")
    return "multipart/form-data; boundary=$(boundary)", take!(buf)
end

function _api_call_multipart(
    client::TelegramClient,
    method::AbstractString,
    fields::Vector{Pair{String,String}},
    file_field::AbstractString,
    filename::AbstractString,
    media_type::AbstractString,
    bytes::Vector{UInt8},
)
    url = "$(client.base_url)/$(method)"
    content_type, body = _build_multipart_body(fields, file_field, filename, media_type, bytes)
    headers = ["Content-Type" => content_type]
    response = try
        client.request("POST", url, headers, body)
    catch e
        if e isa HTTP.Exceptions.StatusError && e.response isa HTTP.Response
            e.response
        else
            rethrow()
        end
    end

    if response.status < 200 || response.status >= 300
        description = "HTTP status $(response.status)"
        code = Int(response.status)
        try
            body_str = String(response.body)
            if !isempty(body_str)
                err_parsed = JSON3.read(body_str)
                if err_parsed isa AbstractDict
                    if haskey(err_parsed, :description) && err_parsed[:description] !== nothing
                        description = string(err_parsed[:description])
                    end
                    if haskey(err_parsed, :error_code)
                        ec = err_parsed[:error_code]
                        ec isa Integer && (code = Int(ec))
                    end
                end
            end
        catch _
        end
        throw(TelegramAPIError(String(method), description, code))
    end

    parsed = JSON3.read(String(response.body))
    parsed isa AbstractDict ||
        throw(TelegramAPIError(String(method), "Invalid Telegram API response", Int(response.status)))
    ok = haskey(parsed, :ok) && parsed[:ok] === true
    if !ok
        raw_desc = haskey(parsed, :description) ? parsed[:description] : nothing
        description = raw_desc === nothing ? "Unknown Telegram API failure" : string(raw_desc)
        raw_code = haskey(parsed, :error_code) ? parsed[:error_code] : nothing
        code = raw_code isa Integer ? Int(raw_code) : Int(response.status)
        throw(TelegramAPIError(String(method), description, code))
    end
    return parsed[:result]
end

"""
    get_file(client, file_id) -> Any

Fetch Telegram file metadata (`file_id`, `file_size`, `file_path`) via `getFile`.
"""
function get_file(client::TelegramClient, file_id::AbstractString)
    return _api_call(client, "getFile"; payload = Dict{String,Any}("file_id" => String(file_id)))
end

function _telegram_file_download_url(client::TelegramClient, file_path::AbstractString)
    clean_path = lstrip(String(file_path), '/')
    base = rstrip(client.base_url, '/')
    idx = findlast("/bot", base)
    if idx !== nothing
        prefix = base[1:(first(idx) - 1)]
        rest = base[first(idx):end]
        return "$(prefix)/file$(rest)/$(clean_path)"
    end
    return "$(base)/file/$(clean_path)"
end

"""
    download_file(client, file_id; max_bytes=20_971_520) -> Vector{UInt8}

Resolve `file_id` via [`get_file`](@ref) and download the raw bytes from Telegram's
file endpoint. Throws `ArgumentError` if the file exceeds `max_bytes`.
"""
function download_file(
    client::TelegramClient,
    file_id::AbstractString;
    max_bytes::Int = 20 * 1024 * 1024,
)
    max_bytes > 0 || throw(ArgumentError("max_bytes must be > 0"))
    info = get_file(client, file_id)
    info isa AbstractDict || throw(TelegramAPIError("getFile", "Invalid Telegram getFile response", 0))
    if haskey(info, :file_size)
        raw_fsize = info[:file_size]
        if raw_fsize isa Integer
            fsize = Int(raw_fsize)
            if fsize > max_bytes
                throw(ArgumentError("Telegram file $(file_id) size $(fsize) exceeds max_bytes=$(max_bytes)"))
            end
        end
    end
    raw_path = haskey(info, :file_path) ? info[:file_path] : nothing
    raw_path isa AbstractString ||
        throw(TelegramAPIError("getFile", "Telegram getFile response missing file_path", 0))
    file_url = _telegram_file_download_url(client, String(raw_path))
    response = try
        client.request("GET", file_url, Pair{String,String}[], UInt8[])
    catch e
        if e isa HTTP.Exceptions.StatusError && e.response isa HTTP.Response
            e.response
        else
            rethrow()
        end
    end
    if response.status < 200 || response.status >= 300
        throw(TelegramAPIError("downloadFile", "HTTP status $(response.status)", Int(response.status)))
    end
    bytes = Vector{UInt8}(response.body)
    if length(bytes) > max_bytes
        throw(
            ArgumentError(
                "Downloaded Telegram file $(file_id) ($(length(bytes)) bytes) exceeds max_bytes=$(max_bytes)",
            ),
        )
    end
    return bytes
end

function _send_telegram_media(
    client::TelegramClient,
    method::AbstractString,
    field_name::AbstractString,
    chat_id,
    media::Union{AbstractString,Vector{UInt8}};
    filename::AbstractString = "attachment.bin",
    media_type::AbstractString = "application/octet-stream",
    caption::Union{Nothing,AbstractString} = nothing,
    parse_mode::Union{Nothing,AbstractString} = "HTML",
)
    if media isa Vector{UInt8}
        fields = Pair{String,String}["chat_id" => string(chat_id)]
        if caption !== nothing && !isempty(caption)
            push!(fields, "caption" => String(caption))
            parse_mode === nothing || push!(fields, "parse_mode" => String(parse_mode))
        end
        return _api_call_multipart(client, method, fields, field_name, filename, media_type, media)
    end
    payload = Dict{String,Any}(
        "chat_id" => chat_id,
        String(field_name) => String(media),
    )
    if caption !== nothing && !isempty(caption)
        payload["caption"] = String(caption)
        parse_mode === nothing || (payload["parse_mode"] = String(parse_mode))
    end
    return _api_call(client, method; payload = payload)
end

"""
    send_photo(client, chat_id, photo; filename="photo.jpg", media_type="image/jpeg", caption=nothing, parse_mode="HTML")

Send a photo (raw `Vector{UInt8}` via multipart upload, or URL / `file_id` string) via `sendPhoto`.
"""
function send_photo(
    client::TelegramClient,
    chat_id,
    photo::Union{AbstractString,Vector{UInt8}};
    filename::AbstractString = "photo.jpg",
    media_type::AbstractString = "image/jpeg",
    caption::Union{Nothing,AbstractString} = nothing,
    parse_mode::Union{Nothing,AbstractString} = "HTML",
)
    return _send_telegram_media(
        client, "sendPhoto", "photo", chat_id, photo;
        filename = filename, media_type = media_type, caption = caption, parse_mode = parse_mode,
    )
end

"""
    send_document(client, chat_id, document; filename="document.bin", media_type="application/octet-stream", caption=nothing, parse_mode="HTML")

Send a document/file via `sendDocument`.
"""
function send_document(
    client::TelegramClient,
    chat_id,
    document::Union{AbstractString,Vector{UInt8}};
    filename::AbstractString = "document.bin",
    media_type::AbstractString = "application/octet-stream",
    caption::Union{Nothing,AbstractString} = nothing,
    parse_mode::Union{Nothing,AbstractString} = "HTML",
)
    return _send_telegram_media(
        client, "sendDocument", "document", chat_id, document;
        filename = filename, media_type = media_type, caption = caption, parse_mode = parse_mode,
    )
end

"""
    send_voice(client, chat_id, voice; filename="voice.ogg", media_type="audio/ogg", caption=nothing, parse_mode="HTML")

Send a voice message via `sendVoice`.
"""
function send_voice(
    client::TelegramClient,
    chat_id,
    voice::Union{AbstractString,Vector{UInt8}};
    filename::AbstractString = "voice.ogg",
    media_type::AbstractString = "audio/ogg",
    caption::Union{Nothing,AbstractString} = nothing,
    parse_mode::Union{Nothing,AbstractString} = "HTML",
)
    return _send_telegram_media(
        client, "sendVoice", "voice", chat_id, voice;
        filename = filename, media_type = media_type, caption = caption, parse_mode = parse_mode,
    )
end

"""
    send_audio(client, chat_id, audio; filename="audio.mp3", media_type="audio/mpeg", caption=nothing, parse_mode="HTML")

Send an audio file via `sendAudio`.
"""
function send_audio(
    client::TelegramClient,
    chat_id,
    audio::Union{AbstractString,Vector{UInt8}};
    filename::AbstractString = "audio.mp3",
    media_type::AbstractString = "audio/mpeg",
    caption::Union{Nothing,AbstractString} = nothing,
    parse_mode::Union{Nothing,AbstractString} = "HTML",
)
    return _send_telegram_media(
        client, "sendAudio", "audio", chat_id, audio;
        filename = filename, media_type = media_type, caption = caption, parse_mode = parse_mode,
    )
end

function _send_telegram_binary_part(
    client::TelegramClient,
    chat_id,
    part::BinaryPart;
    caption::Union{Nothing,AbstractString} = nothing,
    parse_mode::Union{Nothing,AbstractString} = "HTML",
)
    media = part.bytes !== nothing ? part.bytes : part.url
    media === nothing && throw(ArgumentError("BinaryPart must have either bytes or url to send"))
    mime = lowercase(strip(part.media_type))
    if startswith(mime, "image/") && mime != "image/svg+xml" && mime != "image/webp"
        fname = something(part.filename, "image.png")
        return send_photo(
            client,
            chat_id,
            media;
            filename = fname,
            media_type = part.media_type,
            caption = caption,
            parse_mode = parse_mode,
        )
    elseif mime == "audio/ogg" || mime == "audio/opus"
        fname = something(part.filename, "voice.ogg")
        return send_voice(
            client,
            chat_id,
            media;
            filename = fname,
            media_type = part.media_type,
            caption = caption,
            parse_mode = parse_mode,
        )
    elseif startswith(mime, "audio/")
        fname = something(part.filename, "audio.mp3")
        return send_audio(
            client,
            chat_id,
            media;
            filename = fname,
            media_type = part.media_type,
            caption = caption,
            parse_mode = parse_mode,
        )
    else
        fname = something(part.filename, "attachment.bin")
        return send_document(
            client,
            chat_id,
            media;
            filename = fname,
            media_type = part.media_type,
            caption = caption,
            parse_mode = parse_mode,
        )
    end
end

"""
    set_webhook(client, url; secret_token=nothing, max_connections=nothing, allowed_updates=nothing, drop_pending_updates=false)

Register a webhook URL with Telegram. The bot will receive updates via HTTPS POST
to this URL instead of via `getUpdates` long-polling.

`secret_token` (optional) is sent in the `X-Telegram-Bot-Api-Secret-Token` header
of each webhook request so you can verify authenticity.
"""
function set_webhook(
    client::TelegramClient,
    url::AbstractString;
    secret_token::Union{Nothing,AbstractString} = nothing,
    max_connections::Union{Nothing,Integer} = nothing,
    allowed_updates::Union{Nothing,Vector{String}} = nothing,
    drop_pending_updates::Bool = false,
)
    payload = Dict{String,Any}("url" => String(url))
    secret_token === nothing || (payload["secret_token"] = String(secret_token))
    max_connections === nothing || (payload["max_connections"] = Int(max_connections))
    allowed_updates === nothing || (payload["allowed_updates"] = allowed_updates)
    drop_pending_updates && (payload["drop_pending_updates"] = true)
    return _api_call(client, "setWebhook"; payload = payload)
end

"""
    delete_webhook(client; drop_pending_updates=false)

Remove the current webhook. After this, you can switch back to `getUpdates` polling.
"""
function delete_webhook(client::TelegramClient; drop_pending_updates::Bool = false)
    payload = Dict{String,Any}()
    drop_pending_updates && (payload["drop_pending_updates"] = true)
    return _api_call(client, "deleteWebhook"; payload = payload)
end

function _escape_html(text::AbstractString)
    out = replace(String(text), "&" => "&amp;")
    out = replace(out, "<" => "&lt;")
    out = replace(out, ">" => "&gt;")
    return out
end

function _escape_html_attr(text::AbstractString)
    out = _escape_html(text)
    out = replace(out, "\"" => "&quot;")
    return out
end

function _replace_markdown_code_blocks(text::AbstractString)
    blocks = String[]
    replaced = replace(
        String(text),
        r"(?ms)```([^\n`]*)\n?(.*?)```" =>
            raw_match -> begin
                match_obj = match(r"(?ms)^```([^\n`]*)\n?(.*?)```$", String(raw_match))
                match_obj === nothing && return String(raw_match)

                lang = strip(String(match_obj.captures[1]))
                code = _escape_html(String(match_obj.captures[2]))
                rendered = if isempty(lang)
                    "<pre><code>$(code)</code></pre>"
                else
                    "<pre><code class=\"language-$(_escape_html_attr(lang))\">$(code)</code></pre>"
                end
                push!(blocks, rendered)
                return "\0KRILLCODEBLOCK$(length(blocks))\0"
            end,
    )
    return replaced, blocks
end

function _replace_markdown_inline_code(text::AbstractString)
    snippets = String[]
    replaced = replace(
        String(text),
        r"`([^`\n]+)`" => raw_match -> begin
            match_obj = match(r"^`([^`\n]+)`$", String(raw_match))
            match_obj === nothing && return String(raw_match)

            rendered = "<code>$(_escape_html(String(match_obj.captures[1])))</code>"
            push!(snippets, rendered)
            return "\0KRILLINLINECODE$(length(snippets))\0"
        end,
    )
    return replaced, snippets
end

function _restore_placeholders(text::AbstractString, prefix::String, values::Vector{String})
    out = String(text)
    for (idx, value) in enumerate(values)
        out = replace(out, "\0$(prefix)$(idx)\0" => value)
    end
    return out
end

"""Convert a markdown table (header + separator + rows) into a monospace <pre> block."""
function _replace_markdown_tables(text::AbstractString)
    table_blocks = String[]
    # Match contiguous runs of pipe-delimited lines (header, separator, data rows)
    replaced = replace(
        String(text),
        r"(?m)((?:^[ \t]*\|.+\|[ \t]*$\n?){3,})" =>
            block -> begin
                lines = split(strip(String(block)), '\n')
                # Parse cells from each line
                parsed = Vector{Vector{String}}()
                for line in lines
                    stripped = strip(line)
                    # Skip separator rows (|---|---|)
                    occursin(r"^\|[\s:|\-]+\|$", stripped) && continue
                    cells = [strip(c) for c in split(stripped, '|')]
                    # Remove empty first/last from leading/trailing |
                    !isempty(cells) && isempty(cells[1]) && popfirst!(cells)
                    !isempty(cells) && isempty(cells[end]) && pop!(cells)
                    push!(parsed, cells)
                end
                isempty(parsed) && return String(block)

                # Strip inline markdown markers — <pre> renders as plain text anyway
                _strip_md = s -> replace(s, r"\*\*|__|\*|_|`" => "")
                parsed = [[_strip_md(cell) for cell in row] for row in parsed]

                # Calculate column widths
                ncols = maximum(length.(parsed))
                widths = zeros(Int, ncols)
                for row in parsed
                    for (i, cell) in enumerate(row)
                        i <= ncols && (widths[i] = max(widths[i], length(cell)))
                    end
                end

                # Render aligned text
                out = IOBuffer()
                for (ri, row) in enumerate(parsed)
                    for ci in 1:ncols
                        cell = ci <= length(row) ? row[ci] : ""
                        padded = rpad(cell, widths[ci])
                        ci > 1 && print(out, "  ")
                        print(out, padded)
                    end
                    ri < length(parsed) && println(out)
                end

                rendered = "<pre>$(_escape_html(String(take!(out))))</pre>"
                push!(table_blocks, rendered)
                return "\0KRILLTABLE$(length(table_blocks))\0"
            end,
    )
    return replaced, table_blocks
end

function _markdown_to_telegram_html(text::AbstractString)
    normalized = replace(String(text), "\r\n" => "\n")
    normalized = replace(normalized, '\r' => '\n')

    with_tables, table_blocks = _replace_markdown_tables(normalized)
    with_blocks, code_blocks = _replace_markdown_code_blocks(with_tables)
    with_inline, inline_codes = _replace_markdown_inline_code(with_blocks)

    escaped = _escape_html(with_inline)
    escaped = replace(escaped, r"(?m)^#{1,6}[ \t]+(.+)$" => s"<b>\1</b>")
    escaped = replace(
        escaped,
        r"\[([^\]\n]+)\]\((https?://[^\s)]+)\)" =>
            raw_match -> begin
                match_obj = match(r"^\[([^\]\n]+)\]\((https?://[^\s)]+)\)$", String(raw_match))
                match_obj === nothing && return String(raw_match)
                return "<a href=\"$(String(match_obj.captures[2]))\">$(String(match_obj.captures[1]))</a>"
            end,
    )
    escaped = replace(escaped, r"(?<!\*)\*\*([^*\n]+)\*\*(?!\*)" => s"<b>\1</b>")
    escaped = replace(escaped, r"(?<![_\w])__([^_\n]+)__(?![_\w])" => s"<b>\1</b>")
    escaped = replace(escaped, r"~~([^~\n]+)~~" => s"<s>\1</s>")
    escaped = replace(escaped, r"(?<![*\w])\*([^*\n]+)\*(?![*\w])" => s"<i>\1</i>")
    escaped = replace(escaped, r"(?<![_\w])_([^_\n]+)_(?![_\w])" => s"<i>\1</i>")

    escaped = _restore_placeholders(escaped, "KRILLINLINECODE", inline_codes)
    escaped = _restore_placeholders(escaped, "KRILLCODEBLOCK", code_blocks)
    escaped = _restore_placeholders(escaped, "KRILLTABLE", table_blocks)
    return escaped
end

function _error_code(err)
    for field in (:status, :code)
        if hasproperty(err, field)
            return try
                Int(getproperty(err, field))
            catch _
                nothing
            end
        end
    end
    return nothing
end

"""
    run_polling(client, handler; offset=0, timeout=30, poll_interval=0.1, max_updates=nothing)

Poll for Telegram updates in a loop, calling `handler(update)` for each one.
If `max_updates` is set, stops after that many updates have been processed.

Handler exceptions are logged and do not terminate the polling loop.
"""
function run_polling(
    client::TelegramClient,
    handler::Function;
    offset::Integer = 0,
    timeout::Integer = 30,
    poll_interval::Real = 0.1,
    max_updates::Union{Nothing,Integer} = nothing,
    running::Ref{Bool} = Ref(true),
)
    next_offset = Int(offset)
    processed = 0

    while running[]
        updates = try
            get_updates(client; offset = next_offset, timeout = timeout)
        catch err
            @warn "telegram polling request failed, retrying" exception=(err, catch_backtrace())
            sleep(min(5.0, Float64(poll_interval) + 1.0))
            continue
        end
        running[] || break
        updates isa AbstractVector || continue

        for update in updates
            running[] || break
            try
                handler(update)
            catch err
                @error "polling handler failed" update_id=get(update, :update_id, nothing) error=err
            end
            processed += 1

            if haskey(update, :update_id)
                next_offset = max(next_offset, Int(update[:update_id]) + 1)
            end

            if !isnothing(max_updates) && processed >= max_updates
                return processed
            end
        end

        sleep(poll_interval)
    end
    return processed
end

# ---------------------------------------------------------------------------
# Normalizer: raw Telegram update -> InboundMessage
# ---------------------------------------------------------------------------

function _extract_media_parts(msg)
    parts = ContentPart[]

    # Photos: array of PhotoSize, take largest (last)
    if haskey(msg, :photo) && !isempty(msg[:photo])
        photo = last(msg[:photo])
        file_id = String(photo[:file_id])
        push!(parts, BinaryPart("image/jpeg", "tg://file/$(file_id)", nothing, "photo.jpg"))
    end

    # Document
    if haskey(msg, :document) && msg[:document] !== nothing
        doc = msg[:document]
        mime =
            (haskey(doc, :mime_type) && doc[:mime_type] !== nothing) ? String(doc[:mime_type]) :
            "application/octet-stream"
        file_id = String(doc[:file_id])
        filename = (haskey(doc, :file_name) && doc[:file_name] !== nothing) ? String(doc[:file_name]) : "document.bin"
        push!(parts, BinaryPart(mime, "tg://file/$(file_id)", nothing, filename))
    end

    # Voice
    if haskey(msg, :voice) && msg[:voice] !== nothing
        voice = msg[:voice]
        mime = (haskey(voice, :mime_type) && voice[:mime_type] !== nothing) ? String(voice[:mime_type]) : "audio/ogg"
        file_id = String(voice[:file_id])
        push!(parts, BinaryPart(mime, "tg://file/$(file_id)", nothing, "voice.ogg"))
    end

    # Audio
    if haskey(msg, :audio) && msg[:audio] !== nothing
        audio = msg[:audio]
        mime = (haskey(audio, :mime_type) && audio[:mime_type] !== nothing) ? String(audio[:mime_type]) : "audio/mpeg"
        file_id = String(audio[:file_id])
        filename =
            (haskey(audio, :file_name) && audio[:file_name] !== nothing) ? String(audio[:file_name]) :
            "audio.mp3"
        push!(parts, BinaryPart(mime, "tg://file/$(file_id)", nothing, filename))
    end

    # Video
    if haskey(msg, :video) && msg[:video] !== nothing
        video = msg[:video]
        mime = (haskey(video, :mime_type) && video[:mime_type] !== nothing) ? String(video[:mime_type]) : "video/mp4"
        file_id = String(video[:file_id])
        filename =
            (haskey(video, :file_name) && video[:file_name] !== nothing) ? String(video[:file_name]) :
            "video.mp4"
        push!(parts, BinaryPart(mime, "tg://file/$(file_id)", nothing, filename))
    end

    # Sticker
    if haskey(msg, :sticker)
        sticker = msg[:sticker]
        file_id = String(sticker[:file_id])
        is_animated = try
            Bool(get(sticker, :is_animated, false))
        catch _
            false
        end
        mime = is_animated ? "application/x-tgsticker" : "image/webp"
        push!(parts, BinaryPart(mime, "tg://file/$(file_id)", nothing, is_animated ? "sticker.tgs" : "sticker.webp"))
    end

    return parts
end

"""
    normalize_update(update) -> Union{InboundMessage, Nothing}

Convert a raw Telegram update (dict-like object from `get_updates`) into an
[`InboundMessage`](@ref). Returns `nothing` if the update contains no
recognizable message (e.g. non-message update types).

Session key format: `telegram:<chat_id>` for private chats,
`telegram:<chat_id>:topic:<thread_id>` for topic-enabled groups.
"""
function normalize_update(update)
    # Handle callback_query (inline keyboard button press)
    if haskey(update, :callback_query)
        cq = update[:callback_query]
        haskey(cq, :from) || return nothing
        haskey(cq, :id) || return nothing
        data = haskey(cq, :data) ? String(cq[:data]) : ""
        user_id = string(cq[:from][:id])
        # Callback queries come from the message's chat
        chat_msg = haskey(cq, :message) ? cq[:message] : nothing
        chat_id = chat_msg !== nothing ? string(chat_msg[:chat][:id]) : user_id
        session_key = "telegram:$(chat_id)"

        return InboundMessage(
            channel = :telegram,
            session_key = session_key,
            user_id = user_id,
            chat_id = chat_id,
            text = data,
            raw = update,
            metadata = Dict{String,Any}(
                "type" => "callback_query",
                "callback_query_id" => String(cq[:id]),
            ),
        )
    end

    # Telegram wraps the actual message under various keys; :message is the most common
    msg = nothing
    for key in (:message, :edited_message, :channel_post, :edited_channel_post)
        if haskey(update, key)
            msg = update[key]
            break
        end
    end
    msg === nothing && return nothing

    text = haskey(msg, :text) ? String(msg[:text]) :
           haskey(msg, :caption) ? String(msg[:caption]) : ""
    chat_id = string(msg[:chat][:id])
    user_id = if haskey(msg, :from)
        string(msg[:from][:id])
    else
        chat_id  # channel posts may not have :from
    end

    session_key = if haskey(msg, :message_thread_id)
        "telegram:$(chat_id):topic:$(msg[:message_thread_id])"
    else
        "telegram:$(chat_id)"
    end

    # Build content parts: text + any media
    media_parts = _extract_media_parts(msg)
    parts = ContentPart[]
    isempty(text) || push!(parts, TextPart(text))
    append!(parts, media_parts)

    if isempty(parts)
        # No text and no media — skip
        return nothing
    end

    return InboundMessage(
        channel = :telegram,
        session_key = session_key,
        user_id = user_id,
        chat_id = chat_id,
        content_parts = parts,
        text = text,
        raw = update,
    )
end

# ---------------------------------------------------------------------------
# Sender factory: OutboundMessage -> Telegram send_message
# ---------------------------------------------------------------------------

function _split_telegram_chunks(text::AbstractString, max_chars::Int = 4096)
    s = String(text)
    length(s) <= max_chars && return String[s]
    chunks = String[]
    chars = collect(s)
    pos = 1
    n = length(chars)
    while pos <= n
        last_idx = min(n, pos + max_chars - 1)
        if last_idx < n
            nl = findlast(==('\n'), @view chars[pos:last_idx])
            if nl !== nothing && nl >= max_chars ÷ 2
                last_idx = pos + nl - 1
            end
        end
        push!(chunks, String(chars[pos:last_idx]))
        pos = last_idx + 1
    end
    return chunks
end

function _format_telegram_payload(raw_text::AbstractString, format::Symbol)
    text = String(raw_text)
    if format === :telegram_html
        return text, "HTML"
    elseif format === :markdown
        return _markdown_to_telegram_html(text), "HTML"
    end
    return text, nothing
end

function _send_telegram_chunk(
    client::TelegramClient,
    chat_id,
    raw_chunk::AbstractString,
    format::Symbol;
    log_msg_id = nothing,
)
    text, parse_mode = _format_telegram_payload(raw_chunk, format)

    try
        return send_message(client, chat_id, text; parse_mode = parse_mode)
    catch err
        code = _error_code(err)
        if parse_mode == "HTML" && code == 400
            @warn "telegram HTML send failed; retrying as plain text" chat_id=chat_id message_id=log_msg_id
            return send_message(client, chat_id, String(raw_chunk); parse_mode = nothing)
        end
        rethrow()
    end
end

function _edit_telegram_chunk(
    client::TelegramClient,
    chat_id,
    edit_id,
    raw_chunk::AbstractString,
    format::Symbol;
    log_msg_id = nothing,
)
    text = String(raw_chunk)
    parse_mode = nothing
    if format === :telegram_html
        parse_mode = "HTML"
    elseif format === :markdown
        parse_mode = "HTML"
        text = _markdown_to_telegram_html(text)
    end

    try
        return edit_message(client, chat_id, edit_id, text; parse_mode = parse_mode)
    catch err
        code = _error_code(err)
        if parse_mode == "HTML" && code == 400
            @warn "telegram HTML edit failed; retrying as plain text" chat_id=chat_id message_id=log_msg_id
            return edit_message(client, chat_id, edit_id, String(raw_chunk); parse_mode = nothing)
        end
        rethrow()
    end
end

function _send_telegram_media_with_fallback(
    client::TelegramClient,
    chat_id,
    part::BinaryPart,
    raw_caption::Union{Nothing,AbstractString},
    format::Symbol;
    log_msg_id = nothing,
)
    if raw_caption === nothing || isempty(raw_caption)
        return _send_telegram_binary_part(client, chat_id, part; caption = nothing, parse_mode = nothing)
    end
    caption_text, parse_mode = _format_telegram_payload(String(raw_caption), format)
    try
        return _send_telegram_binary_part(client, chat_id, part; caption = caption_text, parse_mode = parse_mode)
    catch err
        code = _error_code(err)
        if parse_mode == "HTML" && code == 400
            @warn "telegram HTML caption send failed; retrying as plain text" chat_id=chat_id message_id=log_msg_id
            return _send_telegram_binary_part(
                client,
                chat_id,
                part;
                caption = String(raw_caption),
                parse_mode = nothing,
            )
        end
        rethrow()
    end
end

"""
    make_telegram_sender(client::TelegramClient) -> Function

Return a sender function suitable for `register_sender!`.
The returned function takes an [`OutboundMessage`](@ref) and sends its text
and any [`BinaryPart`](@ref) attachments to the appropriate chat via the Telegram Bot API.
When `msg.metadata["streamed_message_id"]` is set, the first text chunk finalizes that
live message in place via `editMessageText` (falling back to `sendMessage` on error).
"""
function make_telegram_sender(client::TelegramClient)
    return function (msg::OutboundMessage)
        raw_text = message_text(msg)
        media_parts = BinaryPart[p for p in msg.content_parts if p isa BinaryPart]
        streamed_id = get(msg.metadata, "streamed_message_id", nothing)

        # Single attachment with short caption and no streamed message to finalize -> send together
        if !isempty(media_parts) && length(media_parts) == 1 &&
           (streamed_id === nothing || isempty(strip(string(streamed_id)))) &&
           length(raw_text) <= 1024
            return _send_telegram_media_with_fallback(
                client,
                msg.chat_id,
                media_parts[1],
                isempty(raw_text) ? nothing : raw_text,
                msg.format;
                log_msg_id = msg.message_id,
            )
        end

        first_res = nothing
        if !isempty(raw_text) || isempty(media_parts)
            chunks = _split_telegram_chunks(raw_text, 4000)
            if streamed_id !== nothing && !isempty(strip(string(streamed_id)))
                first_res = try
                    _edit_telegram_chunk(
                        client,
                        msg.chat_id,
                        streamed_id,
                        chunks[1],
                        msg.format;
                        log_msg_id = msg.message_id,
                    )
                catch err
                    @warn "telegram streamed message final edit failed; sending new message" chat_id=msg.chat_id streamed_message_id=streamed_id error=sprint(
                        showerror,
                        err,
                    )
                    _send_telegram_chunk(client, msg.chat_id, chunks[1], msg.format; log_msg_id = msg.message_id)
                end
            else
                first_res =
                    _send_telegram_chunk(client, msg.chat_id, chunks[1], msg.format; log_msg_id = msg.message_id)
            end

            for idx in 2:length(chunks)
                _send_telegram_chunk(client, msg.chat_id, chunks[idx], msg.format; log_msg_id = msg.message_id)
            end
        end

        for part in media_parts
            res = _send_telegram_media_with_fallback(
                client,
                msg.chat_id,
                part,
                nothing,
                msg.format;
                log_msg_id = msg.message_id,
            )
            first_res === nothing && (first_res = res)
        end
        return first_res
    end
end

function _extract_tg_file_id(part::BinaryPart)
    if part.url !== nothing && startswith(part.url, "tg://file/")
        return String(part.url[(length("tg://file/") + 1):end])
    elseif part.url === nothing && part.filename !== nothing && !isempty(part.filename)
        # Backwards-compatible fallback for legacy BinaryPart(mime, nothing, nothing, file_id)
        return String(part.filename)
    end
    return nothing
end

function _hydrate_telegram_media(client::TelegramClient, msg::InboundMessage; max_bytes::Int = 20 * 1024 * 1024)
    has_unhydrated = any(p -> p isa BinaryPart && p.bytes === nothing, msg.content_parts)
    has_unhydrated || return msg

    new_parts = ContentPart[]
    changed = false
    for part in msg.content_parts
        if part isa BinaryPart && part.bytes === nothing
            file_id = _extract_tg_file_id(part)
            if file_id !== nothing && !isempty(file_id)
                bytes = try
                    download_file(client, file_id; max_bytes = max_bytes)
                catch err
                    @warn "Failed to download Telegram media attachment" file_id=file_id media_type=part.media_type error=sprint(
                        showerror,
                        err,
                    )
                    nothing
                end
                if bytes !== nothing
                    push!(new_parts, BinaryPart(part.media_type, nothing, bytes, part.filename))
                    changed = true
                    continue
                end
            end
        end
        push!(new_parts, part)
    end
    changed || return msg

    return InboundMessage(
        msg.version,
        msg.message_id,
        msg.idempotency_key,
        msg.correlation_id,
        msg.channel,
        msg.session_key,
        msg.user_id,
        msg.chat_id,
        msg.timestamp,
        new_parts,
        msg.metadata,
        msg.raw,
    )
end

# ---------------------------------------------------------------------------
# TelegramChannel <: AbstractChannel
# ---------------------------------------------------------------------------

"""
    TelegramChannel(client::TelegramClient; poll_timeout=30, poll_interval=0.1)

Channel adapter wrapping a `TelegramClient` to implement the `AbstractChannel`
interface. Handles polling, normalization, sending, and typing indicators.
"""
struct TelegramChannel <: AbstractChannel
    client::TelegramClient
    poll_timeout::Int
    poll_interval::Float64
    allow_from::Vector{String}
end

function TelegramChannel(
    client::TelegramClient;
    poll_timeout::Integer = 30,
    poll_interval::Real = 0.1,
    allow_from::Vector{String} = String[],
)
    return TelegramChannel(client, Int(poll_timeout), Float64(poll_interval), allow_from)
end

function TelegramChannel(
    token::AbstractString;
    base_url::Union{Nothing,AbstractString} = nothing,
    request::Function = HTTP.request,
    poll_timeout::Integer = 30,
    poll_interval::Real = 0.1,
    allow_from::Vector{String} = String[],
)
    client = TelegramClient(token; base_url = base_url, request = request)
    return TelegramChannel(client; poll_timeout = poll_timeout, poll_interval = poll_interval, allow_from = allow_from)
end

channel_name(::TelegramChannel) = :telegram

function is_allowed(ch::TelegramChannel, user_id::AbstractString)
    isempty(ch.allow_from) && return false
    "*" in ch.allow_from && return true
    return user_id in ch.allow_from
end

make_sender(ch::TelegramChannel) = make_telegram_sender(ch.client)

normalize(::TelegramChannel, raw_event) = normalize_update(raw_event)

function send_typing(ch::TelegramChannel, chat_id)
    send_chat_action(ch.client, chat_id, "typing")
    return nothing
end

function send_direct(ch::TelegramChannel, chat_id, text::AbstractString; kwargs...)
    parse_mode = get(kwargs, :parse_mode, nothing)
    disable_web_page_preview = get(kwargs, :disable_web_page_preview, false)
    return send_message(
        ch.client, chat_id, String(text);
        parse_mode = parse_mode,
        disable_web_page_preview = Bool(disable_web_page_preview),
    )
end

supports_editing(::TelegramChannel) = true

function _extract_telegram_message_id(res)
    res === nothing && return nothing
    if res isa AbstractDict
        if haskey(res, :message_id) && res[:message_id] !== nothing
            return string(res[:message_id])
        elseif haskey(res, "message_id") && res["message_id"] !== nothing
            return string(res["message_id"])
        end
    end
    return nothing
end

extract_message_id(::TelegramChannel, send_result) = _extract_telegram_message_id(send_result)

function edit_direct(ch::TelegramChannel, chat_id, message_id, text::AbstractString; kwargs...)
    parse_mode = get(kwargs, :parse_mode, nothing)
    disable_web_page_preview = get(kwargs, :disable_web_page_preview, false)
    return edit_message(
        ch.client, chat_id, message_id, String(text);
        parse_mode = parse_mode,
        disable_web_page_preview = Bool(disable_web_page_preview),
    )
end

function hydrate_media(ch::TelegramChannel, msg::InboundMessage; max_bytes::Int = 20 * 1024 * 1024)
    return _hydrate_telegram_media(ch.client, msg; max_bytes = max_bytes)
end

function send_media_direct(
    ch::TelegramChannel,
    chat_id,
    part::BinaryPart;
    caption::Union{Nothing,AbstractString} = nothing,
)
    return _send_telegram_media_with_fallback(ch.client, chat_id, part, caption, :markdown)
end

function start_channel!(
    ch::TelegramChannel,
    hub::MessageHubState,
    running::Ref{Bool};
    dedup::Union{Nothing,BoundedDedup} = nothing,
    on_message::Union{Nothing,Function} = nothing,
)
    handler = make_inbound_handler(ch, hub; dedup = dedup, on_poll = on_message)
    task = Threads.@spawn begin
        try
            run_polling(ch.client, handler;
                timeout = ch.poll_timeout,
                poll_interval = ch.poll_interval,
                running = running,
            )
        catch e
            e isa InterruptException && return
            @error "telegram polling task failed" exception=(e, catch_backtrace())
        end
    end
    return task
end

# ---------------------------------------------------------------------------
# TelegramWebhookChannel <: AbstractChannel
# ---------------------------------------------------------------------------

"""
    TelegramWebhookChannel(client; url, host="0.0.0.0", port=8443, path="/webhook",
                           secret_token=nothing, set_webhook_on_start=true,
                           delete_webhook_on_stop=true, drop_pending_updates=false)

Channel adapter that receives Telegram updates via webhook HTTP POST instead of
long-polling. The channel starts an embedded HTTP server on `host:port` and
optionally registers the webhook URL with Telegram on `start_channel!`.

`secret_token` is used for both the `setWebhook` call and for verifying incoming
requests via the `X-Telegram-Bot-Api-Secret-Token` header.

`url` is the publicly-reachable HTTPS URL that Telegram will POST to. It must
include the path component (e.g. `https://example.com/webhook`).
"""
mutable struct TelegramWebhookChannel <: AbstractChannel
    client::TelegramClient
    url::String
    host::String
    port::Int
    path::String
    secret_token::Union{Nothing,String}
    set_webhook_on_start::Bool
    delete_webhook_on_stop::Bool
    drop_pending_updates::Bool
    server::Any  # HTTP.Server or nothing
end

function TelegramWebhookChannel(
    client::TelegramClient;
    url::AbstractString,
    host::AbstractString = "0.0.0.0",
    port::Integer = 8443,
    path::AbstractString = "/webhook",
    secret_token::Union{Nothing,AbstractString} = nothing,
    set_webhook_on_start::Bool = true,
    delete_webhook_on_stop::Bool = true,
    drop_pending_updates::Bool = false,
)
    return TelegramWebhookChannel(
        client,
        String(url),
        String(host),
        Int(port),
        String(path),
        secret_token === nothing ? nothing : String(secret_token),
        set_webhook_on_start,
        delete_webhook_on_stop,
        drop_pending_updates,
        nothing,
    )
end

function TelegramWebhookChannel(
    token::AbstractString;
    base_url::Union{Nothing,AbstractString} = nothing,
    request::Function = HTTP.request,
    kwargs...,
)
    client = TelegramClient(token; base_url = base_url, request = request)
    return TelegramWebhookChannel(client; kwargs...)
end

channel_name(::TelegramWebhookChannel) = :telegram

make_sender(ch::TelegramWebhookChannel) = make_telegram_sender(ch.client)

normalize(::TelegramWebhookChannel, raw_event) = normalize_update(raw_event)

function send_typing(ch::TelegramWebhookChannel, chat_id)
    send_chat_action(ch.client, chat_id, "typing")
    return nothing
end

function send_direct(ch::TelegramWebhookChannel, chat_id, text::AbstractString; kwargs...)
    parse_mode = get(kwargs, :parse_mode, nothing)
    disable_web_page_preview = get(kwargs, :disable_web_page_preview, false)
    return send_message(
        ch.client, chat_id, String(text);
        parse_mode = parse_mode,
        disable_web_page_preview = Bool(disable_web_page_preview),
    )
end

supports_editing(::TelegramWebhookChannel) = true

extract_message_id(::TelegramWebhookChannel, send_result) = _extract_telegram_message_id(send_result)

function edit_direct(ch::TelegramWebhookChannel, chat_id, message_id, text::AbstractString; kwargs...)
    parse_mode = get(kwargs, :parse_mode, nothing)
    disable_web_page_preview = get(kwargs, :disable_web_page_preview, false)
    return edit_message(
        ch.client, chat_id, message_id, String(text);
        parse_mode = parse_mode,
        disable_web_page_preview = Bool(disable_web_page_preview),
    )
end

function hydrate_media(ch::TelegramWebhookChannel, msg::InboundMessage; max_bytes::Int = 20 * 1024 * 1024)
    return _hydrate_telegram_media(ch.client, msg; max_bytes = max_bytes)
end

function send_media_direct(
    ch::TelegramWebhookChannel,
    chat_id,
    part::BinaryPart;
    caption::Union{Nothing,AbstractString} = nothing,
)
    return _send_telegram_media_with_fallback(ch.client, chat_id, part, caption, :markdown)
end

function _make_webhook_router(ch::TelegramWebhookChannel, handler::Function)
    expected_path = ch.path
    secret = ch.secret_token

    return function (req::HTTP.Request)
        # Only accept POST to the configured path
        if req.method != "POST" || HTTP.URI(req.target).path != expected_path
            return HTTP.Response(404, "Not Found")
        end

        # Verify secret token if configured
        if secret !== nothing
            token_header = HTTP.header(req, "X-Telegram-Bot-Api-Secret-Token", "")
            if token_header != secret
                return HTTP.Response(403, "Forbidden")
            end
        end

        # Parse and handle the update
        local update
        try
            update = JSON3.read(String(req.body))
        catch _
            return HTTP.Response(400, "Bad Request")
        end

        try
            handler(update)
        catch e
            @error "webhook handler failed" exception=(e, catch_backtrace())
        end

        # Always return 200 to Telegram so it doesn't retry
        return HTTP.Response(200, "OK")
    end
end

function start_channel!(
    ch::TelegramWebhookChannel,
    hub::MessageHubState,
    running::Ref{Bool};
    dedup::Union{Nothing,BoundedDedup} = nothing,
    on_message::Union{Nothing,Function} = nothing,
)
    handler = make_inbound_handler(ch, hub; dedup = dedup, on_poll = on_message)
    router = _make_webhook_router(ch, handler)

    if ch.set_webhook_on_start
        set_webhook(ch.client, ch.url;
            secret_token = ch.secret_token,
            drop_pending_updates = ch.drop_pending_updates,
        )
        @info "Telegram webhook registered" url=ch.url
    end

    server = HTTP.serve!(router, ch.host, ch.port)
    ch.server = server
    @info "Telegram webhook server listening" host=ch.host port=ch.port path=ch.path

    # Return a task that waits for the running flag to be cleared, then closes the server
    task = Threads.@spawn begin
        try
            while running[]
                sleep(0.5)
            end
        catch e
            e isa InterruptException || @error "webhook watcher failed" exception=(e, catch_backtrace())
        end
    end
    return task
end

function stop_channel!(ch::TelegramWebhookChannel)
    if ch.server !== nothing
        try
            close(ch.server)
        catch e
            @warn "failed to close webhook server" exception=(e, catch_backtrace())
        end
        ch.server = nothing
    end

    if ch.delete_webhook_on_stop
        try
            delete_webhook(ch.client)
            @info "Telegram webhook deleted"
        catch e
            @warn "failed to delete webhook" exception=(e, catch_backtrace())
        end
    end
    return nothing
end

end

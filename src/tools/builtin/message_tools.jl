function _message_tool_impl(
    args::Dict{String,Any};
    send_message_fn::Union{Nothing,Function},
)
    if send_message_fn === nothing
        return "Error: message tool is unavailable"
    end

    chat_id = get(args, "chat_id", nothing)
    if !(chat_id isa AbstractString || chat_id isa Integer)
        return "Error: `chat_id` must be a string or integer"
    end
    text = get(args, "text", nothing)
    text isa AbstractString || return "Error: `text` must be a string"

    disable_web_page_preview = _parse_bool(
        get(args, "disable_web_page_preview", false);
        default = false,
    )

    try
        send_message_fn(string(chat_id), text; disable_web_page_preview = disable_web_page_preview)
    catch e
        return "Error sending message: $(sprint(showerror, e))"
    end
    return "Sent message to $(chat_id)"
end

const _MIME_BY_EXT = Dict{String,String}(
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp",
    ".svg" => "image/svg+xml",
    ".pdf" => "application/pdf",
    ".ogg" => "audio/ogg",
    ".opus" => "audio/opus",
    ".mp3" => "audio/mpeg",
    ".wav" => "audio/wav",
    ".m4a" => "audio/mp4",
    ".mp4" => "video/mp4",
    ".csv" => "text/csv",
    ".json" => "application/json",
    ".md" => "text/markdown",
    ".txt" => "text/plain",
    ".html" => "text/html",
    ".zip" => "application/zip",
)

function _guess_mime_type(path::AbstractString)
    ext = lowercase(splitext(String(path))[2])
    return get(_MIME_BY_EXT, ext, "application/octet-stream")
end

function _send_file_tool_impl(
    args::Dict{String,Any},
    workspace::AbstractString;
    send_media_fn::Union{Nothing,Function},
    restrict_to_workspace::Bool = false,
    max_bytes::Int = 20 * 1024 * 1024,
)
    if send_media_fn === nothing
        return "Error: send_file tool is unavailable"
    end

    chat_id = get(args, "chat_id", nothing)
    if !(chat_id isa AbstractString || chat_id isa Integer)
        return "Error: `chat_id` must be a string or integer"
    end
    raw_path = get(args, "path", nothing)
    raw_path isa AbstractString || return "Error: `path` must be a string"

    resolved = try
        _resolve_path(raw_path, workspace; restrict_to_workspace = restrict_to_workspace)
    catch e
        return "Error: $(sprint(showerror, e))"
    end
    isfile(resolved) || return "Error: file not found: $(raw_path)"

    fsize = filesize(resolved)
    if fsize > max_bytes
        return "Error: file $(basename(resolved)) ($(fsize) bytes) exceeds maximum upload size ($(max_bytes) bytes)"
    end

    caption = get(args, "caption", nothing)
    caption_str = caption === nothing ? nothing : String(caption)
    explicit_mime = get(args, "media_type", nothing)
    mime =
        (explicit_mime isa AbstractString && !isempty(strip(explicit_mime))) ? strip(String(explicit_mime)) :
        _guess_mime_type(resolved)

    bytes = try
        read(resolved)
    catch e
        return "Error reading file: $(sprint(showerror, e))"
    end

    part = BinaryPart(mime, nothing, bytes, basename(resolved))
    try
        send_media_fn(string(chat_id), part; caption = caption_str)
    catch e
        return "Error sending file: $(sprint(showerror, e))"
    end
    return "Sent $(basename(resolved)) ($(mime), $(length(bytes)) bytes) to $(chat_id)"
end

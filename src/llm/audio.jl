# Speech-to-text (STT) audio transcription via OpenAI-compatible
# `POST /audio/transcriptions` (e.g. gpt-4o-mini-transcribe, whisper-1).

const DEFAULT_TRANSCRIPTION_MODEL = "gpt-4o-mini-transcribe"
const DEFAULT_TRANSCRIPTION_BASE_URL = "https://api.openai.com/v1"

function _sanitize_audio_filename(name::AbstractString, media_type::AbstractString)
    cleaned = replace(String(name), r"[\"\r\n]" => "_")
    if !isempty(strip(cleaned)) && occursin('.', cleaned)
        return cleaned
    end
    mime = lowercase(strip(media_type))
    ext = if mime == "audio/ogg" || mime == "audio/opus"
        "ogg"
    elseif mime == "audio/mpeg" || mime == "audio/mp3"
        "mp3"
    elseif mime == "audio/wav" || mime == "audio/x-wav"
        "wav"
    elseif mime == "audio/mp4" || mime == "audio/m4a"
        "m4a"
    elseif mime == "audio/webm"
        "webm"
    else
        "ogg"
    end
    return "voice.$(ext)"
end

function _build_audio_multipart(
    bytes::Vector{UInt8},
    filename::AbstractString,
    media_type::AbstractString,
    model::AbstractString;
    language::Union{Nothing,AbstractString} = nothing,
)
    boundary = "----KrillAudioBoundary" * replace(string(uuid4()), "-" => "")
    safe_name = _sanitize_audio_filename(filename, media_type)
    buf = IOBuffer()
    write(buf, "--", boundary, "\r\n")
    write(buf, "Content-Disposition: form-data; name=\"model\"\r\n\r\n")
    write(buf, String(model), "\r\n")
    if language !== nothing && !isempty(strip(String(language)))
        write(buf, "--", boundary, "\r\n")
        write(buf, "Content-Disposition: form-data; name=\"language\"\r\n\r\n")
        write(buf, strip(String(language)), "\r\n")
    end
    write(buf, "--", boundary, "\r\n")
    write(buf, "Content-Disposition: form-data; name=\"file\"; filename=\"", safe_name, "\"\r\n")
    write(buf, "Content-Type: ", String(media_type), "\r\n\r\n")
    write(buf, bytes)
    write(buf, "\r\n--", boundary, "--\r\n")
    return "multipart/form-data; boundary=$(boundary)", take!(buf)
end

"""
    transcribe_audio(bytes; api_key, model="gpt-4o-mini-transcribe", base_url="https://api.openai.com/v1", filename="voice.ogg", media_type="audio/ogg", language=nothing, request=HTTP.request) -> String

Transcribe raw audio bytes via an OpenAI-compatible `/audio/transcriptions` endpoint.
"""
function transcribe_audio(
    bytes::Vector{UInt8};
    api_key::AbstractString,
    model::AbstractString = DEFAULT_TRANSCRIPTION_MODEL,
    base_url::AbstractString = DEFAULT_TRANSCRIPTION_BASE_URL,
    filename::AbstractString = "voice.ogg",
    media_type::AbstractString = "audio/ogg",
    language::Union{Nothing,AbstractString} = nothing,
    request::Function = HTTP.request,
)
    isempty(bytes) && throw(ArgumentError("audio bytes must not be empty"))
    isempty(strip(String(api_key))) && throw(ArgumentError("api_key must not be empty for audio transcription"))
    url = "$(rstrip(String(base_url), '/'))/audio/transcriptions"
    content_type, body = _build_audio_multipart(bytes, filename, media_type, model; language = language)
    headers = Pair{String,String}[
        "Authorization" => "Bearer $(strip(String(api_key)))",
        "Content-Type" => content_type,
    ]
    response = _perform_http_post(request, url, headers, body)
    if response.status < 200 || response.status >= 300
        desc = _extract_error_description(String(response.body), "HTTP status $(response.status)")
        throw(
            OpenAIAPIError(
                "POST /audio/transcriptions",
                desc,
                Int(response.status),
                _is_retriable_status(response.status),
            ),
        )
    end
    raw = String(response.body)
    try
        parsed = JSON3.read(raw)
        if parsed isa AbstractDict && haskey(parsed, :text)
            txt = parsed[:text]
            txt isa AbstractString && return strip(String(txt))
        end
    catch _
    end
    return strip(raw)
end

function transcribe_audio(
    provider::OpenAIProvider,
    bytes::Vector{UInt8};
    model::AbstractString = DEFAULT_TRANSCRIPTION_MODEL,
    filename::AbstractString = "voice.ogg",
    media_type::AbstractString = "audio/ogg",
    language::Union{Nothing,AbstractString} = nothing,
)
    return transcribe_audio(
        bytes;
        api_key = provider.api_key,
        model = model,
        base_url = provider.base_url,
        filename = filename,
        media_type = media_type,
        language = language,
        request = provider.request,
    )
end

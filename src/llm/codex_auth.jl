const DEFAULT_CODEX_BASE_URL = "https://chatgpt.com/backend-api/codex"
const DEFAULT_CODEX_TOKEN_URL = "https://auth.openai.com/oauth/token"
const DEFAULT_CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
const DEFAULT_CODEX_MODEL = "gpt-5.4"
const DEFAULT_CODEX_INSTRUCTIONS = "You are a helpful assistant."
const _CODEX_REFRESH_LEEWAY_S = 60.0

"""
    default_codex_auth_path() -> String

Return the default Codex CLI OAuth credentials path:
`\$CODEX_HOME/auth.json` when `CODEX_HOME` is set, otherwise `~/.codex/auth.json`.
"""
function default_codex_auth_path()
    codex_home = strip(get(ENV, "CODEX_HOME", ""))
    if !isempty(codex_home)
        return joinpath(expanduser(codex_home), "auth.json")
    end
    return joinpath(homedir(), ".codex", "auth.json")
end

function _base64url_decode(segment::AbstractString)
    s = replace(String(segment), '-' => '+', '_' => '/')
    rem = mod(length(s), 4)
    if rem == 2
        s *= "=="
    elseif rem == 3
        s *= "="
    elseif rem == 1
        return nothing
    end
    return try
        base64decode(s)
    catch _
        nothing
    end
end

function _decode_jwt_payload(token::AbstractString)
    parts = split(String(token), '.')
    length(parts) == 3 || return nothing
    raw = _base64url_decode(parts[2])
    raw === nothing && return nothing
    parsed = try
        JSON3.read(String(raw))
    catch _
        return nothing
    end
    parsed isa AbstractDict || return nothing
    return Dict{String,Any}(String(k) => v for (k, v) in pairs(parsed))
end

function _jwt_expiry_unix(token::AbstractString)
    payload = _decode_jwt_payload(token)
    payload === nothing && return nothing
    exp = get(payload, "exp", nothing)
    exp isa Real && return Float64(exp)
    return nothing
end

function _extract_chatgpt_account_id(token::AbstractString)
    payload = _decode_jwt_payload(token)
    payload === nothing && return nothing
    auth_claims = get(payload, "https://api.openai.com/auth", nothing)
    if auth_claims isa AbstractDict
        for key in ("chatgpt_account_id", "account_id")
            val = get(auth_claims, key, nothing)
            if val isa AbstractString && !isempty(strip(val))
                return String(strip(val))
            end
        end
    end
    for key in ("chatgpt_account_id", "account_id")
        val = get(payload, key, nothing)
        if val isa AbstractString && !isempty(strip(val))
            return String(strip(val))
        end
    end
    return nothing
end

function _codex_token_needs_refresh(access_token::AbstractString; now_s::Real = time())
    isempty(strip(access_token)) && return true
    exp = _jwt_expiry_unix(access_token)
    exp === nothing && return false
    return Float64(now_s) >= (exp - _CODEX_REFRESH_LEEWAY_S)
end

function _nonempty_string_or_nothing(v)
    v isa AbstractString || return nothing
    s = strip(String(v))
    return isempty(s) ? nothing : String(s)
end

function _to_plain_auth_dict(val)
    if val isa AbstractDict
        out = Dict{String,Any}()
        for (k, v) in pairs(val)
            out[String(k)] = _to_plain_auth_dict(v)
        end
        return out
    elseif val isa AbstractVector
        return Any[_to_plain_auth_dict(v) for v in val]
    end
    return val
end

"""
    load_codex_auth(auth_path::AbstractString = default_codex_auth_path())

Load ChatGPT/Codex OAuth tokens from a Codex CLI `auth.json` file.
Never falls back to `OPENAI_API_KEY` (ChatGPT subscription endpoints require OAuth tokens).
Returns a named tuple `(access_token, refresh_token, id_token, account_id, raw_doc)`.
"""
function load_codex_auth(auth_path::AbstractString = default_codex_auth_path())
    resolved = expanduser(String(auth_path))
    isfile(resolved) || throw(
        ArgumentError(
            "Codex auth file not found at $(resolved). Run `codex login` with your ChatGPT account or set provider.auth_path.",
        ),
    )

    parsed = try
        JSON3.read(read(resolved, String))
    catch e
        throw(ArgumentError("Failed to parse Codex auth file $(resolved): $(sprint(showerror, e))"))
    end
    parsed isa AbstractDict || throw(ArgumentError("Codex auth file $(resolved) must contain a JSON object"))
    raw_doc = _to_plain_auth_dict(parsed)

    tokens = get(raw_doc, "tokens", nothing)
    tok_dict = tokens isa AbstractDict ? tokens : Dict{String,Any}()

    access_token = something(
        _nonempty_string_or_nothing(get(tok_dict, "access_token", nothing)),
        _nonempty_string_or_nothing(get(raw_doc, "access_token", nothing)),
        "",
    )
    refresh_token = something(
        _nonempty_string_or_nothing(get(tok_dict, "refresh_token", nothing)),
        _nonempty_string_or_nothing(get(raw_doc, "refresh_token", nothing)),
        Some(nothing),
    )
    id_token = something(
        _nonempty_string_or_nothing(get(tok_dict, "id_token", nothing)),
        _nonempty_string_or_nothing(get(raw_doc, "id_token", nothing)),
        Some(nothing),
    )

    account_id = nothing
    for candidate in (
        get(tok_dict, "account_id", nothing),
        get(tok_dict, "accountId", nothing),
        get(raw_doc, "account_id", nothing),
        get(raw_doc, "accountId", nothing),
    )
        s = _nonempty_string_or_nothing(candidate)
        if s !== nothing
            account_id = s
            break
        end
    end
    if account_id === nothing && !isempty(access_token)
        account_id = _extract_chatgpt_account_id(access_token)
    end
    if account_id === nothing && id_token !== nothing
        account_id = _extract_chatgpt_account_id(id_token)
    end

    if isempty(access_token) && refresh_token === nothing
        throw(
            ArgumentError(
                "Codex auth file $(resolved) does not contain OAuth tokens (`tokens.access_token` or `tokens.refresh_token`). Run `codex login` with a ChatGPT subscription.",
            ),
        )
    end

    return (
        access_token = access_token,
        refresh_token = refresh_token,
        id_token = id_token,
        account_id = account_id,
        raw_doc = raw_doc,
    )
end

function _save_codex_auth!(
    auth_path::AbstractString,
    raw_doc::Dict{String,Any},
    access_token::String,
    refresh_token::Union{Nothing,String},
    id_token::Union{Nothing,String},
    account_id::Union{Nothing,String},
)
    resolved = expanduser(String(auth_path))
    doc = deepcopy(raw_doc)
    tokens_obj = get(doc, "tokens", nothing)
    tokens =
        tokens_obj isa AbstractDict ? Dict{String,Any}(String(k) => v for (k, v) in pairs(tokens_obj)) :
        Dict{String,Any}()
    tokens["access_token"] = access_token
    refresh_token === nothing || (tokens["refresh_token"] = refresh_token)
    id_token === nothing || (tokens["id_token"] = id_token)
    account_id === nothing || (tokens["account_id"] = account_id)
    doc["tokens"] = tokens
    doc["last_refresh"] = Dates.format(Dates.now(Dates.UTC), dateformat"yyyy-mm-ddTHH:MM:SS.sssZ")

    dir = dirname(resolved)
    tmp = joinpath(dir, ".auth.json.tmp.$(getpid()).$(rand(UInt32))")
    try
        isdir(dir) || mkpath(dir)
        open(tmp, "w") do io
            write(io, JSON3.write(doc))
            write(io, '\n')
        end
        try
            chmod(tmp, 0o600)
        catch _
        end
        mv(tmp, resolved; force = true)
    catch e
        try
            isfile(tmp) && rm(tmp; force = true)
        catch _
        end
        @warn "Failed to persist refreshed Codex auth file; keeping refreshed tokens in memory" path=resolved error=sprint(
            showerror,
            e,
        )
    end
    return doc
end

function _form_urlencode(pairs_list::Vector{Pair{String,String}})
    return join(["$(HTTP.URIs.escapeuri(k))=$(HTTP.URIs.escapeuri(v))" for (k, v) in pairs_list], "&")
end

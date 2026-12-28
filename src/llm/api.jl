function _is_retriable_status(status::Integer)
    return Int(status) in (429, 500, 503)
end

# Default: Bearer token auth (OpenAI, GeminiOpenAICompat)
function _api_headers(provider::AbstractLLMProvider)
    return Pair{String,String}[
        "Content-Type" => "application/json",
        "Authorization" => "Bearer $(provider.api_key)",
    ]
end

# Generic OpenAI-compatible: optional Bearer auth (for Ollama/vLLM) + custom headers
function _api_headers(provider::OpenAICompatProvider)
    headers = Pair{String,String}["Content-Type" => "application/json"]
    if !isempty(provider.api_key)
        push!(headers, "Authorization" => "Bearer $(provider.api_key)")
    end
    for (k, v) in provider.headers
        push!(headers, k => v)
    end
    return headers
end

# Gemini native uses x-goog-api-key instead of Bearer
function _api_headers(provider::GeminiProvider)
    return Pair{String,String}[
        "Content-Type" => "application/json",
        "x-goog-api-key" => provider.api_key,
    ]
end

# Codex ChatGPT OAuth backend: Bearer access token + ChatGPT-Account-Id + SSE Accept
function _api_headers(provider::CodexProvider)
    token, account_id = lock(provider.auth_lock) do
        (provider.access_token, provider.account_id)
    end
    headers = Pair{String,String}[
        "Content-Type" => "application/json",
        "Accept" => "text/event-stream",
        "Authorization" => "Bearer $(token)",
    ]
    if account_id !== nothing && !isempty(account_id)
        push!(headers, "ChatGPT-Account-Id" => account_id)
    end
    return headers
end

_provider_retries(provider::AbstractLLMProvider) = provider.max_retries
_provider_retry_base(provider::AbstractLLMProvider) = provider.retry_base_seconds

function _extract_error_description(body::AbstractString, fallback::AbstractString)
    try
        parsed = JSON3.read(body)
        if haskey(parsed, :error)
            err = parsed[:error]
            if err isa AbstractString
                return String(err)
            elseif haskey(err, :message)
                return String(err[:message])
            end
        elseif haskey(parsed, :detail)
            return String(parsed[:detail])
        elseif haskey(parsed, :message)
            return String(parsed[:message])
        end
    catch _
    end
    return String(fallback)
end

function _perform_http_post(request_fn::Function, url::AbstractString, headers, body)
    try
        return request_fn("POST", url, headers, body)
    catch e
        if e isa HTTP.Exceptions.StatusError && e.response isa HTTP.Response
            return e.response
        end
        rethrow()
    end
end

function _refresh_codex_tokens!(provider::CodexProvider; force::Bool = false)
    lock(provider.auth_lock) do
        if !force && !_codex_token_needs_refresh(provider.access_token)
            return provider.access_token
        end
        rt = provider.refresh_token
        if rt === nothing || isempty(rt)
            if !isempty(provider.access_token) && !force
                return provider.access_token
            end
            throw(
                OpenAIAPIError(
                    "POST oauth/token",
                    "Codex OAuth access token expired and no refresh_token is available. Run `codex login`.",
                    401,
                    false,
                ),
            )
        end

        form_body = _form_urlencode(
            Pair{String,String}[
                "grant_type" => "refresh_token",
                "refresh_token" => rt,
                "client_id" => provider.client_id,
            ],
        )
        headers = Pair{String,String}[
            "Content-Type" => "application/x-www-form-urlencoded",
            "Accept" => "application/json",
        ]

        response = try
            _perform_http_post(provider.request, provider.token_url, headers, form_body)
        catch e
            @warn "Codex OAuth token refresh transport error" error=sprint(showerror, e)
            throw(
                OpenAIAPIError(
                    "POST oauth/token",
                    "Codex OAuth token refresh failed: $(sprint(showerror, e))",
                    0,
                    true,
                ),
            )
        end

        if response.status < 200 || response.status >= 300
            desc = _extract_error_description(String(response.body), "HTTP status $(response.status)")
            @warn "Codex OAuth token refresh rejected" status=Int(response.status) description=desc
            throw(
                OpenAIAPIError(
                    "POST oauth/token",
                    "Codex OAuth token refresh failed: $(desc)",
                    Int(response.status),
                    _is_retriable_status(response.status),
                ),
            )
        end

        parsed = try
            JSON3.read(String(response.body))
        catch e
            throw(
                OpenAIAPIError(
                    "POST oauth/token",
                    "Invalid JSON from Codex OAuth token refresh: $(sprint(showerror, e))",
                    0,
                    false,
                ),
            )
        end

        new_access = haskey(parsed, :access_token) ? _nonempty_string_or_nothing(parsed[:access_token]) : nothing
        new_access === nothing && throw(
            OpenAIAPIError(
                "POST oauth/token",
                "Codex OAuth refresh response missing access_token",
                Int(response.status),
                false,
            ),
        )
        new_refresh = haskey(parsed, :refresh_token) ? _nonempty_string_or_nothing(parsed[:refresh_token]) : nothing
        new_id = haskey(parsed, :id_token) ? _nonempty_string_or_nothing(parsed[:id_token]) : nothing

        provider.access_token = new_access
        new_refresh !== nothing && (provider.refresh_token = new_refresh)
        new_id !== nothing && (provider.id_token = new_id)

        if provider.account_id === nothing
            derived = _extract_chatgpt_account_id(new_access)
            if derived === nothing && provider.id_token !== nothing
                derived = _extract_chatgpt_account_id(provider.id_token)
            end
            provider.account_id = derived
        end

        if provider.auth_path !== nothing
            provider.raw_auth_doc = _save_codex_auth!(
                provider.auth_path,
                provider.raw_auth_doc,
                provider.access_token,
                provider.refresh_token,
                provider.id_token,
                provider.account_id,
            )
        end

        @info "Codex OAuth access token refreshed"
        return provider.access_token
    end
end

function _ensure_codex_token!(provider::CodexProvider)
    needs = lock(provider.auth_lock) do
        _codex_token_needs_refresh(provider.access_token)
    end
    needs && _refresh_codex_tokens!(provider; force = false)
    return nothing
end

function _post_responses(provider::OpenAIProvider, payload::Dict{String,Any}; retry_config = nothing)
    return _post_json(provider, "/responses", payload; retry_config = retry_config)
end

function _post_codex_responses(provider::CodexProvider, payload::Dict{String,Any}; retry_config = nothing)
    _ensure_codex_token!(provider)
    try
        return _post_json(provider, "/responses", payload; retry_config = retry_config)
    catch e
        if e isa OpenAIAPIError && e.code == 401
            has_rt = lock(provider.auth_lock) do
                provider.refresh_token !== nothing && !isempty(provider.refresh_token)
            end
            if has_rt
                _refresh_codex_tokens!(provider; force = true)
                return _post_json(provider, "/responses", payload; retry_config = retry_config)
            end
        end
        rethrow()
    end
end

function _post_generate_content(
    provider::GeminiProvider,
    model::AbstractString,
    payload::Dict{String,Any};
    retry_config = nothing,
)
    model_name = startswith(String(model), "models/") ? String(model)[8:end] : String(model)
    return _post_json(provider, "/models/$(model_name):generateContent", payload; retry_config = retry_config)
end

function _post_chat_completions(
    provider::_ChatCompletionsProvider,
    payload::Dict{String,Any};
    retry_config = nothing,
)
    return _post_json(provider, "/chat/completions", payload; retry_config = retry_config)
end

function _post_json(
    provider::AbstractLLMProvider,
    path::AbstractString,
    payload::Dict{String,Any};
    retry_config = nothing,
)
    method = "POST $(path)"
    base_url = getproperty(provider, :base_url)
    url = "$(base_url)$(path)"
    headers = _api_headers(provider)
    body = JSON3.write(payload)

    # Use RetryConfig when provided; fall back to provider-level settings otherwise.
    attempts = if retry_config !== nothing
        retry_config.max_retries + 1
    else
        _provider_retries(provider) + 1
    end
    last_error = nothing

    for attempt in 1:attempts
        response = try
            _perform_http_post(provider.request, url, headers, body)
        catch e
            if attempt < attempts
                _retry_sleep(attempt, retry_config, provider)
                continue
            end
            throw(e)
        end

        if response.status >= 200 && response.status < 300
            attempt > 1 && @info "LLM call succeeded after retry" path=path attempt=attempt
            return String(response.body)
        end

        retriable = if retry_config !== nothing
            Int(response.status) in retry_config.retriable_status_codes
        else
            _is_retriable_status(response.status)
        end
        err = OpenAIAPIError(
            method,
            _extract_error_description(String(response.body), "HTTP status $(response.status)"),
            Int(response.status),
            retriable,
        )
        last_error = err

        if retriable && attempt < attempts
            @warn "LLM call failed, retrying" path=path attempt=attempt status=err.code message=err.description
            _retry_sleep(attempt, retry_config, provider)
            continue
        end

        @error "LLM call failed" path=path status=err.code message=err.description
        throw(err)
    end

    last_error === nothing || throw(last_error)
    error("unreachable")
end

# Compute and apply sleep duration for a retry attempt.
# Uses RetryConfig when provided (with optional jitter), otherwise falls back to
# the provider's retry_base_seconds with plain exponential backoff.
function _retry_sleep(attempt::Int, retry_config, provider)
    if retry_config !== nothing
        raw = retry_config.base_delay_s * retry_config.multiplier^(attempt - 1)
        factor = retry_config.jitter ? (0.75 + rand() * 0.25) : 1.0
        sleep(clamp(raw * factor, 0.0, retry_config.max_delay_s))
    else
        sleep(_provider_retry_base(provider) * 2.0^(attempt - 1))
    end
end

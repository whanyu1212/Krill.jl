function _parse_mcp_timeout(entry::AbstractDict, key::String, server_name::AbstractString, default::Float64)
    haskey(entry, key) || return default
    val = entry[key]
    (val isa Real && !(val isa Bool)) ||
        throw(ArgumentError("MCP server '$(server_name)': `$(key)` must be a positive number, got $(typeof(val))"))
    fval = Float64(val)
    (isfinite(fval) && fval > 0) ||
        throw(ArgumentError("MCP server '$(server_name)': `$(key)` must be > 0, got $(val)"))
    return fval
end

function _parse_mcp_string_dict(entry::AbstractDict, key::String, server_name::AbstractString)
    haskey(entry, key) || return Dict{String,String}()
    raw = entry[key]
    raw isa AbstractDict ||
        throw(ArgumentError("MCP server '$(server_name)': `$(key)` must be a table/dict, got $(typeof(raw))"))
    return Dict{String,String}(String(k) => String(v) for (k, v) in pairs(raw))
end

function _parse_mcp_enabled_tools(entry::AbstractDict, server_name::AbstractString)
    haskey(entry, "enabled_tools") || return String["*"]
    raw = entry["enabled_tools"]
    raw isa AbstractVector ||
        throw(ArgumentError("MCP server '$(server_name)': `enabled_tools` must be an array of strings"))
    out = String[]
    for item in raw
        item isa AbstractString ||
            throw(
                ArgumentError(
                    "MCP server '$(server_name)': `enabled_tools` entries must be strings, got $(typeof(item))",
                ),
            )
        s = strip(String(item))
        isempty(s) &&
            throw(ArgumentError("MCP server '$(server_name)': `enabled_tools` entries must not be empty"))
        push!(out, s)
    end
    return out
end

function _parse_mcp_cache_tools(entry::AbstractDict, server_name::AbstractString)
    haskey(entry, "cache_tools") || return true
    val = entry["cache_tools"]
    val isa Bool ||
        throw(ArgumentError("MCP server '$(server_name)': `cache_tools` must be a boolean, got $(typeof(val))"))
    return val
end

"""
    make_mcp_servers(cfg::Dict) -> Vector{MCPServer}

Parse the `[[profile.mcp]]` array from a krill.toml config dict and construct
`MCPServer` instances for each valid entry, including `env`, `headers`,
`request_timeout_s`, `tool_timeout_s`, `enabled_tools`, and `cache_tools`.
"""
function make_mcp_servers(cfg::Dict)
    entries = get_cfg(cfg, "profile", "mcp"; default = nothing)
    entries isa Vector || return MCPServer[]
    servers = MCPServer[]
    for e in entries
        e isa AbstractDict || continue
        name = strip(String(get(e, "name", "")))
        isempty(name) && continue

        raw_transport = get(e, "transport", nothing)
        command = get(e, "command", nothing)
        url = get(e, "url", nothing)
        cmd_str = command === nothing ? "" : strip(String(command))
        url_str = url === nothing ? "" : strip(String(url))

        transport = if raw_transport === nothing
            !isempty(url_str) && isempty(cmd_str) ? :auto : :stdio
        else
            try
                _normalize_transport(raw_transport)
            catch e
                e isa ArgumentError || rethrow()
                @warn "MCP server $name has unknown transport" transport=raw_transport
                continue
            end
        end

        request_timeout_s = _parse_mcp_timeout(e, "request_timeout_s", name, 30.0)
        tool_timeout_s = _parse_mcp_timeout(e, "tool_timeout_s", name, 30.0)
        enabled_tools = _parse_mcp_enabled_tools(e, name)
        cache_tools = _parse_mcp_cache_tools(e, name)

        resolved_transport = if transport == :auto
            if !isempty(cmd_str) && isempty(url_str)
                :stdio
            elseif !isempty(url_str) && isempty(cmd_str)
                endswith(lowercase(url_str), "/sse") ? :sse : :streamable_http
            else
                @warn "MCP server $name with transport=auto requires exactly one of command or url"
                continue
            end
        else
            transport
        end

        if resolved_transport == :stdio
            isempty(cmd_str) && (@warn "MCP server $name missing command"; continue)
            raw_args = get(e, "args", String[])
            raw_args isa AbstractVector ||
                throw(ArgumentError("MCP server '$(name)': `args` must be an array of strings"))
            args = String[String(a) for a in raw_args]
            env = _parse_mcp_string_dict(e, "env", name)
            push!(
                servers,
                MCPServer(
                    name = name,
                    transport = transport == :auto ? :auto : :stdio,
                    command = cmd_str,
                    args = args,
                    env = env,
                    request_timeout_s = request_timeout_s,
                    tool_timeout_s = tool_timeout_s,
                    enabled_tools = enabled_tools,
                    cache_tools = cache_tools,
                ),
            )
        elseif resolved_transport in (:streamable_http, :sse)
            isempty(url_str) && (@warn "MCP server $name missing url"; continue)
            headers = _parse_mcp_string_dict(e, "headers", name)
            push!(
                servers,
                MCPServer(
                    name = name,
                    transport = transport == :auto ? :auto : resolved_transport,
                    url = url_str,
                    headers = headers,
                    request_timeout_s = request_timeout_s,
                    tool_timeout_s = tool_timeout_s,
                    enabled_tools = enabled_tools,
                    cache_tools = cache_tools,
                ),
            )
        end
    end
    return servers
end

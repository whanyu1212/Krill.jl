using Krill
using Test
using Krill.Telegram: HTTP, JSON3
using UUIDs

@testset "Krill.jl C.2 tool permission model" begin
    @testset "allowed_tools blocks unauthorized tool calls" begin
        call_no = Ref(0)

        mock_request = function (method, url, headers, body)
            call_no[] += 1
            if call_no[] == 1
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_1",
                            "output" => Any[Dict(
                                "type" => "function_call",
                                "id" => "call_blocked",
                                "name" => "blocked_tool",
                                "arguments" => JSON3.write(Dict("x" => 1)),
                            )],
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            else
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_2",
                            "output_text" => "Permission was denied",
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            end
        end

        provider = OpenAIProvider(
            api_key = "test",
            model = "gpt-4.1-mini",
            base_url = "https://example.test/v1",
            request = mock_request,
            max_retries = 0,
        )

        blocked_tool = ToolDef(
            name = "blocked_tool",
            description = "should be blocked",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}("x" => Dict{String,Any}("type" => "integer")),
            ),
            execute = args -> "should never run",
        )

        processor = make_llm_processor(provider;
            tools = [blocked_tool],
            allowed_tools = ["safe_tool"],
            max_tool_iterations = 2,
        )

        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:99",
            user_id = "99",
            chat_id = "99",
            text = "use the tool",
        )

        result = processor(msg, TurnRecord[])
        @test haskey(result.metadata, "tool_events")
        events = result.metadata["tool_events"]
        @test length(events) >= 1
        @test events[1].call.tool_name == "blocked_tool"
        @test events[1].result.error !== nothing
        @test events[1].result.error.code == "E_PERMISSION_DENIED"
        @test events[1].result.error.retriable == false
    end

    @testset "allowed_tools=nothing permits all tools" begin
        call_no = Ref(0)

        mock_request = function (method, url, headers, body)
            call_no[] += 1
            if call_no[] == 1
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_1",
                            "output" => Any[Dict(
                                "type" => "function_call",
                                "id" => "call_ok",
                                "name" => "any_tool",
                                "arguments" => JSON3.write(Dict("x" => 5)),
                            )],
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            else
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_2",
                            "output_text" => "done",
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            end
        end

        provider = OpenAIProvider(
            api_key = "test", model = "gpt-4.1-mini",
            base_url = "https://example.test/v1",
            request = mock_request, max_retries = 0,
        )

        tool = ToolDef(
            name = "any_tool",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}("x" => Dict{String,Any}("type" => "integer")),
            ),
            execute = args -> "result: $(args["x"])",
        )

        processor = make_llm_processor(provider;
            tools = [tool],
            max_tool_iterations = 2,
        )

        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:99",
            user_id = "99",
            chat_id = "99",
            text = "go",
        )
        result = processor(msg, TurnRecord[])
        events = result.metadata["tool_events"]
        @test events[1].result.error === nothing
        @test events[1].result.result == "result: 5"
    end
end

@testset "Krill.jl C.2 ErrorEnvelope propagation" begin
    @testset "tool execution error produces ErrorEnvelope" begin
        call_no = Ref(0)

        mock_request = function (method, url, headers, body)
            call_no[] += 1
            if call_no[] == 1
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_1",
                            "output" => Any[Dict(
                                "type" => "function_call",
                                "id" => "call_err",
                                "name" => "failing_tool",
                                "arguments" => JSON3.write(Dict()),
                            )],
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            else
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_2",
                            "output_text" => "handled error",
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            end
        end

        provider = OpenAIProvider(
            api_key = "test", model = "gpt-4.1-mini",
            base_url = "https://example.test/v1",
            request = mock_request, max_retries = 0,
        )

        tool = ToolDef(
            name = "failing_tool",
            parameters = Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}()),
            execute = args -> error("something broke"),
        )

        processor = make_llm_processor(provider;
            tools = [tool],
            max_tool_iterations = 2,
        )

        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:99",
            user_id = "99",
            chat_id = "99",
            text = "run it",
        )
        result = processor(msg, TurnRecord[])
        events = result.metadata["tool_events"]
        @test length(events) >= 1
        @test events[1].call.tool_name == "failing_tool"
        @test events[1].result.error !== nothing
        @test events[1].result.error.code == "E_EXECUTION"
        @test occursin("something broke", events[1].result.error.message)
        @test events[1].result.result === nothing
    end
end

@testset "Krill.jl C.2 ToolCallEvent/ToolResultEvent persistence" begin
    @testset "tool events are ToolCallEvent/ToolResultEvent structs" begin
        call_no = Ref(0)

        mock_request = function (method, url, headers, body)
            call_no[] += 1
            if call_no[] == 1
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_1",
                            "output" => Any[Dict(
                                "type" => "function_call",
                                "id" => "call_typed",
                                "name" => "echo_tool",
                                "arguments" => JSON3.write(Dict("text" => "hello")),
                            )],
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            else
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_2",
                            "output_text" => "echoed",
                            "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                        ),
                    ),
                )
            end
        end

        provider = OpenAIProvider(
            api_key = "test", model = "gpt-4.1-mini",
            base_url = "https://example.test/v1",
            request = mock_request, max_retries = 0,
        )

        tool = ToolDef(
            name = "echo_tool",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}("text" => Dict{String,Any}("type" => "string")),
            ),
            execute = args -> args["text"],
        )

        processor = make_llm_processor(provider;
            tools = [tool],
            max_tool_iterations = 2,
        )

        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:77",
            user_id = "77",
            chat_id = "77",
            text = "echo this",
        )
        result = processor(msg, TurnRecord[])

        events = result.metadata["tool_events"]
        @test length(events) == 1

        evt = events[1]
        # Verify struct types
        @test evt.call isa ToolCallEvent
        @test evt.result isa ToolResultEvent

        # ToolCallEvent fields
        @test evt.call.session_key == "telegram:77"
        @test evt.call.tool_name == "echo_tool"
        @test evt.call.arguments["text"] == "hello"
        @test evt.call.version == 1
        @test evt.call.event_id isa UUID

        # ToolResultEvent fields
        @test evt.result.session_key == "telegram:77"
        @test evt.result.tool_name == "echo_tool"
        @test evt.result.correlation_id == evt.call.event_id
        @test evt.result.result == "hello"
        @test evt.result.error === nothing
    end
end

@testset "Krill.jl C.3 SSE protocol hardening" begin
    @testset "parse_sse_rpc handles keep-alive comments and multi-data events" begin
        body = """
        : keep-alive

        event: message
        data: {"jsonrpc":"2.0","id":1,"result":{"tools":[]}}

        """
        parsed = Krill.MCP._parse_sse_rpc(body)
        @test parsed["id"] == 1
        @test haskey(parsed, "result")
    end

    @testset "parse_sse_rpc handles [DONE] sentinel" begin
        body = """
        data: {"jsonrpc":"2.0","id":42,"result":{"ok":true}}

        data: [DONE]

        """
        parsed = Krill.MCP._parse_sse_rpc(body)
        @test parsed["id"] == 42
    end

    @testset "parse_sse_rpc handles trailing data without blank line" begin
        body = "data: {\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{}}"
        parsed = Krill.MCP._parse_sse_rpc(body)
        @test parsed["id"] == 99
    end

    @testset "parse_sse_rpc skips notifications (no id)" begin
        body = """
        data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}

        data: {"jsonrpc":"2.0","id":5,"result":{"value":"real"}}

        """
        parsed = Krill.MCP._parse_sse_rpc(body)
        @test parsed["id"] == 5
        @test parsed["result"]["value"] == "real"
    end

    @testset "parse_sse_rpc raises on empty stream" begin
        @test_throws ErrorException Krill.MCP._parse_sse_rpc("")
    end
end

@testset "Krill.jl C.3 MCP HTTP retry constants" begin
    @test Krill.MCP._MCP_HTTP_MAX_RETRIES == 3
    @test Krill.MCP._MCP_HTTP_RETRY_BASE_DELAY == 0.5
    @test 429 in Krill.MCP._MCP_HTTP_RETRIABLE_STATUS
    @test 503 in Krill.MCP._MCP_HTTP_RETRIABLE_STATUS
    @test 200 ∉ Krill.MCP._MCP_HTTP_RETRIABLE_STATUS
end

@testset "Issue #28: make_mcp_servers parses full MCPServer config" begin
    cfg = Dict{String,Any}(
        "profile" => Dict{String,Any}(
            "mcp" => Any[
                Dict{String,Any}(
                    "name" => "fs",
                    "transport" => "stdio",
                    "command" => "npx",
                    "args" => Any["-y", "server-fs"],
                    "env" => Dict{String,Any}("API_KEY" => "secret", "MODE" => "ro"),
                    "request_timeout_s" => 45,
                    "tool_timeout_s" => 12.5,
                    "enabled_tools" => Any["read_file", "list_dir"],
                    "cache_tools" => false,
                ),
                Dict{String,Any}(
                    "name" => "remote",
                    "transport" => "streamable_http",
                    "url" => "https://mcp.example.test/mcp",
                    "headers" => Dict{String,Any}("Authorization" => "Bearer tok"),
                    "request_timeout_s" => 20.0,
                    "tool_timeout_s" => 60.0,
                    "enabled_tools" => Any["*"],
                    "cache_tools" => true,
                ),
            ],
        ),
    )

    servers = make_mcp_servers(cfg)
    @test length(servers) == 2

    s1 = servers[1]
    @test s1.name == "fs"
    @test s1.transport == :stdio
    @test s1.command == "npx"
    @test s1.args == ["-y", "server-fs"]
    @test s1.env == Dict("API_KEY" => "secret", "MODE" => "ro")
    @test s1.request_timeout_s == 45.0
    @test s1.tool_timeout_s == 12.5
    @test s1.enabled_tools == ["read_file", "list_dir"]
    @test s1.cache_tools == false

    s2 = servers[2]
    @test s2.name == "remote"
    @test s2.transport == :streamable_http
    @test s2.url == "https://mcp.example.test/mcp"
    @test s2.headers == Dict("Authorization" => "Bearer tok")
    @test s2.request_timeout_s == 20.0
    @test s2.tool_timeout_s == 60.0
    @test s2.enabled_tools == ["*"]
    @test s2.cache_tools == true

    # Validation catches invalid timeout, enabled_tools, cache_tools, env
    @test_throws ArgumentError make_mcp_servers(
        Dict{String,Any}(
            "profile" => Dict{String,Any}(
                "mcp" => Any[Dict{String,Any}(
                    "name" => "bad_timeout",
                    "command" => "echo",
                    "request_timeout_s" => 0,
                )],
            ),
        ),
    )
    @test_throws ArgumentError make_mcp_servers(
        Dict{String,Any}(
            "profile" => Dict{String,Any}(
                "mcp" => Any[Dict{String,Any}(
                    "name" => "bad_tool_timeout",
                    "command" => "echo",
                    "tool_timeout_s" => -5.0,
                )],
            ),
        ),
    )
    @test_throws ArgumentError make_mcp_servers(
        Dict{String,Any}(
            "profile" => Dict{String,Any}(
                "mcp" => Any[Dict{String,Any}(
                    "name" => "bad_enabled",
                    "command" => "echo",
                    "enabled_tools" => "read_file",
                )],
            ),
        ),
    )
    @test_throws ArgumentError make_mcp_servers(
        Dict{String,Any}(
            "profile" => Dict{String,Any}(
                "mcp" => Any[Dict{String,Any}(
                    "name" => "bad_enabled_empty",
                    "command" => "echo",
                    "enabled_tools" => Any[""],
                )],
            ),
        ),
    )
    @test_throws ArgumentError make_mcp_servers(
        Dict{String,Any}(
            "profile" => Dict{String,Any}(
                "mcp" => Any[Dict{String,Any}(
                    "name" => "bad_cache",
                    "command" => "echo",
                    "cache_tools" => "yes",
                )],
            ),
        ),
    )
    @test_throws ArgumentError make_mcp_servers(
        Dict{String,Any}(
            "profile" => Dict{String,Any}(
                "mcp" => Any[Dict{String,Any}(
                    "name" => "bad_env",
                    "command" => "echo",
                    "env" => Any["FOO=bar"],
                )],
            ),
        ),
    )
end

@testset "Issue #34: MCP stdio timeout leaves reader clean for subsequent calls" begin
    if Sys.which("python3") !== nothing
        cancel_log = joinpath(mktempdir(), "cancelled.log")
        server_script = """
import json, sys, threading, time

cancel_log = sys.argv[1]
write_lock = threading.Lock()

def send(obj):
    with write_lock:
        sys.stdout.write(json.dumps(obj) + "\\n")
        sys.stdout.flush()

def handle_slow(req_id, delay):
    time.sleep(delay)
    send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "late_slow_reply"}]}})

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    if method == "notifications/cancelled":
        with open(cancel_log, "a") as f:
            f.write(json.dumps(msg.get("params", {})) + "\\n")
        continue
    if req_id is None:
        continue
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": "2024-11-05", "capabilities": {}, "serverInfo": {"name": "py-stub", "version": "1.0"}}})
    elif method == "tools/list":
        send({"jsonrpc": "2.0", "id": req_id, "result": {"tools": [
            {"name": "slow_tool", "description": "slow", "inputSchema": {"type": "object", "properties": {"delay": {"type": "number"}}}},
            {"name": "echo_tool", "description": "echo", "inputSchema": {"type": "object", "properties": {"val": {"type": "string"}}}}
        ]}})
    elif method == "tools/call":
        params = msg.get("params", {})
        tname = params.get("name")
        targs = params.get("arguments", {})
        if tname == "slow_tool":
            threading.Thread(target=handle_slow, args=(req_id, float(targs.get("delay", 0.35))), daemon=True).start()
        elif tname == "echo_tool":
            val = targs.get("val", "")
            send({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": "echo:" + val}]}})
"""
        server = MCPServer(
            name = "pystdio",
            transport = :stdio,
            command = "python3",
            args = ["-u", "-c", server_script, cancel_log],
            request_timeout_s = 5.0,
            tool_timeout_s = 0.1,
        )
        client = Krill.MCP.connect(server)
        try
            # 1. Trigger a timeout on slow_tool (replies after 0.35s, timeout is 0.1s)
            @test_throws ErrorException Krill.MCP.call_tool(
                client,
                "slow_tool",
                Dict{String,Any}("delay" => 0.35);
                timeout_s = 0.1,
            )

            # 2. Immediately call echo_tool — must receive its own response, not hang or mismatch
            r1 = Krill.MCP.call_tool(client, "echo_tool", Dict{String,Any}("val" => "first"); timeout_s = 2.0)
            @test r1 == "echo:first"

            # 3. Wait for the late slow_tool response to arrive and be discarded cleanly
            sleep(0.45)

            # 4. Subsequent call must still receive its exact matching response
            r2 = Krill.MCP.call_tool(client, "echo_tool", Dict{String,Any}("val" => "second"); timeout_s = 2.0)
            @test r2 == "echo:second"

            # 5. Verify courtesy notifications/cancelled was sent to server on timeout
            @test isfile(cancel_log)
            @test !isempty(readlines(cancel_log))
        finally
            Krill.MCP.close!(client)
        end
    end
end

@testset "Issue #27: Spawned subagents receive parent MCP tools" begin
    MCPMod = Krill.MCP
    subagent_tool_names = Ref{Vector{String}}(String[])
    subagent_called_mcp = Ref(false)
    llm_call = Ref(0)

    mock_openai = function (method, url, headers, body)
        llm_call[] += 1
        payload = JSON3.read(String(body))
        names = String[]
        if haskey(payload, :tools)
            for item in payload[:tools]
                haskey(item, :name) && push!(names, String(item[:name]))
            end
        end
        subagent_tool_names[] = names
        if llm_call[] == 1
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "id" => "sub_resp_1",
                        "output" => Any[Dict(
                            "type" => "function_call",
                            "id" => "call_sub_mcp",
                            "name" => "mcp_sub_ping",
                            "arguments" => JSON3.write(Dict("x" => "hi")),
                        )],
                        "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                    ),
                ),
            )
        else
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "id" => "sub_resp_2",
                        "output_text" => "mcp done",
                        "usage" => Dict("input_tokens" => 10, "output_tokens" => 5),
                    ),
                ),
            )
        end
    end

    # Minimal in-process MCP client for subagent test
    mutable struct _SubTestMCPClient <: MCPMod.AbstractMCPClient
        server::MCPMod.MCPServer
        tools_cache::Union{Nothing,Vector{Dict{String,Any}}}
        lock::ReentrantLock
    end
    MCPMod._rpc(c::_SubTestMCPClient, method::String, params = nothing; timeout_s::Real = 5.0) =
        if method == "tools/list"
            Dict{String,Any}(
                "id" => 1,
                "result" => Dict{String,Any}(
                    "tools" => Any[Dict{String,Any}(
                        "name" => "ping",
                        "description" => "ping tool",
                        "inputSchema" => Dict{String,Any}(
                            "type" => "object",
                            "properties" => Dict{String,Any}("x" => Dict{String,Any}("type" => "string")),
                        ),
                    )],
                ),
            )
        elseif method == "tools/call"
            subagent_called_mcp[] = true
            Dict{String,Any}(
                "id" => 2,
                "result" => Dict{String,Any}(
                    "content" => Any[Dict{String,Any}("type" => "text", "text" => "pong")],
                ),
            )
        else
            Dict{String,Any}("id" => 0, "result" => Dict{String,Any}())
        end
    MCPMod.close!(::_SubTestMCPClient) = nothing

    server = MCPMod.MCPServer(name = "sub", command = "mock")
    tg_client = TelegramClient(
        "tok";
        base_url = "https://example.test/botTOK",
        request = (args...) -> HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[]))),
    )
    provider = OpenAIProvider(
        api_key = "test",
        base_url = "https://example.openai.test/v1",
        request = mock_openai,
        max_retries = 0,
    )

    rt = RuntimeState(
        TelegramChannel(tg_client; allow_from = ["*"]);
        workspace = mktempdir(),
        data_dir = mktempdir(),
        llm_provider = provider,
        llm_enable_subagents = true,
        llm_enable_cron = true,
        llm_enable_builtin_skills = false,
        llm_mcp_servers = MCPMod.MCPServer[server],
        llm_mcp_connect_fn = s -> _SubTestMCPClient(s, nothing, ReentrantLock()),
    )

    try
        @test rt.subagent_manager !== nothing
        spawn_subagent!(
            rt.subagent_manager,
            "call ping";
            origin_channel = :telegram,
            origin_session_key = "telegram:1",
            origin_chat_id = "1",
        )
        # Wait for subagent completion
        for _ in 1:100
            tasks = list_subagents(rt.subagent_manager)
            !isempty(tasks) && tasks[1].status !== :running && break
            sleep(0.05)
        end
        tasks = list_subagents(rt.subagent_manager)
        @test length(tasks) == 1
        @test tasks[1].status === :completed
        @test subagent_called_mcp[]
        @test "mcp_sub_ping" in subagent_tool_names[]
        # Subagent restrictions remain intact
        @test !("spawn" in subagent_tool_names[])
        @test !("cron_add" in subagent_tool_names[])
        @test !("message" in subagent_tool_names[])
    finally
        shutdown!(rt)
    end
end

@testset "Issue #34: MCPHTTPClient session & protocol negotiation" begin
    MCPMod = Krill.MCP
    server = MCPServer(
        name = "http_srv",
        transport = :streamable_http,
        url = "https://mcp.example.test/rpc",
        headers = Dict("Authorization" => "Bearer test-token"),
        request_timeout_s = 5.0,
        tool_timeout_s = 5.0,
    )

    recorded = Vector{NamedTuple{(:method, :headers, :body),Tuple{String,Dict{String,String},Dict{String,Any}}}}()
    init_count = Ref(0)
    next_mode = Ref(:normal)

    mock_http = function (verb, url, headers, body; kwargs...)
        @test verb == "POST"
        @test url == "https://mcp.example.test/rpc"
        hdr_map = Dict{String,String}(String(k) => String(v) for (k, v) in headers)
        parsed_body = Dict{String,Any}(string(k) => v for (k, v) in pairs(JSON3.read(String(body))))
        rpc_method = String(parsed_body["method"])
        push!(recorded, (method = rpc_method, headers = hdr_map, body = parsed_body))

        if rpc_method == "initialize"
            init_count[] += 1
            sid = init_count[] == 1 ? "sess-alpha-1" : "sess-beta-2"
            proto = init_count[] == 1 ? "2025-03-26" : "2025-06-18"
            resp_body = JSON3.write(
                Dict(
                    "jsonrpc" => "2.0",
                    "id" => parsed_body["id"],
                    "result" => Dict(
                        "protocolVersion" => proto,
                        "capabilities" => Dict(),
                        "serverInfo" => Dict("name" => "mock-http", "version" => "1.0"),
                    ),
                ),
            )
            return HTTP.Response(
                200,
                ["Content-Type" => "application/json", "mcp-session-id" => "  $(sid)  "],
                resp_body,
            )
        elseif rpc_method == "notifications/initialized"
            return HTTP.Response(202, ["Content-Type" => "application/json"], "")
        elseif rpc_method == "tools/list"
            if next_mode[] == :http_202
                return HTTP.Response(202, ["Content-Type" => "application/json"], "")
            elseif next_mode[] == :http_400_rpc
                err_body = JSON3.write(
                    Dict(
                        "jsonrpc" => "2.0",
                        "id" => parsed_body["id"],
                        "error" => Dict("code" => -32001, "message" => "Session expired"),
                    ),
                )
                return HTTP.Response(400, ["Content-Type" => "application/json"], err_body)
            elseif next_mode[] == :http_403_plain
                return HTTP.Response(403, ["Content-Type" => "text/plain"], "Forbidden")
            end
            resp_body = JSON3.write(
                Dict(
                    "jsonrpc" => "2.0",
                    "id" => parsed_body["id"],
                    "result" => Dict(
                        "tools" => Any[
                            Dict(
                            "name" => "greet",
                            "description" => "Greet user",
                            "inputSchema" => Dict("type" => "object"),
                        ),
                        ],
                    ),
                ),
            )
            return HTTP.Response(200, ["Content-Type" => "application/json"], resp_body)
        elseif rpc_method == "tools/call"
            resp_body = JSON3.write(
                Dict(
                    "jsonrpc" => "2.0",
                    "id" => parsed_body["id"],
                    "result" => Dict("content" => Any[Dict("type" => "text", "text" => "hello-http")]),
                ),
            )
            return HTTP.Response(200, ["Content-Type" => "application/json"], resp_body)
        end
        error("Unexpected RPC method: $(rpc_method)")
    end

    client = MCPMod.MCPHTTPClient(server, :streamable_http; http_request = mock_http)

    # Helper unit checks
    @test MCPMod._header_lookup_ci(["X-Foo" => "bar", "MCP-Session-Id" => "s1"], "mcp-session-id") == "s1"
    @test MCPMod._header_lookup_ci(["X-Foo" => "bar"], "mcp-session-id") === nothing
    initial_headers = Dict(MCPMod._http_headers_for_client(client))
    @test !haskey(initial_headers, "MCP-Session-Id")
    @test !haskey(initial_headers, "MCP-Protocol-Version")
    @test initial_headers["Authorization"] == "Bearer test-token"

    # 1. Connect captures session ID (trimmed, case-insensitive) and negotiated protocol version
    MCPMod.connect!(client)
    @test client.session_id == "sess-alpha-1"
    @test client.protocol_version == "2025-03-26"
    @test length(recorded) == 2
    # initialize request must NOT carry session/protocol headers
    @test recorded[1].method == "initialize"
    @test !haskey(recorded[1].headers, "MCP-Session-Id")
    @test !haskey(recorded[1].headers, "MCP-Protocol-Version")
    @test recorded[1].headers["Authorization"] == "Bearer test-token"
    # notifications/initialized MUST carry captured session ID and protocol version
    @test recorded[2].method == "notifications/initialized"
    @test recorded[2].headers["MCP-Session-Id"] == "sess-alpha-1"
    @test recorded[2].headers["MCP-Protocol-Version"] == "2025-03-26"

    # 2. Subsequent requests carry negotiated headers
    tools = MCPMod.list_tools(client)
    @test length(tools) == 1
    @test tools[1]["name"] == "greet"
    @test client.tools_cache !== nothing
    @test recorded[3].method == "tools/list"
    @test recorded[3].headers["MCP-Session-Id"] == "sess-alpha-1"
    @test recorded[3].headers["MCP-Protocol-Version"] == "2025-03-26"

    out = MCPMod.call_tool(client, "greet", Dict{String,Any}())
    @test out == "hello-http"
    @test recorded[4].method == "tools/call"
    @test recorded[4].headers["MCP-Session-Id"] == "sess-alpha-1"
    @test recorded[4].headers["MCP-Protocol-Version"] == "2025-03-26"

    # 3. HTTP 202 for JSON-RPC requests is rejected
    client.tools_cache = nothing
    next_mode[] = :http_202
    @test_throws ErrorException MCPMod.list_tools(client)

    # 4. HTTP >= 400 JSON-RPC error body surfaces structured RPC error; plain text surfaces HTTP status
    client.tools_cache = nothing
    next_mode[] = :http_400_rpc
    err_rpc = try
        MCPMod.list_tools(client)
        nothing
    catch e
        sprint(showerror, e)
    end
    @test err_rpc !== nothing
    @test occursin("-32001", err_rpc)
    @test occursin("Session expired", err_rpc)

    client.tools_cache = nothing
    next_mode[] = :http_403_plain
    err_plain = try
        MCPMod.list_tools(client)
        nothing
    catch e
        sprint(showerror, e)
    end
    @test err_plain !== nothing
    @test occursin("403", err_plain)
    @test occursin("Forbidden", err_plain)

    # 5. reconnect! clears stale session_id, protocol_version, and tools_cache before re-initializing
    next_mode[] = :normal
    MCPMod.list_tools(client)
    @test client.tools_cache !== nothing
    empty!(recorded)
    MCPMod.reconnect!(client)
    @test client.tools_cache === nothing
    @test client.session_id == "sess-beta-2"
    @test client.protocol_version == "2025-06-18"
    @test recorded[1].method == "initialize"
    @test !haskey(recorded[1].headers, "MCP-Session-Id")
    @test !haskey(recorded[1].headers, "MCP-Protocol-Version")
    @test recorded[2].method == "notifications/initialized"
    @test recorded[2].headers["MCP-Session-Id"] == "sess-beta-2"
    @test recorded[2].headers["MCP-Protocol-Version"] == "2025-06-18"

    # 6. close! clears session state
    MCPMod.close!(client)
    @test client.session_id === nothing
    @test client.protocol_version === nothing
    @test client.tools_cache === nothing
end

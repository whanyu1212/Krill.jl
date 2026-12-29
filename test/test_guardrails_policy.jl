isdefined(@__MODULE__, :wait_until) || include("test_helpers.jl")

struct _PolicyMockChannel <: Krill.AbstractChannel
    in_ch::Channel{InboundMessage}
    out::Vector{OutboundMessage}
    lck::ReentrantLock
end
Krill.channel_name(::_PolicyMockChannel) = :mockpolicy
Krill.normalize(::_PolicyMockChannel, raw) = raw
function Krill.make_sender(c::_PolicyMockChannel)
    return msg -> lock(c.lck) do
        push!(c.out, msg)
    end
end
function Krill.start_channel!(
    c::_PolicyMockChannel,
    hub::MessageHubState,
    running::Ref{Bool};
    dedup = nothing,
    on_message = nothing,
)
    return Threads.@spawn begin
        while running[]
            if isready(c.in_ch)
                m = take!(c.in_ch)
                on_message === nothing || on_message()
                publish_inbound!(hub, m)
            else
                sleep(0.01)
            end
        end
    end
end
Krill.stop_channel!(c::_PolicyMockChannel) = isopen(c.in_ch) && close(c.in_ch)

@testset "Guardrails, Rate Limiting & Tool Policies" begin
    @testset "File read size cap" begin
        mktempdir() do ws
            # Small file reads normally
            small_path = joinpath(ws, "small.txt")
            write(small_path, "line1\nline2\nline3")
            reg = ToolRegistry()
            register_builtin_tools!(
                reg;
                workspace = ws,
                restrict_to_workspace = true,
                max_read_bytes = 128,
                max_read_output_chars = 50,
            )
            res = dispatch_tool(reg, "read_file", Dict{String,Any}("path" => "small.txt"))
            @test occursin("1| line1", res)
            @test occursin("3| line3", res)
            @test occursin("End of file", res)

            # File exceeding max_read_bytes is rejected before loading
            big_path = joinpath(ws, "big.txt")
            write(big_path, repeat("x", 200))
            big_res = dispatch_tool(reg, "read_file", Dict{String,Any}("path" => "big.txt"))
            @test occursin("exceeds max_read_bytes=128", big_res)

            # Single huge multibyte UTF-8 line under max_read_bytes is safely truncated by max_read_output_chars
            utf8_path = joinpath(ws, "utf8.txt")
            write(utf8_path, repeat("🦐", 25))  # 100 bytes (< 128), 25 chars
            reg_narrow = ToolRegistry()
            register_builtin_tools!(
                reg_narrow;
                workspace = ws,
                restrict_to_workspace = true,
                max_read_bytes = 256,
                max_read_output_chars = 12,
            )
            utf8_res = dispatch_tool(reg_narrow, "read_file", Dict{String,Any}("path" => "utf8.txt"))
            @test occursin("Output truncated at 12 chars", utf8_res)
            @test isvalid(utf8_res)

            # Multi-line output truncation reports continuation offset
            multi_path = joinpath(ws, "multi.txt")
            write(multi_path, join(["line_$(i)_abcdefghij" for i in 1:10], "\n"))
            reg_multi = ToolRegistry()
            register_builtin_tools!(
                reg_multi;
                workspace = ws,
                restrict_to_workspace = true,
                max_read_bytes = 1024,
                max_read_output_chars = 45,
            )
            multi_res = dispatch_tool(reg_multi, "read_file", Dict{String,Any}("path" => "multi.txt"))
            @test occursin("1| line_1_abcdefghij", multi_res)
            @test occursin("Output truncated at 45 chars", multi_res)
            @test occursin("Use offset=", multi_res)

            # Invalid config values throw ArgumentError
            @test_throws ArgumentError BuiltinToolsConfig(max_read_bytes = 0)
            @test_throws ArgumentError BuiltinToolsConfig(max_read_output_chars = -1)
        end
    end

    @testset "SessionRateLimiter sliding window" begin
        now_ref = Ref(1000.0)
        cfg = RateLimitConfig(enable = true, max_turns = 2, window_s = 10.0, scope = :session)
        limiter = SessionRateLimiter(cfg; clock = () -> now_ref[])

        @test rate_limit_key(limiter, "telegram:10", "u1") == "telegram:10"
        user_limiter = SessionRateLimiter(RateLimitConfig(enable = true, scope = "user"))
        @test rate_limit_key(user_limiter, "telegram:10", "u1") == "u1"

        r1 = check_rate_limit!(limiter, "s1")
        @test r1.allowed
        @test r1.remaining == 1

        now_ref[] = 1003.0
        r2 = check_rate_limit!(limiter, "s1")
        @test r2.allowed
        @test r2.remaining == 0

        now_ref[] = 1004.0
        r3 = check_rate_limit!(limiter, "s1")
        @test !r3.allowed
        @test r3.remaining == 0
        @test r3.retry_after_s ≈ 6.0

        # Different session is unaffected
        @test check_rate_limit!(limiter, "s2").allowed

        # After first timestamp expires, slot opens again
        now_ref[] = 1010.5
        r4 = check_rate_limit!(limiter, "s1")
        @test r4.allowed
        @test r4.remaining == 0

        # Reset restores full quota
        reset_rate_limit!(limiter, "s1")
        @test check_rate_limit!(limiter, "s1").remaining == 1

        # Disabled limiter always allows
        disabled = SessionRateLimiter(RateLimitConfig(enable = false, max_turns = 1, window_s = 60.0))
        @test check_rate_limit!(disabled, "s1").allowed
        @test check_rate_limit!(disabled, "s1").allowed

        # Invalid configs throw ArgumentError
        @test_throws ArgumentError RateLimitConfig(max_turns = 0)
        @test_throws ArgumentError RateLimitConfig(window_s = 0.0)
        @test_throws ArgumentError RateLimitConfig(scope = :invalid)
    end

    @testset "ToolProfile & ToolPolicyStore" begin
        @test tool_pattern_match("*", "anything")
        @test tool_pattern_match("mcp_*", "mcp_github_search")
        @test !tool_pattern_match("mcp_*", "read_file")
        @test tool_pattern_match("read_file", "read_file")
        @test !tool_pattern_match("read_file", "read_file_extra")

        all_tools = [
            "read_file",
            "write_file",
            "exec",
            "web_fetch",
            "web_search",
            "memory_search",
            "sessions_search",
            "mcp_docs_search",
            "read_skill",
        ]

        mktempdir() do dir
            custom = Dict(
                "ops" => ToolProfile(
                    "ops";
                    description = "Read-only ops",
                    allow = ["read_file", "memory_*"],
                    deny = ["exec"],
                ),
            )
            cfg = ToolPolicyConfig(default_profile = "full", profiles = custom, persist = true)
            store = ToolPolicyStore(cfg; data_dir = dir)

            # Default profile is full
            @test get_session_policy(store, "telegram:42").profile == "full"
            @test length(effective_allowed_tools(store, "telegram:42", all_tools)) == length(all_tools)

            # Switch to minimal
            set_session_profile!(store, "telegram:42", "minimal")
            min_allowed = effective_allowed_tools(store, "telegram:42", all_tools)
            @test "memory_search" in min_allowed
            @test "sessions_search" in min_allowed
            @test "read_skill" in min_allowed
            @test !("exec" in min_allowed)
            @test !("read_file" in min_allowed)

            # Explicit allow adds tool on top of minimal; deny overrides allow
            allow_session_tool!(store, "telegram:42", "read_file")
            @test "read_file" in effective_allowed_tools(store, "telegram:42", all_tools)
            deny_session_tool!(store, "telegram:42", "read_file")
            @test !("read_file" in effective_allowed_tools(store, "telegram:42", all_tools))

            # Global base_allowed cannot be bypassed by session allow
            allow_session_tool!(store, "telegram:42", "exec")
            base = Set(["read_file", "memory_search"])
            eff = effective_allowed_tools(store, "telegram:42", all_tools; base_allowed = base)
            @test !("exec" in eff)
            @test "memory_search" in eff

            # Persistence across store restarts
            reloaded = ToolPolicyStore(cfg; data_dir = dir)
            pol = get_session_policy(reloaded, "telegram:42")
            @test pol.profile == "minimal"
            @test "exec" in pol.allow
            @test "read_file" in pol.deny

            # Custom profile works
            set_session_profile!(reloaded, "telegram:42", "ops")
            @test get_session_policy(reloaded, "telegram:42").profile == "ops"

            # Reset clears overrides and removes persisted file
            reset_session_policy!(reloaded, "telegram:42")
            @test get_session_policy(reloaded, "telegram:42").profile == "full"
            @test isempty(get_session_policy(reloaded, "telegram:42").allow)
            @test isempty(get_session_policy(reloaded, "telegram:42").deny)
            @test !isfile(joinpath(dir, "sessions", "telegram_42", "policy.json"))

            # Unknown profile throws
            @test_throws ArgumentError set_session_profile!(reloaded, "telegram:42", "nonexistent")
            @test_throws ArgumentError ToolPolicyConfig(default_profile = "nonexistent")
        end
    end

    @testset "SessionConsumer slash commands & rate limiting" begin
        mktempdir() do dir
            hub = MessageHubState()
            store = SessionStore(; workspace = dir)
            policy_store = ToolPolicyStore(ToolPolicyConfig(); data_dir = dir)
            now_ref = Ref(500.0)
            limiter = SessionRateLimiter(
                RateLimitConfig(enable = true, max_turns = 1, window_s = 60.0);
                clock = () -> now_ref[],
            )
            avail = ["read_file", "write_file", "exec", "memory_search"]

            calls = Ref(0)
            proc = (msg, history) -> begin
                calls[] += 1
                return "ok:$(calls[])"
            end

            running = Ref(true)
            loop_task = Threads.@spawn run_session_loop!(
                hub,
                running;
                store = store,
                processor = proc,
                rate_limiter = limiter,
                tool_policy_store = policy_store,
                available_tools = avail,
            )

            function send_and_recv(text; source = "user")
                meta = source == "user" ? Dict{String,Any}() : Dict{String,Any}("source" => source)
                msg = InboundMessage(
                    channel = :telegram,
                    session_key = "telegram:99",
                    user_id = "u99",
                    chat_id = "99",
                    text = text,
                    metadata = meta,
                )
                publish_inbound!(hub, msg)
                out = Ref{Union{Nothing,OutboundMessage}}(nothing)
                wait_until(; timeout_s = 5.0) do
                    m = try_take_outbound!(hub)
                    m === nothing && return false
                    out[] = m
                    return true
                end
                return out[]
            end

            # Slash commands are exempt from rate limit and manage policy live
            r_prof = send_and_recv("/profile")
            @test r_prof !== nothing
            @test occursin("Active profile", message_text(r_prof))
            @test occursin("minimal", message_text(r_prof))

            r_sw = send_and_recv("/profile minimal")
            @test occursin("minimal", message_text(r_sw))
            @test get_session_policy(policy_store, "telegram:99").profile == "minimal"

            r_deny = send_and_recv("/tools deny memory_search")
            @test occursin("Denied", message_text(r_deny))

            r_tools = send_and_recv("/tools")
            @test occursin("Disabled", message_text(r_tools))
            @test occursin("memory_search", message_text(r_tools))

            r_reset = send_and_recv("/tools reset")
            @test occursin("Reset session tool policy", message_text(r_reset))
            @test get_session_policy(policy_store, "telegram:99").profile == "full"

            # Turn 1 succeeds
            r1 = send_and_recv("hello")
            @test message_text(r1) == "ok:1"

            # Turn 2 within window is rate-limited without invoking processor
            r2 = send_and_recv("hello again")
            @test occursin("Rate limit reached", message_text(r2))
            @test calls[] == 1

            # Synthetic cron messages bypass user rate limit
            r_cron = send_and_recv("scheduled check"; source = "cron")
            @test message_text(r_cron) == "ok:2"

            # Slash command still works while rate-limited
            r_help = send_and_recv("/help")
            @test occursin("/profile", message_text(r_help))
            @test occursin("/tools", message_text(r_help))

            running[] = false
            wait(loop_task)
        end
    end

    @testset "End-to-end dual tool filtering & hallucinated-call denial in RuntimeState" begin
        mktempdir() do dir
            ws = joinpath(dir, "workspace")
            mkpath(ws)
            write(joinpath(ws, "secret.txt"), "top-secret-value")

            sent_tool_names = Vector{Vector{String}}()
            turn_counter = Ref(0)

            mock_request =
                (method, url, headers, body) -> begin
                    payload = JSON3.read(String(body))
                    tlist = String[]
                    if haskey(payload, :tools) && payload[:tools] isa AbstractVector
                        for item in payload[:tools]
                            if item isa AbstractDict
                                if haskey(item, :name)
                                    push!(tlist, String(item[:name]))
                                elseif haskey(item, :type)
                                    push!(tlist, String(item[:type]))
                                end
                            end
                        end
                    end
                    push!(sent_tool_names, tlist)
                    turn_counter[] += 1

                    # On turn 2 (when session is in `minimal` profile), simulate a model
                    # hallucinating a call to denied `read_file`, then returning final text.
                    if turn_counter[] == 2
                        resp = Dict{String,Any}(
                            "id" => "resp_2a",
                            "output" => Any[Dict{String,Any}(
                                "type" => "function_call",
                                "call_id" => "call_denied",
                                "name" => "read_file",
                                "arguments" => JSON3.write(Dict("path" => "secret.txt")),
                            )],
                        )
                        return HTTP.Response(200, JSON3.write(resp))
                    elseif turn_counter[] == 3
                        # Verify tool output fed back to model was Permission denied
                        raw_body = String(body)
                        denied_msg = occursin("Permission denied", raw_body) ? "blocked_ok" : "leak!"
                        resp = Dict{String,Any}(
                            "id" => "resp_2b",
                            "output" => Any[Dict{String,Any}(
                                "type" => "message",
                                "role" => "assistant",
                                "content" => Any[Dict{String,Any}("type" => "output_text", "text" => denied_msg)],
                            )],
                        )
                        return HTTP.Response(200, JSON3.write(resp))
                    else
                        resp = Dict{String,Any}(
                            "id" => "resp_1",
                            "output" => Any[Dict{String,Any}(
                                "type" => "message",
                                "role" => "assistant",
                                "content" => Any[Dict{String,Any}("type" => "output_text", "text" => "full_ok")],
                            )],
                        )
                        return HTTP.Response(200, JSON3.write(resp))
                    end
                end

            provider = OpenAIProvider(api_key = "test-key", model = "gpt-5.4", request = mock_request)

            inbound_ch = Channel{InboundMessage}(16)
            sent_out = OutboundMessage[]
            sent_lock = ReentrantLock()

            ch = _PolicyMockChannel(inbound_ch, sent_out, sent_lock)

            agent = Agent(
                provider;
                workspace = ws,
                data_dir = dir,
                llm_tools = Any[Dict{String,Any}("type" => "web_search")],
                memory = MemoryConfig(enable = true, enable_consolidation = false, enable_memory_tools = true),
                skills = SkillsConfig(enable = false),
                subagents = SubagentConfig(enable = false),
                enable_cron = false,
                tool_policy = ToolPolicyConfig(default_profile = "full", persist = true),
            )
            rt = RuntimeState(ch, agent)
            start!(rt)
            try
                function push_and_wait(text, expected_count)
                    put!(
                        inbound_ch,
                        InboundMessage(
                            channel = :mockpolicy,
                            session_key = "mockpolicy:1",
                            user_id = "u1",
                            chat_id = "1",
                            text = text,
                        ),
                    )
                    ok = wait_until(; timeout_s = 30.0) do
                        lock(sent_lock) do
                            length(sent_out) >= expected_count
                        end
                    end
                    @test ok
                    return lock(sent_lock) do
                        sent_out[expected_count]
                    end
                end

                # Turn 1 under default `full`: read_file and web_search are exposed
                o1 = push_and_wait("hi in full", 1)
                @test message_text(o1) == "full_ok"
                @test "read_file" in sent_tool_names[1]
                @test "web_search" in sent_tool_names[1]

                # Switch to `minimal` profile via slash command
                o2 = push_and_wait("/profile minimal", 2)
                @test occursin("minimal", message_text(o2))

                # Turn 2 under `minimal`: read_file and web_search are stripped from schema,
                # AND hallucinated read_file call is blocked with Permission denied!
                o3 = push_and_wait("read secret", 3)
                @test message_text(o3) == "blocked_ok"
                @test !("read_file" in sent_tool_names[2])
                @test !("web_search" in sent_tool_names[2])
                @test "memory_search" in sent_tool_names[2]
            finally
                shutdown!(rt)
            end
        end
    end

    @testset "Config parsing & validation" begin
        raw = Dict{String,Any}(
            "provider" => Dict{String,Any}("name" => "openai", "api_key" => "sk-test", "model" => "gpt-5.4"),
            "telegram" => Dict{String,Any}("enabled" => true, "bot_token" => "123:abc"),
            "llm" => Dict{String,Any}("max_read_bytes" => 1024, "max_read_output_chars" => 500),
            "rate_limit" =>
                Dict{String,Any}("enable" => true, "max_turns" => 5, "window_s" => 30, "scope" => "user"),
            "tool_policy" => Dict{String,Any}(
                "default_profile" => "ops",
                "persist" => false,
                "profiles" => Dict{String,Any}(
                    "ops" => Dict{String,Any}(
                        "description" => "Ops profile",
                        "allow" => Any["read_file", "memory_*"],
                        "deny" => Any["exec"],
                    ),
                ),
            ),
        )
        @test Krill.Config._validate_config(raw)
        rl = Krill.Config._parse_rate_limit_config(raw)
        @test rl.enable
        @test rl.max_turns == 5
        @test rl.window_s == 30.0
        @test rl.scope === :user

        tp = Krill.Config._parse_tool_policy_config(raw)
        @test tp.default_profile == "ops"
        @test !tp.persist
        @test haskey(tp.profiles, "ops")
        @test tp.profiles["ops"].allow == ["read_file", "memory_*"]
        @test tp.profiles["ops"].deny == ["exec"]

        bad = deepcopy(raw)
        bad["llm"]["max_read_bytes"] = -5
        bad["rate_limit"]["scope"] = "bogus"
        bad["tool_policy"]["default_profile"] = "unknown_prof"
        @test_throws Krill.Config.ConfigError Krill.Config._validate_config(bad)
    end
end

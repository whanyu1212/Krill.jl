using Base64

function _make_test_jwt(payload::Dict{String,Any})
    b64url(s) = replace(rstrip(base64encode(s), '='), '+' => '-', '/' => '_')
    hdr = b64url(JSON3.write(Dict("alg" => "RS256", "typ" => "JWT")))
    body = b64url(JSON3.write(payload))
    return "$(hdr).$(body).sig"
end

@testset "OpenAICompatProvider (xAI / Ollama / generic Chat Completions)" begin
    @testset "constructor validation and header construction" begin
        @test_throws ArgumentError OpenAICompatProvider(base_url = "", model = "grok-4")
        @test_throws ArgumentError OpenAICompatProvider(base_url = "https://api.x.ai/v1", model = "")
        @test_throws ArgumentError OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            max_retries = -1,
        )

        # Unauthenticated local server (e.g. Ollama) omits Authorization header
        local_p = OpenAICompatProvider(
            base_url = "http://localhost:11434/v1/",
            model = "llama3.3",
            headers = Dict("X-Custom" => "ok"),
        )
        @test local_p.base_url == "http://localhost:11434/v1"
        hdrs = Dict(Krill.LLM._api_headers(local_p))
        @test !haskey(hdrs, "Authorization")
        @test hdrs["X-Custom"] == "ok"

        # Authenticated endpoint (e.g. xAI) sends Bearer token
        xai_p = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-test-key",
        )
        xai_hdrs = Dict(Krill.LLM._api_headers(xai_p))
        @test xai_hdrs["Authorization"] == "Bearer xai-test-key"
    end

    @testset "tool schema conversion, extra_body merge, and Chat Completions tool loop" begin
        calls = Any[]
        headers_seen = Any[]
        call_no = Ref(0)

        mock_request = function (method, url, headers, body)
            call_no[] += 1
            push!(headers_seen, Dict(headers))
            payload = JSON3.read(String(body))
            push!(calls, (method = method, url = url, payload = payload))

            if call_no[] == 1
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "chatcmpl_xai_1",
                            "choices" => Any[
                                Dict(
                                "index" => 0,
                                "message" => Dict(
                                    "role" => "assistant",
                                    "content" => nothing,
                                    "tool_calls" => Any[
                                        Dict(
                                        "id" => "call_add_1",
                                        "type" => "function",
                                        "function" => Dict(
                                            "name" => "add_nums",
                                            "arguments" => JSON3.write(Dict("a" => 7, "b" => 5)),
                                        ),
                                    ),
                                    ],
                                ),
                            ),
                            ],
                            "usage" => Dict("prompt_tokens" => 20, "completion_tokens" => 8, "total_tokens" => 28),
                        ),
                    ),
                )
            else
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "chatcmpl_xai_2",
                            "choices" => Any[
                                Dict(
                                "index" => 0,
                                "message" => Dict("role" => "assistant", "content" => "The sum is 12."),
                            ),
                            ],
                            "usage" => Dict("prompt_tokens" => 35, "completion_tokens" => 6, "total_tokens" => 41),
                        ),
                    ),
                )
            end
        end

        provider = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-secret",
            extra_body = Dict("search_parameters" => Dict("mode" => "auto")),
            headers = Dict("X-Client" => "Krill"),
            request = mock_request,
            max_retries = 0,
        )

        add_tool = ToolDef(
            name = "add_nums",
            description = "Add two integers",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "a" => Dict{String,Any}("type" => "integer"),
                    "b" => Dict{String,Any}("type" => "integer"),
                ),
                "required" => Any["a", "b"],
            ),
            execute = args -> Int(args["a"]) + Int(args["b"]),
        )

        # Include a non-function provider builtin alongside ToolDef — must be filtered out
        processor = make_llm_processor(
            provider;
            system_prompt = "Be brief.",
            tools = Any[Dict("type" => "web_search"), add_tool],
            tool_choice = Dict("type" => "function", "name" => "add_nums"),
            max_tool_iterations = 4,
        )

        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:xai",
            user_id = "u1",
            chat_id = "c1",
            text = "What is 7 + 5?",
        )

        res = processor(msg, TurnRecord[])
        @test res.text == "The sum is 12."
        @test length(calls) == 2

        # Verify first request shape
        p1 = calls[1].payload
        @test calls[1].url == "https://api.x.ai/v1/chat/completions"
        @test headers_seen[1]["Authorization"] == "Bearer xai-secret"
        @test headers_seen[1]["X-Client"] == "Krill"
        @test p1[:model] == "grok-4"
        @test p1[:search_parameters][:mode] == "auto"
        @test length(p1[:tools]) == 1
        @test p1[:tools][1][:type] == "function"
        @test p1[:tools][1][:function][:name] == "add_nums"
        @test p1[:tool_choice][:function][:name] == "add_nums"
        @test p1[:messages][1][:role] == "system"
        @test p1[:messages][2][:role] == "user"
        @test p1[:messages][2][:content] == "What is 7 + 5?"

        # Verify second request uses proper assistant.tool_calls + role="tool" continuation
        p2 = calls[2].payload
        @test length(p2[:messages]) == 4
        @test p2[:messages][3][:role] == "assistant"
        @test p2[:messages][3][:tool_calls][1][:id] == "call_add_1"
        @test p2[:messages][3][:tool_calls][1][:function][:name] == "add_nums"
        @test p2[:messages][4][:role] == "tool"
        @test p2[:messages][4][:tool_call_id] == "call_add_1"
        @test p2[:messages][4][:content] == "12"
    end

    @testset "HTTP retry logging handles OpenAIAPIError fields cleanly" begin
        attempts = Ref(0)
        mock_request = function (method, url, headers, body)
            attempts[] += 1
            if attempts[] == 1
                return HTTP.Response(429, JSON3.write(Dict("error" => Dict("message" => "Rate limited"))))
            end
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "id" => "chatcmpl_retry_ok",
                        "choices" => Any[Dict("message" => Dict("role" => "assistant", "content" => "recovered"))],
                    ),
                ),
            )
        end

        provider = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "k",
            request = mock_request,
            max_retries = 1,
            retry_base_seconds = 0.01,
        )
        resp = chat_completion(provider, "hello")
        @test attempts[] == 2
        @test resp.text == "recovered"
    end
end

@testset "CodexProvider (ChatGPT OAuth subscription)" begin
    @testset "auth.json loading, JWT account_id extraction, and validation" begin
        mktempdir() do dir
            missing_path = joinpath(dir, "nope.json")
            @test_throws ArgumentError load_codex_auth(missing_path)

            # auth.json with only OPENAI_API_KEY and no OAuth tokens must be rejected
            apikey_only = joinpath(dir, "apikey_only.json")
            write(apikey_only, JSON3.write(Dict("OPENAI_API_KEY" => "sk-live-123")))
            @test_throws ArgumentError load_codex_auth(apikey_only)

            # auth.json with JWT account_id claim fallback
            jwt_tok = _make_test_jwt(
                Dict{String,Any}(
                    "exp" => floor(Int, time()) + 3600,
                    "https://api.openai.com/auth" => Dict{String,Any}("chatgpt_account_id" => "acct_jwt_99"),
                ),
            )
            auth_file = joinpath(dir, "auth.json")
            write(
                auth_file,
                JSON3.write(
                    Dict(
                        "auth_mode" => "chatgpt",
                        "OPENAI_API_KEY" => nothing,
                        "tokens" => Dict("access_token" => jwt_tok, "refresh_token" => "rt_abc"),
                    ),
                ),
            )

            auth = load_codex_auth(auth_file)
            @test auth.access_token == jwt_tok
            @test auth.refresh_token == "rt_abc"
            @test auth.account_id == "acct_jwt_99"

            # Explicit account_id in auth.json takes precedence over JWT
            auth_file2 = joinpath(dir, "auth2.json")
            write(
                auth_file2,
                JSON3.write(
                    Dict(
                        "tokens" => Dict(
                            "access_token" => jwt_tok,
                            "refresh_token" => "rt_abc",
                            "account_id" => "acct_explicit_1",
                        ),
                    ),
                ),
            )
            p = CodexProvider(auth_path = auth_file2)
            @test p.account_id == "acct_explicit_1"
            @test p.base_url == "https://chatgpt.com/backend-api/codex"
        end
    end

    @testset "Codex wire protocol & SSE stream edge cases" begin
        captured_req = Dict{String,Any}()
        sse_body = Ref("")

        mock_request = function (method, url, headers, body)
            captured_req["method"] = method
            captured_req["url"] = url
            captured_req["headers"] = Dict(headers)
            captured_req["payload"] = JSON3.read(String(body))
            return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_body[])
        end

        valid_jwt = _make_test_jwt(Dict{String,Any}("exp" => floor(Int, time()) + 3600))
        provider = CodexProvider(
            access_token = valid_jwt,
            account_id = "acct_codex_42",
            model = "gpt-5.4",
            request = mock_request,
            max_retries = 0,
        )

        # Case 1: Standard SSE + verify store=false, stream=true, array input, non-empty instructions, omitted fields
        sse_body[] =
            join(
                [
                    "event: response.created\ndata: " *
                    JSON3.write(Dict("type" => "response.created", "response" => Dict("id" => "resp_c1"))),
                    "event: response.output_text.delta\ndata: " *
                    JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "Hello ")),
                    "event: response.output_text.delta\ndata: " *
                    JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "Codex!")),
                    "event: response.completed\ndata: " * JSON3.write(
                        Dict(
                            "type" => "response.completed",
                            "response" => Dict(
                                "id" => "resp_c1",
                                "output" => Any[], # Empty output array (OpenHands #2797) -> must backfill from deltas!
                                "usage" => Dict("input_tokens" => 12, "output_tokens" => 4, "total_tokens" => 16),
                            ),
                        ),
                    ),
                ],
                "\n\n",
            ) * "\n\n"

        r1 = chat_completion(
            provider,
            "ping";
            instructions = nothing,
            include = Any["web_search_call.action.sources"],
            max_output_tokens = 100,
            temperature = 0.5,
            previous_response_id = "resp_old",
            stream = false,
        )
        @test r1.text == "Hello Codex!"
        @test r1.response_id == "resp_c1"
        @test r1.usage !== nothing && r1.usage.total_tokens == 16
        @test captured_req["url"] == "https://chatgpt.com/backend-api/codex/responses"
        @test captured_req["headers"]["Authorization"] == "Bearer $(valid_jwt)"
        @test captured_req["headers"]["ChatGPT-Account-Id"] == "acct_codex_42"
        @test captured_req["headers"]["Accept"] == "text/event-stream"
        pl = captured_req["payload"]
        @test pl[:store] === false
        @test pl[:stream] === true
        @test !isempty(String(pl[:instructions]))
        @test pl[:input] isa AbstractVector
        @test !haskey(pl, :include)
        @test !haskey(pl, :previous_response_id)
        @test !haskey(pl, :max_output_tokens)
        @test !haskey(pl, :temperature)

        # Case 2: Stream ends after output_item.done WITHOUT response.completed (Hermes #32908)
        # AND function_call arguments emitted only in .done without deltas (LiteLLM #27144)
        sse_body[] =
            join(
                [
                    "data: " * JSON3.write(Dict("type" => "response.created", "response" => Dict("id" => "resp_c2"))),
                    "data: " * JSON3.write(
                        Dict(
                            "type" => "response.output_item.added",
                            "output_index" => 0,
                            "item" => Dict(
                                "type" => "function_call",
                                "call_id" => "call_spark_1",
                                "name" => "lookup",
                                "arguments" => "",
                            ),
                        ),
                    ),
                    "data: " * JSON3.write(
                        Dict(
                            "type" => "response.function_call_arguments.done",
                            "output_index" => 0,
                            "arguments" => JSON3.write(Dict("q" => "julia")),
                        ),
                    ),
                    "data: " * JSON3.write(
                        Dict(
                            "type" => "response.output_item.done",
                            "output_index" => 0,
                            "item" => Dict(
                                "type" => "function_call",
                                "call_id" => "call_spark_1",
                                "name" => "lookup",
                                "arguments" => "",
                            ),
                        ),
                    ),
                ],
                "\n\n",
            ) * "\n\n"

        r2 = chat_completion(provider, "search julia")
        @test r2.response_id == "resp_c2"
        @test length(r2.tool_calls) == 1
        @test r2.tool_calls[1].id == "call_spark_1"
        @test r2.tool_calls[1].name == "lookup"
        @test r2.tool_calls[1].arguments["q"] == "julia"

        # Case 3: response.failed SSE event raises OpenAIAPIError
        sse_body[] =
            "data: " *
            JSON3.write(
                Dict("type" => "response.failed", "response" => Dict("error" => Dict("message" => "quota exceeded"))),
            ) * "\n\n"
        @test_throws OpenAIAPIError chat_completion(provider, "fail")

        # Case 4: Truncated stream ending after output_item.added + partial delta (no .done / output_item.done)
        # must NOT execute an incomplete tool call; raises retriable OpenAIAPIError instead.
        sse_body[] =
            join(
                [
                    "data: " *
                    JSON3.write(Dict("type" => "response.created", "response" => Dict("id" => "resp_trunc"))),
                    "data: " * JSON3.write(
                        Dict(
                            "type" => "response.output_item.added",
                            "output_index" => 0,
                            "item" => Dict(
                                "type" => "function_call",
                                "call_id" => "call_trunc_1",
                                "name" => "delete_file",
                                "arguments" => "",
                            ),
                        ),
                    ),
                    "data: " * JSON3.write(
                        Dict(
                            "type" => "response.function_call_arguments.delta",
                            "output_index" => 0,
                            "delta" => "{\"path\":\"/tmp/par",
                        ),
                    ),
                ],
                "\n\n",
            ) * "\n\n"
        trunc_err = try
            chat_completion(provider, "truncated")
            nothing
        catch e
            e
        end
        @test trunc_err isa OpenAIAPIError
        @test trunc_err.retriable === true
        @test occursin("incomplete function call arguments", trunc_err.description)
    end

    @testset "proactive expiry refresh, 401 reactive refresh, and atomic auth.json persistence" begin
        mktempdir() do dir
            expired_jwt = _make_test_jwt(Dict{String,Any}("exp" => floor(Int, time()) - 30))
            fresh_jwt_1 = _make_test_jwt(Dict{String,Any}("exp" => floor(Int, time()) + 3600))
            fresh_jwt_2 = _make_test_jwt(Dict{String,Any}("exp" => floor(Int, time()) + 7200))

            auth_file = joinpath(dir, "auth.json")
            write(
                auth_file,
                JSON3.write(
                    Dict(
                        "auth_mode" => "chatgpt",
                        "custom_field" => "keep_me",
                        "tokens" => Dict(
                            "access_token" => expired_jwt,
                            "refresh_token" => "rt_initial",
                            "account_id" => "acct_persist_1",
                        ),
                    ),
                ),
            )

            refresh_calls = Any[]
            api_auth_headers = String[]
            reject_next_401 = Ref(false)

            mock_request = function (method, url, headers, body)
                if url == "https://auth.openai.com/oauth/token"
                    push!(refresh_calls, (headers = Dict(headers), body = String(body)))
                    idx = length(refresh_calls)
                    tok = idx == 1 ? fresh_jwt_1 : fresh_jwt_2
                    rt = idx == 1 ? "rt_rotated_1" : "rt_rotated_2"
                    return HTTP.Response(
                        200,
                        JSON3.write(Dict("access_token" => tok, "refresh_token" => rt)),
                    )
                end
                hdrs = Dict(headers)
                push!(api_auth_headers, hdrs["Authorization"])
                if reject_next_401[]
                    reject_next_401[] = false
                    return HTTP.Response(401, JSON3.write(Dict("detail" => "token expired")))
                end
                sse =
                    "data: " *
                    JSON3.write(
                        Dict(
                            "type" => "response.completed",
                            "response" => Dict(
                                "id" => "resp_ok",
                                "output" => Any[
                                    Dict(
                                    "type" => "message",
                                    "content" => Any[Dict("type" => "output_text", "text" => "authed")],
                                ),
                                ],
                            ),
                        ),
                    ) * "\n\n"
                return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
            end

            provider = CodexProvider(
                auth_path = auth_file,
                request = mock_request,
                max_retries = 0,
            )

            # 1. Expired JWT triggers proactive refresh BEFORE /responses call
            r1 = chat_completion(provider, "hello")
            @test r1.text == "authed"
            @test length(refresh_calls) == 1
            @test occursin("grant_type=refresh_token", refresh_calls[1].body)
            @test occursin("refresh_token=rt_initial", refresh_calls[1].body)
            @test refresh_calls[1].headers["Content-Type"] == "application/x-www-form-urlencoded"
            @test api_auth_headers[1] == "Bearer $(fresh_jwt_1)"
            @test provider.refresh_token == "rt_rotated_1"

            # Persisted auth.json updated atomically and preserves unrelated fields
            saved = JSON3.read(read(auth_file, String))
            @test String(saved[:custom_field]) == "keep_me"
            @test String(saved[:tokens][:access_token]) == fresh_jwt_1
            @test String(saved[:tokens][:refresh_token]) == "rt_rotated_1"
            @test haskey(saved, :last_refresh)

            # 2. HTTP 401 from backend forces reactive refresh and retries once
            reject_next_401[] = true
            r2 = chat_completion(provider, "hello again")
            @test r2.text == "authed"
            @test length(refresh_calls) == 2
            @test occursin("refresh_token=rt_rotated_1", refresh_calls[2].body)
            @test api_auth_headers[end] == "Bearer $(fresh_jwt_2)"
            @test provider.access_token == fresh_jwt_2

            # 3. Default HTTP.request raises HTTP.Exceptions.StatusError on 401 — verify
            # _perform_http_post normalizes StatusError so reactive refresh + retry still runs!
            status_err_refreshes = Ref(0)
            status_err_calls = Ref(0)
            status_err_mock = function (method, url, headers, body)
                if url == "https://auth.openai.com/oauth/token"
                    status_err_refreshes[] += 1
                    return HTTP.Response(
                        200,
                        JSON3.write(Dict("access_token" => fresh_jwt_2, "refresh_token" => "rt_after_status_err")),
                    )
                end
                status_err_calls[] += 1
                if status_err_calls[] == 1
                    resp401 = HTTP.Response(401, JSON3.write(Dict("detail" => "revoked")))
                    throw(HTTP.Exceptions.StatusError(401, "POST", "/responses", resp401))
                end
                sse =
                    "data: " *
                    JSON3.write(
                        Dict(
                            "type" => "response.completed",
                            "response" => Dict(
                                "id" => "resp_after_status_err",
                                "output" => Any[
                                    Dict(
                                    "type" => "message",
                                    "content" => Any[Dict("type" => "output_text", "text" => "recovered-401")],
                                ),
                                ],
                            ),
                        ),
                    ) * "\n\n"
                return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
            end

            p_status = CodexProvider(
                access_token = "opaque-token-without-jwt-exp",
                refresh_token = "rt_opaque",
                account_id = "acct_opaque",
                request = status_err_mock,
                max_retries = 2,
                retry_base_seconds = 0.01,
            )
            r3 = chat_completion(p_status, "hello")
            @test r3.text == "recovered-401"
            @test status_err_refreshes[] == 1
            @test status_err_calls[] == 2
            @test p_status.refresh_token == "rt_after_status_err"
        end
    end

    @testset "stateless multi-turn tool loop replays function_call and function_call_output" begin
        payloads = Any[]
        call_no = Ref(0)

        mock_request = function (method, url, headers, body)
            call_no[] += 1
            push!(payloads, JSON3.read(String(body)))
            if call_no[] == 1
                sse =
                    "data: " *
                    JSON3.write(
                        Dict(
                            "type" => "response.output_item.done",
                            "output_index" => 0,
                            "item" => Dict(
                                "type" => "function_call",
                                "id" => "fc_123",
                                "call_id" => "call_mul_1",
                                "name" => "mul",
                                "arguments" => JSON3.write(Dict("x" => 6, "y" => 7)),
                            ),
                        ),
                    ) * "\n\n" *
                    "data: " *
                    JSON3.write(
                        Dict("type" => "response.completed", "response" => Dict("id" => "resp_t1", "output" => Any[])),
                    ) * "\n\n"
                return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
            end
            sse =
                "data: " *
                JSON3.write(
                    Dict(
                        "type" => "response.completed",
                        "response" => Dict(
                            "id" => "resp_t2",
                            "output" => Any[
                                Dict(
                                "type" => "message",
                                "content" => Any[Dict("type" => "output_text", "text" => "6 * 7 = 42")],
                            ),
                            ],
                        ),
                    ),
                ) * "\n\n"
            return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
        end

        valid_jwt = _make_test_jwt(Dict{String,Any}("exp" => floor(Int, time()) + 3600))
        provider = CodexProvider(
            access_token = valid_jwt,
            account_id = "acct_loop",
            request = mock_request,
            max_retries = 0,
        )

        mul_tool = ToolDef(
            name = "mul",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}(
                    "x" => Dict{String,Any}("type" => "integer"),
                    "y" => Dict{String,Any}("type" => "integer"),
                ),
                "required" => Any["x", "y"],
            ),
            execute = args -> Int(args["x"]) * Int(args["y"]),
        )

        processor = make_llm_processor(
            provider;
            system_prompt = "Use tools carefully.",
            tools = [mul_tool],
            max_tool_iterations = 4,
        )

        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:codex",
            user_id = "u1",
            chat_id = "c1",
            text = "multiply 6 and 7",
        )

        res = processor(msg, TurnRecord[])
        @test res.text == "6 * 7 = 42"
        @test length(payloads) == 2

        p2 = payloads[2]
        @test p2[:store] === false
        @test p2[:stream] === true
        @test !haskey(p2, :previous_response_id)
        @test occursin("Use tools carefully.", String(p2[:instructions]))
        @test length(p2[:input]) == 3
        @test p2[:input][2][:type] == "function_call"
        @test p2[:input][2][:call_id] == "call_mul_1"
        @test p2[:input][2][:name] == "mul"
        @test !haskey(p2[:input][2], :id)
        @test p2[:input][3][:type] == "function_call_output"
        @test p2[:input][3][:call_id] == "call_mul_1"
        @test p2[:input][3][:output] == "42"
    end
end

@testset "Provider config parsing & RuntimeState integration" begin
    mktempdir() do dir
        # 1. openai_compat config (e.g. xAI)
        xai_cfg = Dict{String,Any}(
            "provider" => Dict{String,Any}(
                "name" => "openai_compat",
                "base_url" => "https://api.x.ai/v1",
                "model" => "grok-4",
                "api_key" => "xai-key",
                "headers" => Dict{String,Any}("X-App" => "krill"),
                "extra_body" => Dict{String,Any}("temperature_override" => 0.1),
            ),
            "telegram" => Dict{String,Any}("enabled" => true, "bot_token" => "tok"),
        )
        Krill.Config._validate_config(xai_cfg)
        p_xai = make_provider(xai_cfg)
        @test p_xai isa OpenAICompatProvider
        @test p_xai.base_url == "https://api.x.ai/v1"
        @test p_xai.model == "grok-4"
        @test p_xai.api_key == "xai-key"
        @test p_xai.headers["X-App"] == "krill"
        @test p_xai.extra_body["temperature_override"] == 0.1
        @test provider_tools(p_xai, xai_cfg) === nothing

        # Validation rejects missing base_url / model for openai_compat
        bad_compat = Dict{String,Any}(
            "provider" => Dict{String,Any}("name" => "openai_compat"),
            "telegram" => Dict{String,Any}("enabled" => true, "bot_token" => "tok"),
        )
        @test_throws Krill.Config.ConfigError Krill.Config._validate_config(bad_compat)

        # 2. codex config with auth.json
        jwt_tok = _make_test_jwt(Dict{String,Any}("exp" => floor(Int, time()) + 3600))
        auth_file = joinpath(dir, "auth.json")
        write(
            auth_file,
            JSON3.write(Dict("tokens" => Dict("access_token" => jwt_tok, "account_id" => "acct_cfg"))),
        )
        codex_cfg = Dict{String,Any}(
            "provider" => Dict{String,Any}(
                "name" => "codex",
                "model" => "gpt-5.4",
                "auth_path" => auth_file,
            ),
            "telegram" => Dict{String,Any}("enabled" => true, "bot_token" => "tok"),
        )
        Krill.Config._validate_config(codex_cfg)
        p_codex = make_provider(codex_cfg)
        @test p_codex isa CodexProvider
        @test p_codex.model == "gpt-5.4"
        @test p_codex.account_id == "acct_cfg"
        @test provider_tools(p_codex, codex_cfg) === nothing

        # Missing auth file fails validation
        bad_codex = Dict{String,Any}(
            "provider" => Dict{String,Any}("name" => "codex", "auth_path" => joinpath(dir, "missing.json")),
            "telegram" => Dict{String,Any}("enabled" => true, "bot_token" => "tok"),
        )
        @test_throws Krill.Config.ConfigError Krill.Config._validate_config(bad_codex)

        # 3. google alias maps to GeminiProvider
        google_cfg = Dict{String,Any}(
            "provider" => Dict{String,Any}("name" => "google", "api_key" => "g-key", "model" => "gemini-2.5-flash"),
            "telegram" => Dict{String,Any}("enabled" => true, "bot_token" => "tok"),
        )
        Krill.Config._validate_config(google_cfg)
        p_google = make_provider(google_cfg)
        @test p_google isa GeminiProvider
        @test p_google.model == "gemini-2.5-flash"

        # 4. RuntimeState accepts both OpenAICompatProvider and CodexProvider
        rt1 = RuntimeState(
            TelegramChannel(
                TelegramClient("tok"; request = (m, u, h, b) -> HTTP.Response(200, "{\"ok\":true,\"result\":[]}"));
                allow_from = ["*"],
            );
            llm_provider = p_xai,
            workspace = dir,
            data_dir = joinpath(dir, "d1"),
            llm_enable_builtin_tools = false,
            llm_enable_builtin_skills = false,
            llm_enable_memory = false,
            llm_enable_cron = false,
        )
        shutdown!(rt1)

        rt2 = RuntimeState(
            TelegramChannel(
                TelegramClient("tok"; request = (m, u, h, b) -> HTTP.Response(200, "{\"ok\":true,\"result\":[]}"));
                allow_from = ["*"],
            );
            llm_provider = p_codex,
            workspace = dir,
            data_dir = joinpath(dir, "d2"),
            llm_enable_builtin_tools = false,
            llm_enable_builtin_skills = false,
            llm_enable_memory = false,
            llm_enable_cron = false,
        )
        shutdown!(rt2)
    end
end

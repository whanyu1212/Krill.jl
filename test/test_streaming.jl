@testset "SSE Streaming across all 4 providers" begin
    @testset "OpenAIProvider streams SSE deltas via on_delta" begin
        deltas = String[]
        sse =
            join(
                [
                    "data: " * JSON3.write(Dict("type" => "response.created", "response" => Dict("id" => "resp_s1"))),
                    "data: " * JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "Hello ")),
                    "data: " * JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "streaming ")),
                    "data: " * JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "world!")),
                    "data: " * JSON3.write(
                        Dict(
                            "type" => "response.completed",
                            "response" => Dict(
                                "id" => "resp_s1",
                                "output" => Any[
                                    Dict(
                                    "type" => "message",
                                    "content" =>
                                        Any[Dict("type" => "output_text", "text" => "Hello streaming world!")],
                                ),
                                ],
                                "usage" => Dict("input_tokens" => 10, "output_tokens" => 5, "total_tokens" => 15),
                            ),
                        ),
                    ),
                ],
                "\n\n",
            ) * "\n\n"

        captured_payload = Ref{Any}(nothing)
        provider = OpenAIProvider(
            api_key = "test-key",
            request = (m, u, h, b) -> begin
                captured_payload[] = JSON3.read(String(b))
                HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
            end,
            max_retries = 0,
        )

        resp = chat_completion(provider, "hi"; stream = true, on_delta = d -> push!(deltas, d))
        @test captured_payload[][:stream] === true
        @test deltas == ["Hello ", "streaming ", "world!"]
        @test resp.text == "Hello streaming world!"
        @test resp.response_id == "resp_s1"
        @test resp.usage !== nothing && resp.usage.total_tokens == 15
    end

    @testset "OpenAICompatProvider streams text deltas and chunked tool calls" begin
        deltas = String[]
        sse_text =
            join(
                [
                    "data: " * JSON3.write(
                        Dict(
                            "id" => "chatcmpl_s1",
                            "choices" => Any[Dict("index" => 0, "delta" => Dict("content" => "Grok "))],
                        ),
                    ),
                    "data: " * JSON3.write(
                        Dict(
                            "id" => "chatcmpl_s1",
                            "choices" => Any[Dict("index" => 0, "delta" => Dict("content" => "streams!"))],
                            "usage" => Dict("prompt_tokens" => 8, "completion_tokens" => 3, "total_tokens" => 11),
                        ),
                    ),
                    "data: [DONE]",
                ],
                "\n\n",
            ) * "\n\n"

        p1 = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-key",
            request = (m, u, h, b) -> HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_text),
            max_retries = 0,
        )
        r1 = chat_completion(p1, "hi"; stream = true, on_delta = d -> push!(deltas, d))
        @test deltas == ["Grok ", "streams!"]
        @test r1.text == "Grok streams!"
        @test r1.response_id == "chatcmpl_s1"
        @test r1.usage !== nothing && r1.usage.total_tokens == 11

        # Chunked tool_calls assembly across SSE frames
        sse_tool =
            join(
                [
                    "data: " * JSON3.write(
                        Dict(
                            "id" => "chatcmpl_tc1",
                            "choices" => Any[
                                Dict(
                                "index" => 0,
                                "delta" => Dict(
                                    "tool_calls" => Any[
                                        Dict(
                                        "index" => 0,
                                        "id" => "call_chunk_1",
                                        "type" => "function",
                                        "function" => Dict("name" => "lookup", "arguments" => "{\"q\":"),
                                    ),
                                    ],
                                ),
                            ),
                            ],
                        ),
                    ),
                    "data: " * JSON3.write(
                        Dict(
                            "id" => "chatcmpl_tc1",
                            "choices" => Any[
                                Dict(
                                "index" => 0,
                                "delta" => Dict(
                                    "tool_calls" => Any[
                                        Dict(
                                        "index" => 0,
                                        "function" => Dict("arguments" => "\"krill\"}"),
                                    ),
                                    ],
                                ),
                            ),
                            ],
                        ),
                    ),
                    "data: [DONE]",
                ],
                "\n\n",
            ) * "\n\n"

        p2 = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-key",
            request = (m, u, h, b) -> HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_tool),
            max_retries = 0,
        )
        r2 = chat_completion(p2, "lookup krill"; stream = true, on_delta = _ -> nothing)
        @test length(r2.tool_calls) == 1
        @test r2.tool_calls[1].id == "call_chunk_1"
        @test r2.tool_calls[1].name == "lookup"
        @test r2.tool_calls[1].arguments["q"] == "krill"

        # Truncated tool-call JSON in chat SSE raises retriable OpenAIAPIError
        sse_trunc =
            "data: " *
            JSON3.write(
                Dict(
                    "id" => "chatcmpl_bad",
                    "choices" => Any[
                        Dict(
                        "index" => 0,
                        "delta" => Dict(
                            "tool_calls" => Any[
                                Dict(
                                "index" => 0,
                                "id" => "call_bad",
                                "type" => "function",
                                "function" => Dict("name" => "lookup", "arguments" => "{\"q\":\"unclosed"),
                            ),
                            ],
                        ),
                    ),
                    ],
                ),
            ) * "\n\n"
        p3 = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-key",
            request = (m, u, h, b) -> HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_trunc),
            max_retries = 0,
        )
        err = try
            chat_completion(p3, "bad"; stream = true)
            nothing
        catch e
            e
        end
        @test err isa OpenAIAPIError
        @test err.retriable === true

        # Truncated text-only stream (no [DONE] and no finish_reason) must fail instead of returning partial text
        sse_trunc_text =
            "data: " *
            JSON3.write(
                Dict(
                    "id" => "chatcmpl_partial",
                    "choices" => Any[Dict("index" => 0, "delta" => Dict("content" => "Halfway "))],
                ),
            ) * "\n\n"
        p4 = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-key",
            request = (m, u, h, b) -> HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_trunc_text),
            max_retries = 0,
        )
        err_partial = try
            chat_completion(p4, "partial"; stream = true)
            nothing
        catch e
            e
        end
        @test err_partial isa OpenAIAPIError
        @test err_partial.retriable === true

        # Truncated tool-name-only stream (no [DONE] and no finish_reason) must NOT emit an empty-args tool call
        sse_trunc_tool_name =
            "data: " *
            JSON3.write(
                Dict(
                    "id" => "chatcmpl_partial_tc",
                    "choices" => Any[
                        Dict(
                        "index" => 0,
                        "delta" => Dict(
                            "tool_calls" => Any[
                                Dict(
                                "index" => 0,
                                "id" => "call_trunc",
                                "type" => "function",
                                "function" => Dict("name" => "delete_file", "arguments" => ""),
                            ),
                            ],
                        ),
                    ),
                    ],
                ),
            ) * "\n\n"
        p5 = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-key",
            request = (m, u, h, b) ->
                HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_trunc_tool_name),
            max_retries = 0,
        )
        err_tc = try
            chat_completion(p5, "partial tc"; stream = true)
            nothing
        catch e
            e
        end
        @test err_tc isa OpenAIAPIError
        @test err_tc.retriable === true

        # Stream ending with finish_reason="stop" (without trailing [DONE]) is accepted as complete
        sse_finish_reason =
            "data: " *
            JSON3.write(
                Dict(
                    "id" => "chatcmpl_fr",
                    "choices" =>
                        Any[Dict("index" => 0, "delta" => Dict("content" => "Done!"), "finish_reason" => "stop")],
                ),
            ) * "\n\n"
        p6 = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-key",
            request = (m, u, h, b) ->
                HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_finish_reason),
            max_retries = 0,
        )
        r6 = chat_completion(p6, "ok"; stream = true)
        @test r6.text == "Done!"
    end

    @testset "GeminiProvider streams SSE deltas via streamGenerateContent?alt=sse" begin
        deltas = String[]
        seen_url = Ref("")
        sse_gem =
            join(
                [
                    "data: " * JSON3.write(
                        Dict(
                            "responseId" => "gem_s1",
                            "candidates" => Any[
                                Dict(
                                "content" => Dict(
                                    "role" => "model",
                                    "parts" => Any[
                                        Dict("text" => "thinking...", "thought" => true),
                                        Dict("text" => "Part 1 "),
                                    ],
                                ),
                            ),
                            ],
                        ),
                    ),
                    "data: " * JSON3.write(
                        Dict(
                            "responseId" => "gem_s1",
                            "candidates" => Any[
                                Dict(
                                "finishReason" => "STOP",
                                "content" => Dict(
                                    "role" => "model",
                                    "parts" => Any[Dict("text" => "Part 2")],
                                ),
                            ),
                            ],
                            "usageMetadata" => Dict(
                                "promptTokenCount" => 12,
                                "candidatesTokenCount" => 6,
                                "totalTokenCount" => 18,
                            ),
                        ),
                    ),
                ],
                "\n\n",
            ) * "\n\n"

        provider = GeminiProvider(
            api_key = "gem-key",
            base_url = "https://example.gemini.test/v1beta",
            model = "gemini-2.5-flash",
            request = (m, u, h, b) -> begin
                seen_url[] = u
                HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_gem)
            end,
            max_retries = 0,
        )
        resp = chat_completion(provider, "hello"; stream = true, on_delta = d -> push!(deltas, d))
        @test occursin("streamGenerateContent?alt=sse", seen_url[])
        @test deltas == ["Part 1 ", "Part 2"]
        @test resp.text == "Part 1 Part 2"
        @test resp.response_id == "gem_s1"
        @test resp.usage !== nothing && resp.usage.total_tokens == 18

        # Truncated Gemini SSE without finishReason or [DONE] raises retriable OpenAIAPIError
        sse_gem_trunc =
            "data: " *
            JSON3.write(
                Dict(
                    "responseId" => "gem_trunc",
                    "candidates" => Any[
                        Dict("content" => Dict("role" => "model", "parts" => Any[Dict("text" => "Cut off")])),
                    ],
                ),
            ) * "\n\n"
        p_gem_trunc = GeminiProvider(
            api_key = "gem-key",
            base_url = "https://example.gemini.test/v1beta",
            model = "gemini-2.5-flash",
            request = (m, u, h, b) -> HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse_gem_trunc),
            max_retries = 0,
        )
        gem_err = try
            chat_completion(p_gem_trunc, "hello"; stream = true, on_delta = _ -> nothing)
            nothing
        catch e
            e
        end
        @test gem_err isa OpenAIAPIError
        @test gem_err.retriable === true
    end

    @testset "CodexProvider emits on_delta live on continuation turn after tool call" begin
        deltas = String[]
        done_events = Any[]
        call_no = Ref(0)
        mock_req = function (m, u, h, b)
            call_no[] += 1
            if call_no[] == 1
                sse =
                    "data: " *
                    JSON3.write(
                        Dict(
                            "type" => "response.output_item.done",
                            "output_index" => 0,
                            "item" => Dict(
                                "type" => "function_call",
                                "call_id" => "call_c1",
                                "name" => "double",
                                "arguments" => JSON3.write(Dict("n" => 21)),
                            ),
                        ),
                    ) * "\n\n" *
                    "data: " *
                    JSON3.write(
                        Dict("type" => "response.completed", "response" => Dict("id" => "r1", "output" => Any[])),
                    ) * "\n\n"
                return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
            end
            sse =
                join(
                    [
                        "data: " * JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "Answer: ")),
                        "data: " * JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "42")),
                        "data: " * JSON3.write(
                            Dict("type" => "response.completed", "response" => Dict("id" => "r2", "output" => Any[])),
                        ),
                    ],
                    "\n\n",
                ) * "\n\n"
            return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
        end

        provider = CodexProvider(
            access_token = "opaque-codex-tok",
            account_id = "acct_s",
            request = mock_req,
            max_retries = 0,
        )
        dbl = ToolDef(
            name = "double",
            parameters = Dict{String,Any}(
                "type" => "object",
                "properties" => Dict{String,Any}("n" => Dict{String,Any}("type" => "integer")),
                "required" => Any["n"],
            ),
            execute = args -> 2 * Int(args["n"]),
        )
        proc = make_llm_processor(
            provider;
            tools = [dbl],
            stream = true,
            on_delta = (msg, d) -> push!(deltas, d),
            tool_result_progress = (msg, tname, ok, ms) -> push!(done_events, (tname, ok)),
        )
        msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:codex_s",
            user_id = "u1",
            chat_id = "c1",
            text = "double 21",
        )
        res = proc(msg, TurnRecord[])
        @test res.text == "Answer: 42"
        @test deltas == ["Answer: ", "42"]
        @test done_events == [("double", true)]
    end
end

@testset "Channel editing & streamed_message_id finalization" begin
    @testset "Telegram edit_message and make_telegram_sender finalization" begin
        api_calls = Any[]
        fail_first_edit = Ref(false)
        not_modified_edit = Ref(false)

        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            payload = JSON3.read(String(body))
            push!(api_calls, (endpoint = endpoint, payload = payload))
            if endpoint == "editMessageText"
                if not_modified_edit[]
                    not_modified_edit[] = false
                    return HTTP.Response(
                        400,
                        JSON3.write(
                            Dict(
                                "ok" => false,
                                "error_code" => 400,
                                "description" => "Bad Request: message is not modified",
                            ),
                        ),
                    )
                end
                if fail_first_edit[]
                    fail_first_edit[] = false
                    return HTTP.Response(
                        400,
                        JSON3.write(
                            Dict(
                                "ok" => false,
                                "error_code" => 400,
                                "description" => "Bad Request: message to edit not found",
                            ),
                        ),
                    )
                end
                return HTTP.Response(
                    200,
                    JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => payload[:message_id]))),
                )
            end
            return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 999))))
        end

        client = TelegramClient("tok"; request = mock_tg)

        # 1. edit_message treats "message is not modified" as a no-op
        not_modified_edit[] = true
        @test edit_message(client, "42", 77, "same"; parse_mode = nothing) === nothing

        # 2. make_telegram_sender edits streamed_message_id with formatted HTML
        empty!(api_calls)
        sender = make_telegram_sender(client)
        out = OutboundMessage(
            channel = :telegram,
            session_key = "telegram:42",
            chat_id = "42",
            text = "**Bold** answer",
            format = :markdown,
            metadata = Dict{String,Any}("streamed_message_id" => "77"),
        )
        sender(out)
        @test length(api_calls) == 1
        @test api_calls[1].endpoint == "editMessageText"
        @test api_calls[1].payload[:message_id] == 77
        @test api_calls[1].payload[:parse_mode] == "HTML"
        @test occursin("<b>Bold</b>", String(api_calls[1].payload[:text]))

        # 3. If edit fails (e.g. deleted message), falls back cleanly to sendMessage
        empty!(api_calls)
        fail_first_edit[] = true
        out2 = OutboundMessage(
            channel = :telegram,
            session_key = "telegram:42",
            chat_id = "42",
            text = "Fallback reply",
            format = :plain,
            metadata = Dict{String,Any}("streamed_message_id" => "77"),
        )
        sender(out2)
        @test length(api_calls) == 2
        @test api_calls[1].endpoint == "editMessageText"
        @test api_calls[2].endpoint == "sendMessage"
        @test api_calls[2].payload[:text] == "Fallback reply"
    end

    @testset "Discord discord_edit_message and make_discord_sender finalization" begin
        api_calls = Any[]
        mock_dc = function (method, url, headers, body)
            payload = JSON3.read(String(body))
            push!(api_calls, (method = method, url = url, payload = payload))
            return HTTP.Response(200, JSON3.write(Dict("id" => "8801", "content" => payload[:content])))
        end

        client = DiscordClient("dc-tok"; request = mock_dc)
        sender = Krill.Channels.Discord.make_discord_sender(client)

        out = OutboundMessage(
            channel = :discord,
            session_key = "discord:ch1",
            chat_id = "ch1",
            text = "# Title\nDone!",
            format = :markdown,
            metadata = Dict{String,Any}("streamed_message_id" => "8801"),
        )
        sender(out)
        @test length(api_calls) == 1
        @test api_calls[1].method == "PATCH"
        @test endswith(api_calls[1].url, "/channels/ch1/messages/8801")
        @test occursin("**Title**", String(api_calls[1].payload[:content]))

        # UTF-8 emoji overflow chunking (>2000 chars) edits chunk 1 and sends chunk 2
        empty!(api_calls)
        long_text = repeat("🚀✨", 1100) # 2200 chars, multi-byte UTF-8
        out_long = OutboundMessage(
            channel = :discord,
            session_key = "discord:ch1",
            chat_id = "ch1",
            text = long_text,
            format = :plain,
            metadata = Dict{String,Any}("streamed_message_id" => "8801"),
        )
        sender(out_long)
        @test length(api_calls) == 2
        @test api_calls[1].method == "PATCH"
        @test api_calls[2].method == "POST"
        @test length(String(api_calls[1].payload[:content])) <= 2000
    end
end

@testset "LiveTurnStream unit & RuntimeState end-to-end streaming" begin
    @testset "LiveTurnStream renders tool transitions, throttles deltas, and clears pre-tool text" begin
        tg_calls = Any[]
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            payload = JSON3.read(String(body))
            push!(tg_calls, (endpoint = endpoint, text = String(payload[:text])))
            return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 501))))
        end
        ch = TelegramChannel(TelegramClient("tok"; request = mock_tg); allow_from = ["*"])
        stream = LiveTurnStream(ch, "42"; min_edit_interval_s = 10.0)

        on_tool_start!(stream, "web_search", Dict("query" => "julia 1.12"))
        @test stream_message_id(stream) == "501"
        @test length(tg_calls) == 1
        @test tg_calls[1].endpoint == "sendMessage"
        @test occursin("⏳ Running web_search: julia 1.12", tg_calls[1].text)

        on_tool_done!(stream, "web_search", true, 420)
        @test length(tg_calls) == 2
        @test tg_calls[2].endpoint == "editMessageText"
        @test occursin("✓ web_search (420ms)", tg_calls[2].text)

        # Throttled deltas: min_edit_interval_s=10.0 suppresses immediate edit until flush_stream!(force=true)
        on_text_delta!(stream, "Hello ")
        on_text_delta!(stream, "world!")
        @test length(tg_calls) == 2
        flush_stream!(stream; force = true)
        @test length(tg_calls) == 3
        @test occursin("Hello world!▌", tg_calls[3].text)

        # Starting a new tool clears pre-tool text buffer
        on_tool_start!(stream, "read_file", Dict("path" => "README.md"))
        @test !occursin("Hello world!", render_stream_preview(stream))
        @test occursin("⏳ Running read_file: README.md", render_stream_preview(stream))
    end

    @testset "RuntimeState end-to-end streaming + live tool progress on Telegram (single edited message)" begin
        tg_log = Any[]
        poll_count = Ref(0)
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            if endpoint == "getUpdates"
                poll_count[] += 1
                if poll_count[] == 1
                    upd = Dict(
                        "update_id" => 1,
                        "message" => Dict(
                            "message_id" => 10,
                            "chat" => Dict("id" => 42, "type" => "private"),
                            "from" => Dict("id" => 42, "first_name" => "Test"),
                            "text" => "search julia",
                        ),
                    )
                    return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[upd])))
                end
                sleep(0.05)
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[])))
            elseif endpoint == "sendChatAction"
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => true)))
            else
                payload = JSON3.read(String(body))
                push!(tg_log, (endpoint = endpoint, payload = payload))
                mid = endpoint == "sendMessage" ? 700 : Int(payload[:message_id])
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => mid))))
            end
        end

        llm_calls = Ref(0)
        mock_openai = function (method, url, headers, body)
            llm_calls[] += 1
            if llm_calls[] == 1
                sse =
                    "data: " *
                    JSON3.write(
                        Dict(
                            "type" => "response.output_item.done",
                            "output_index" => 0,
                            "item" => Dict(
                                "type" => "function_call",
                                "call_id" => "call_rt_1",
                                "name" => "lookup",
                                "arguments" => JSON3.write(Dict("query" => "julia")),
                            ),
                        ),
                    ) * "\n\n" *
                    "data: " *
                    JSON3.write(
                        Dict(
                            "type" => "response.completed",
                            "response" => Dict("id" => "resp_rt_1", "output" => Any[]),
                        ),
                    ) * "\n\n"
                return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
            end
            sse =
                join(
                    [
                        "data: " * JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "**Found:** ")),
                        "data: " *
                        JSON3.write(Dict("type" => "response.output_text.delta", "delta" => "Julia 1.12 is out!")),
                        "data: " * JSON3.write(
                            Dict(
                                "type" => "response.completed",
                                "response" => Dict(
                                    "id" => "resp_rt_2",
                                    "output" => Any[
                                        Dict(
                                        "type" => "message",
                                        "content" => Any[Dict(
                                            "type" => "output_text",
                                            "text" => "**Found:** Julia 1.12 is out!",
                                        )],
                                    ),
                                    ],
                                ),
                            ),
                        ),
                    ],
                    "\n\n",
                ) * "\n\n"
            return HTTP.Response(200, ["Content-Type" => "text/event-stream"], sse)
        end

        mktempdir() do dir
            ch = TelegramChannel(
                TelegramClient("tok"; request = mock_tg);
                poll_timeout = 0,
                poll_interval = 0.02,
                allow_from = ["*"],
            )
            provider = OpenAIProvider(api_key = "k", request = mock_openai, max_retries = 0)
            lookup_tool = ToolDef(
                name = "lookup",
                parameters = Dict{String,Any}(
                    "type" => "object",
                    "properties" => Dict{String,Any}("query" => Dict{String,Any}("type" => "string")),
                    "required" => Any["query"],
                ),
                execute = args -> "Julia 1.12 released",
            )
            agent = Agent(
                provider;
                workspace = dir,
                data_dir = joinpath(dir, "data"),
                llm_tools = [lookup_tool],
                streaming = StreamingConfig(enable = true, edit_interval_s = 0.0),
                enable_builtin_tools = false,
                enable_builtin_skills = false,
                enable_memory = false,
                enable_cron = false,
                enable_subagents = false,
            )
            rt = RuntimeState([ch], agent)
            start!(rt)
            try
                deadline = time() + 8.0
                while time() < deadline
                    any(
                        c -> c.endpoint == "editMessageText" && get(c.payload, :parse_mode, nothing) == "HTML",
                        tg_log,
                    ) && break
                    sleep(0.05)
                end
            finally
                shutdown!(rt)
            end

            send_calls = filter(c -> c.endpoint == "sendMessage", tg_log)
            edit_calls = filter(c -> c.endpoint == "editMessageText", tg_log)
            # Exactly ONE sendMessage (live preview) — zero duplicate replies!
            @test length(send_calls) == 1
            @test occursin("⏳ Running lookup: julia", String(send_calls[1].payload[:text]))
            # Live tool completion + streamed deltas + final HTML edit all targeted message_id 700
            @test length(edit_calls) >= 2
            @test all(c -> Int(c.payload[:message_id]) == 700, edit_calls)
            @test any(c -> occursin("✓ lookup", String(c.payload[:text])), edit_calls)
            @test any(c -> occursin("▌", String(c.payload[:text])), edit_calls)
            final_edit = edit_calls[end]
            @test final_edit.payload[:parse_mode] == "HTML"
            @test occursin("<b>Found:</b> Julia 1.12 is out!", String(final_edit.payload[:text]))
            @test !occursin("▌", String(final_edit.payload[:text]))
        end
    end

    @testset "LiveTurnStream on DiscordChannel (send + PATCH in-place)" begin
        dc_log = Any[]
        mock_dc = function (method, url, headers, body)
            payload = JSON3.read(String(body))
            push!(dc_log, (method = method, url = url, content = String(payload[:content])))
            if method == "POST"
                return HTTP.Response(200, JSON3.write(Dict("id" => "dc_live_88", "content" => payload[:content])))
            end
            return HTTP.Response(200, JSON3.write(Dict("id" => "dc_live_88", "content" => payload[:content])))
        end
        ch = DiscordChannel(DiscordClient("tok"; request = mock_dc))
        @test supports_editing(ch) == true
        stream = LiveTurnStream(ch, "chan_9"; min_edit_interval_s = 0.0)
        on_tool_start!(stream, "shell_exec", Dict("command" => "ls -la"))
        @test stream_message_id(stream) == "dc_live_88"
        on_tool_done!(stream, "shell_exec", true, 55)
        on_text_delta!(stream, "All good.")
        @test length(dc_log) == 3
        @test dc_log[1].method == "POST"
        @test occursin("⏳ Running shell_exec: ls -la", dc_log[1].content)
        @test dc_log[2].method == "PATCH"
        @test endswith(dc_log[2].url, "/channels/chan_9/messages/dc_live_88")
        @test occursin("✓ shell_exec (55ms)", dc_log[2].content)
        @test dc_log[3].method == "PATCH"
        @test occursin("All good.▌", dc_log[3].content)
    end

    @testset "Real HTTP.open loopback SSE streaming (200 SSE + 401 error)" begin
        sock = HTTP.Sockets.listen(HTTP.Sockets.localhost, 0)
        port = Int(HTTP.Sockets.getsockname(sock)[2])
        server = HTTP.listen!("127.0.0.1", port; server = sock) do http::HTTP.Stream
            req = http.message
            _ = read(http)
            if occursin("fail401", req.target)
                HTTP.setstatus(http, 401)
                HTTP.setheader(http, "Content-Type" => "application/json")
                HTTP.startwrite(http)
                write(http, JSON3.write(Dict("error" => Dict("message" => "bad api key"))))
            else
                HTTP.setstatus(http, 200)
                HTTP.setheader(http, "Content-Type" => "text/event-stream")
                HTTP.startwrite(http)
                chunks = [
                    "data: " *
                    JSON3.write(Dict("choices" => Any[Dict("delta" => Dict("content" => "Live "))])) * "\n\n",
                    "data: " * JSON3.write(Dict("choices" => Any[Dict("delta" => Dict("content" => "TCP!"))])) * "\n\n",
                    "data: [DONE]\n\n",
                ]
                for c in chunks
                    write(http, c)
                end
            end
        end

        try
            base_url = "http://127.0.0.1:$(port)"
            # Uses default HTTP.request so _post_json_stream exercises the real HTTP.open branch!
            provider = OpenAICompatProvider(api_key = "k", model = "test-model", base_url = base_url, max_retries = 0)
            deltas = String[]
            resp = chat_completion(
                provider,
                [Dict{String,Any}("role" => "user", "content" => "hi")];
                stream = true,
                on_delta = d -> push!(deltas, d),
            )
            @test deltas == ["Live ", "TCP!"]
            @test resp.text == "Live TCP!"

            err_provider = OpenAICompatProvider(
                api_key = "bad",
                model = "test-model",
                base_url = "$(base_url)/fail401",
                max_retries = 0,
            )
            err = try
                chat_completion(
                    err_provider,
                    [Dict{String,Any}("role" => "user", "content" => "hi")];
                    stream = true,
                    on_delta = _ -> nothing,
                )
                nothing
            catch e
                e
            end
            @test err isa OpenAIAPIError
            @test err.code == 401
            @test occursin("bad api key", err.description)
        finally
            close(server)
        end
    end

    @testset "LiveTurnStream throttles failed sends and edits with backoff" begin
        # 1. Failed initial send must not retry on every subsequent delta inside backoff window
        init_attempts = Ref(0)
        mock_fail_init = function (method, url, headers, body)
            init_attempts[] += 1
            return HTTP.Response(
                429,
                JSON3.write(Dict("ok" => false, "error_code" => 429, "description" => "Too Many Requests")),
            )
        end
        ch_fail_init = TelegramChannel(TelegramClient("tok"; request = mock_fail_init))
        s1 = LiveTurnStream(ch_fail_init, "42"; min_edit_interval_s = 0.5)
        on_text_delta!(s1, "a")
        on_text_delta!(s1, "b")
        on_text_delta!(s1, "c")
        @test init_attempts[] == 1
        @test s1.consecutive_failures == 1
        @test stream_message_id(s1) === nothing

        # 2. Failed edit_direct must throttle subsequent rapid deltas, then reset consecutive_failures on recovery
        edit_attempts = Ref(0)
        should_fail_edit = Ref(true)
        mock_flaky_edit = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            if endpoint == "sendMessage"
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 99))))
            end
            edit_attempts[] += 1
            if should_fail_edit[]
                return HTTP.Response(
                    429,
                    JSON3.write(Dict("ok" => false, "error_code" => 429, "description" => "Too Many Requests")),
                )
            end
            return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 99))))
        end
        ch_flaky = TelegramChannel(TelegramClient("tok"; request = mock_flaky_edit))
        s2 = LiveTurnStream(ch_flaky, "42"; min_edit_interval_s = 0.2)
        on_text_delta!(s2, "start ")
        @test stream_message_id(s2) == "99"
        # Advance last_edit_time into the past so the next delta attempts an edit that fails with 429
        s2.last_edit_time -= 5.0
        on_text_delta!(s2, "fail1 ")
        @test edit_attempts[] == 1
        @test s2.consecutive_failures == 1
        # Rapid subsequent deltas inside the failure backoff window must NOT issue additional failing HTTP edits
        on_text_delta!(s2, "suppressed1 ")
        on_text_delta!(s2, "suppressed2 ")
        @test edit_attempts[] == 1

        # Once backoff elapses and edit succeeds, consecutive_failures resets to 0
        should_fail_edit[] = false
        s2.last_edit_time -= 5.0
        on_text_delta!(s2, "recovered!")
        @test edit_attempts[] == 2
        @test s2.consecutive_failures == 0
    end
end

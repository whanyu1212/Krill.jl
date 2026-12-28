# Precompile workload: runs only while generating the package image (`Pkg.precompile()`).
# Zero external dependencies; warms core constructors and runtime wiring so test workers
# and CLI startup load precompiled native code instead of re-JITing on every process.
if ccall(:jl_generating_output, Cint, ()) == 1
    Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
        mock_http = (method, url, headers, body) -> Telegram.HTTP.Response(200, "{}")
        mktempdir() do tmp
            hub = MessageHubState(inbound_capacity = 4, outbound_capacity = 4)
            mgr = ChannelManagerState(hub)
            register_sender!(mgr, :telegram, _ -> nothing)
            dedup = BoundedDedup(16)
            seen!(dedup, 1)

            in_msg = InboundMessage(
                channel = :telegram,
                session_key = "telegram:1",
                user_id = "1",
                chat_id = "1",
                text = "hello",
            )
            out_msg = OutboundMessage(
                channel = :telegram,
                session_key = "telegram:1",
                chat_id = "1",
                text = "ok",
            )
            publish_inbound!(hub, in_msg)
            try_take_inbound!(hub)
            publish_outbound!(hub, out_msg)
            try_take_outbound!(hub)

            reg = ToolRegistry()
            td = ToolDef(
                name = "precompile_noop",
                description = "noop",
                parameters = Dict{String,Any}("type" => "object", "properties" => Dict{String,Any}()),
                execute = _ -> "ok",
            )
            register_tool!(reg, td)
            tools_schema(reg)
            dispatch_tool(reg, "precompile_noop", Dict{String,Any}())

            tg_client = TelegramClient("tok"; base_url = "https://mock.test/botTOKEN", request = mock_http)
            tg_ch = TelegramChannel(tg_client; poll_timeout = 0, poll_interval = 0.01, allow_from = ["*"])
            dc_client = DiscordClient("tok"; api_base = "https://mock.test/api", request = mock_http)
            DiscordChannel(dc_client; allow_from = ["*"])

            mock_oai =
                (method, url, headers, body) -> Telegram.HTTP.Response(
                    200,
                    """{"id":"resp_pc","output_text":"ok","usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}""",
                )
            mock_gem =
                (method, url, headers, body) -> Telegram.HTTP.Response(
                    200,
                    """{"candidates":[{"content":{"role":"model","parts":[{"text":"ok"}]}}],"usageMetadata":{"promptTokenCount":1,"candidatesTokenCount":1,"totalTokenCount":2}}""",
                )
            oai = OpenAIProvider(api_key = "k", base_url = "https://mock.test/v1", request = mock_oai, max_retries = 0)
            gem = GeminiProvider(
                api_key = "k",
                base_url = "https://mock.test/v1beta",
                request = mock_gem,
                max_retries = 0,
            )
            OpenAICompatProvider(
                api_key = "k",
                base_url = "https://mock.test/v1",
                model = "test-model",
                request = mock_http,
                max_retries = 0,
            )

            agent = Agent(
                oai;
                workspace = tmp,
                data_dir = tmp,
                enable_builtin_tools = false,
                enable_builtin_skills = false,
                enable_cron = false,
                enable_subagents = false,
            )
            rt = RuntimeState(
                tg_ch,
                agent;
                hub = hub,
                dead_letter_path = joinpath(tmp, "dl.jsonl"),
            )
            status(rt)

            # Warm prompt context, LLM completion, processor, and BM25 search
            compose_instructions("sys"; runtime_metadata_text = render_runtime_metadata(in_msg))
            ctx = build_context("sys", TurnRecord[], in_msg)
            chat_completion(oai, ctx.messages; instructions = ctx.instructions)
            chat_completion(gem, ctx.messages; instructions = ctx.instructions)
            proc_oai = make_llm_processor(oai; tool_registry = reg)
            proc_oai(in_msg, TurnRecord[])
            docs = chunk_markdown("# Title\nHello Krill world"; source = "MEMORY.md")
            idx = bm25_index(docs)
            bm25_search(idx, "krill world")
        end
    end
end

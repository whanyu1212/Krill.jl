@testset "Pure-Julia BM25 Memory Search & Long-Context Engine" begin
    @testset "Code- and identifier-aware tokenizer" begin
        toks = tokenize_text("Mitigated CVE-2026-4113 in deploy.yml via --ring_buffer_slots=2880 and MemoryStore")
        @test "cve-2026-4113" in toks
        @test "cve" in toks
        @test "2026" in toks
        @test "4113" in toks
        @test "deploy.yml" in toks
        @test "deploy" in toks
        @test "yml" in toks
        @test "ring_buffer_slots" in toks
        @test "ring" in toks
        @test "buffer" in toks
        @test "slots" in toks
        @test "2880" in toks
        @test "memorystore" in toks
        @test "memory" in toks
        @test "store" in toks

        # CJK unigrams and bigrams
        cjk = tokenize_text("新加坡服务器部署")
        @test "新" in cjk
        @test "新加" in cjk
        @test "加坡" in cjk
        @test "服务" in cjk
        @test "部署" in cjk

        @test isempty(tokenize_text(""))
        @test isempty(tokenize_text("   ... ---   "))
    end

    @testset "Okapi BM25 ranking, exact IDs, length norm & filters" begin
        docs = BM25Document[
            BM25Document(
                "d1",
                "Patched CVE-2026-4113 by setting ring_buffer_slots=2880 on billing-worker commit 48effe6.";
                source = "session:ops#1",
                source_type = :session_turn,
                timestamp = DateTime(2026, 3, 10, 12, 0, 0),
            ),
            BM25Document(
                "d2",
                "Reviewed CVE-2026-4128 and CVE-2026-4199 in staging notes. " *
                repeat("routine deployment check log ", 40);
                source = "session:ops#2",
                source_type = :session_turn,
                timestamp = DateTime(2026, 5, 1, 9, 0, 0),
            ),
            BM25Document(
                "d3",
                "Moved Krill deployment off Google Compute Engine to Fly.io Singapore region.";
                source = "topics/deploy.md",
                source_type = :topic,
                timestamp = DateTime(2026, 6, 15, 8, 0, 0),
            ),
        ]
        # Add 30 distractor CVEs so IDF is realistic
        for i in 1:30
            push!(
                docs,
                BM25Document(
                    "dist_$i",
                    "Routine status check for CVE-2026-$(5000 + i) on worker-$i without changes.";
                    source = "session:ops#$(i + 2)",
                    source_type = :session_turn,
                    timestamp = DateTime(2026, 4, 1, 0, 0, 0) + Hour(i),
                ),
            )
        end

        idx = bm25_index(docs)
        hits = bm25_search(idx, "CVE-2026-4113 ring_buffer_slots")
        @test !isempty(hits)
        @test hits[1].doc.id == "d1"
        @test hits[1].bm25_score > 0.0

        # Exact commit SHA lookup
        sha_hits = bm25_search(idx, "48effe6")
        @test length(sha_hits) == 1
        @test sha_hits[1].doc.id == "d1"

        # Source type filtering
        topic_hits = bm25_search(idx, "deployment"; source_types = [:topic])
        @test length(topic_hits) == 1
        @test topic_hits[1].doc.id == "d3"

        # Date range filtering
        may_hits = bm25_search(
            idx,
            "CVE-2026";
            since = DateTime(2026, 5, 1, 0, 0, 0),
            until = DateTime(2026, 5, 2, 0, 0, 0),
        )
        @test length(may_hits) == 1
        @test may_hits[1].doc.id == "d2"

        # Validation
        @test_throws ArgumentError BM25Index(k1 = -1.0)
        @test_throws ArgumentError BM25Index(b = 1.5)
        @test_throws ArgumentError bm25_search(idx, "test"; top_k = 0)
    end

    @testset "Cosine similarity, RRF fusion & cached embeddings" begin
        @test isapprox(cosine_similarity([1.0, 0.0], [1.0, 0.0]), 1.0; atol = 1e-9)
        @test isapprox(cosine_similarity([1.0, 0.0], [0.0, 1.0]), 0.0; atol = 1e-9)
        @test cosine_similarity([0.0, 0.0], [1.0, 2.0]) == 0.0
        @test_throws ArgumentError cosine_similarity([1.0], [1.0, 2.0])

        d_exact = BM25Document("exact", "exact token match")
        d_both = BM25Document("both", "matches both lexical and semantic")
        d_para = BM25Document("para", "pure paraphrase match")

        bm25_res = [
            SearchResult(d_exact, 5.0, 5.0, 0.0),
            SearchResult(d_both, 4.0, 4.0, 0.0),
        ]
        sem_res = [
            SearchResult(d_both, 0.92, 0.0, 0.92),
            SearchResult(d_para, 0.85, 0.0, 0.85),
        ]
        fused = rrf_fuse(bm25_res, sem_res; k = 60.0, top_k = 3)
        @test length(fused) == 3
        @test fused[1].doc.id == "both"
        @test fused[1].bm25_score == 4.0
        @test fused[1].semantic_score == 0.92

        # Mock OpenAI & Gemini embedding endpoints + SHA-256 disk cache
        tmp = mktempdir()
        openai_calls = Ref(0)
        mock_openai_embed =
            (method, url, headers, body) -> begin
                openai_calls[] += 1
                @test method == "POST"
                @test endswith(url, "/embeddings")
                parsed = JSON3.read(String(body))
                inputs = parsed[:input]
                data = [
                    Dict("index" => i - 1, "embedding" => [Float64(length(String(t))), 1.0])
                    for (i, t) in enumerate(inputs)
                ]
                return HTTP.Response(200, JSON3.write(Dict("data" => data)))
            end

        cache_path = joinpath(tmp, "emb_cache.json")
        embedder = make_cached_embedder(;
            cache_path = cache_path,
            provider = "openai",
            api_key = "sk-test",
            request = mock_openai_embed,
        )
        v1 = embedder(["alpha", "beta"])
        @test openai_calls[] == 1
        @test length(v1) == 2
        @test isfile(cache_path)

        # Second call with same inputs hits in-memory cache (0 HTTP calls)
        v2 = embedder(["alpha", "beta"])
        @test openai_calls[] == 1
        @test v2 == v1

        # Reloading from disk hits persisted SHA-256 cache for existing items and only embeds new ones
        embedder2 = make_cached_embedder(;
            cache_path = cache_path,
            provider = "openai",
            api_key = "sk-test",
            request = mock_openai_embed,
        )
        v3 = embedder2(["alpha", "gamma"])
        @test openai_calls[] == 2
        @test v3[1] == v1[1]

        # Gemini batchEmbedContents
        mock_gemini_embed =
            (method, url, headers, body) -> begin
                @test occursin("batchEmbedContents", url)
                parsed = JSON3.read(String(body))
                embs = [Dict("values" => [0.5, 0.5]) for _ in parsed[:requests]]
                return HTTP.Response(200, JSON3.write(Dict("embeddings" => embs)))
            end
        gvecs = compute_embeddings(["hello"]; provider = "gemini", api_key = "gem-key", request = mock_gemini_embed)
        @test gvecs == [[0.5, 0.5]]
        @test_throws ArgumentError compute_embeddings(["x"]; provider = "unknown", api_key = "k")
    end

    @testset "Topic notes, path sanitization, chunking & bounded prompt injection" begin
        tmp = mktempdir()
        mstore = MemoryStore(; workspace = tmp)
        gstore = GlobalMemoryStore(; data_dir = tmp)

        @test sanitize_topic_slug("Deploy Notes.md") == "deploy_notes"
        @test_throws ArgumentError sanitize_topic_slug("../etc/passwd")
        @test_throws ArgumentError sanitize_topic_slug("a/b")
        @test_throws ArgumentError sanitize_topic_slug("   ")

        save_memory_topic!(mstore, "telegram:1", "deploy", "# Deploy\nHosted on Fly.io Singapore.")
        append_memory_note!(
            mstore,
            "telegram:1",
            "Switched port to 8443";
            topic = "deploy",
            timestamp = DateTime(2026, 6, 1),
        )
        @test list_memory_topics(mstore, "telegram:1") == ["deploy"]
        loaded_topic = load_memory_topic(mstore, "telegram:1", "deploy")
        @test occursin("Fly.io Singapore", loaded_topic)
        @test occursin("[2026-06-01] Switched port to 8443", loaded_topic)

        save_global_topic!(gstore, "u42", "prefs", "# Preferences\nPrefers concise answers.")
        append_global_note!(gstore, "u42", "Uses Julia 1.12"; topic = "prefs", timestamp = DateTime(2026, 6, 2))
        @test list_global_topics(gstore, "u42") == ["prefs"]
        @test occursin("Uses Julia 1.12", load_global_topic(gstore, "u42", "prefs"))

        # Markdown chunking keeps line numbers and heading context
        md = """
        # Project Alpha
        Line two of alpha.

        ## Deployment
        Uses port 8443 on Singapore cluster.
        """
        chunks = chunk_markdown(md; source = "topics/alpha.md", source_type = :topic)
        @test length(chunks) == 2
        @test chunks[1].line_start == 1
        @test occursin("Project Alpha", chunks[1].text)
        @test occursin("Deployment", chunks[2].text)
        @test chunks[2].line_start == 4

        # Bounded prompt injection caps lines/chars and appends topic index
        long_mem = join(["- Fact line $i" for i in 1:300], "\n")
        bounded = bound_memory_for_prompt(long_mem; max_lines = 20, max_chars = 5_000, topics = ["deploy", "infra"])
        @test occursin("- Fact line 20", bounded)
        @test !occursin("- Fact line 21", bounded)
        @test occursin("truncated", bounded)
        @test occursin("`topics/deploy.md`", bounded)
        @test occursin("`topics/infra.md`", bounded)
    end

    @testset "Lossless session search, window read & memory tools" begin
        tmp = mktempdir()
        sstore = SessionStore(; workspace = tmp)
        mstore = MemoryStore(; workspace = tmp)
        gstore = GlobalMemoryStore(; data_dir = tmp)

        t0 = DateTime(2026, 6, 1, 10, 0, 0)
        append_turn!(sstore, "telegram:99", TurnRecord(:user, "Check staging deployment config.", uuid4(), nothing, t0))
        append_turn!(
            sstore,
            "telegram:99",
            TurnRecord(
                :assistant,
                "Staging uses commit 9a8b7c6 with --max_conns=512.",
                uuid4(),
                nothing,
                t0 + Minute(1),
            ),
        )
        append_turn!(
            sstore,
            "telegram:99",
            TurnRecord(:user, "Great, let's talk about lunch.", uuid4(), nothing, t0 + Minute(2)),
        )
        append_turn!(
            sstore,
            "discord:55",
            TurnRecord(:user, "Reminder: domain renewal for krill.dev is on July 14.", uuid4(), nothing, t0 + Day(2)),
        )

        @test length(list_sessions(sstore)) == 2

        # Single-session BM25 search
        s_hits = search_sessions(sstore, "9a8b7c6 max_conns"; session_key = "telegram:99")
        @test length(s_hits) == 1
        @test s_hits[1].doc.line_start == 2

        # Cross-session search
        all_hits = search_sessions(sstore, "krill.dev renewal"; all_sessions = true)
        @test length(all_hits) == 1
        @test all_hits[1].doc.source == "discord_55"

        # Window read
        win = read_session_window(sstore, "telegram:99", 2; before = 1, after = 1)
        @test occursin(">>> [#2]", win)
        @test occursin("9a8b7c6", win)
        @test occursin("lunch", win)

        # Tool registration & dispatch with routing context
        reg = ToolRegistry()
        defs = register_memory_tools!(
            reg;
            memory_store = mstore,
            session_store = sstore,
            global_memory_store = gstore,
        )
        @test Set(d.name for d in defs) == Set([
            "memory_search", "memory_get", "memory_write", "sessions_search", "sessions_read",
        ])

        routing_ctx = (channel = :telegram, session_key = "telegram:99", chat_id = "99", user_id = "user99")
        task_local_storage(:_krill_tool_routing_context, routing_ctx) do
            # Write session topic & global memory
            w1 = dispatch_tool(
                reg,
                "memory_write",
                Dict{String,Any}(
                    "content" => "Production cluster runs in Singapore (sin) on port 8443.",
                    "topic" => "Deploy Infra",
                ),
            )
            @test occursin("topics/deploy_infra.md", w1)

            w2 = dispatch_tool(
                reg,
                "memory_write",
                Dict{String,Any}(
                    "content" => "User prefers dark mode and concise Julia answers.",
                    "scope" => "global",
                ),
            )
            @test occursin("global:MEMORY.md", w2)

            # List topics
            listing = dispatch_tool(reg, "memory_get", Dict{String,Any}("path" => "list"))
            @test occursin("topics/deploy_infra.md", listing)

            # Search memory across session topic + global memory
            ms = dispatch_tool(reg, "memory_search", Dict{String,Any}("query" => "Singapore port 8443"))
            @test occursin("topics/deploy_infra.md", ms)
            @test occursin("8443", ms)

            gs = dispatch_tool(reg, "memory_search", Dict{String,Any}("query" => "dark mode concise"))
            @test occursin("global:MEMORY.md", gs)

            # Read file via memory_get
            got = dispatch_tool(reg, "memory_get", Dict{String,Any}("path" => "topics/deploy_infra.md"))
            @test occursin("Singapore", got)

            # Path traversal blocked (dispatch_tool wraps ArgumentError in ToolExecutionError)
            @test_throws ToolExecutionError dispatch_tool(
                reg,
                "memory_get",
                Dict{String,Any}("path" => "topics/../../secret.md"),
            )

            # Transcript recall via tools
            ss = dispatch_tool(reg, "sessions_search", Dict{String,Any}("query" => "9a8b7c6"))
            @test occursin("turn=#2", ss)

            sr = dispatch_tool(reg, "sessions_read", Dict{String,Any}("turn" => 2, "before" => 1, "after" => 1))
            @test occursin(">>> [#2]", sr)
            @test occursin("--max_conns=512", sr)
        end

        # Hybrid search fallback when embed_fn fails
        hits_fallback = search_memory(
            mstore,
            "Singapore 8443";
            session_key = "telegram:99",
            embed_fn = _ -> error("embed outage"),
        )
        @test !isempty(hits_fallback)
        @test hits_fallback[1].doc.source == "topics/deploy_infra.md"

        # Hybrid search boosts paraphrase hit when embed_fn succeeds
        hits_hybrid = search_memory(
            mstore,
            "where is my server hosted";
            session_key = "telegram:99",
            global_memory_store = gstore,
            user_id = "user99",
            embed_fn = texts -> begin
                # Query is texts[1]; give highest vector similarity to the Singapore chunk
                [
                    i == 1 ? [1.0, 0.0] : (occursin("Singapore", t) ? [0.99, 0.01] : [0.0, 1.0])
                    for (i, t) in enumerate(texts)
                ]
            end,
        )
        @test !isempty(hits_hybrid)
        @test hits_hybrid[1].doc.source == "topics/deploy_infra.md"
        @test hits_hybrid[1].semantic_score > 0.9
    end

    @testset "Persisted rolling compaction checkpoints & consolidation state preservation" begin
        tmp = mktempdir()
        mstore = MemoryStore(; workspace = tmp)

        # MemoryState backward compat & round-trip persistence
        save_memory_state!(mstore, "s_state", MemoryState(4, 1, "Rolling summary v1", 6))
        st = load_memory_state(mstore, "s_state")
        @test st.last_consolidated == 4
        @test st.consolidation_failures == 1
        @test st.compaction_summary == "Rolling summary v1"
        @test st.compacted_up_to == 6

        summary_calls = Ref(0)
        summary_prompts = String[]
        mock_req =
            (method, url, headers, body) -> begin
                payload = JSON3.read(String(body))
                instr = String(get(payload, :instructions, ""))
                if occursin("rolling summary", lowercase(instr))
                    summary_calls[] += 1
                    txt = String(payload[:input][1][:content][1][:text])
                    push!(summary_prompts, txt)
                    return HTTP.Response(
                        200,
                        JSON3.write(
                            Dict(
                                "id" => "resp_sum_$(summary_calls[])",
                                "output_text" => "Checkpoint summary #$(summary_calls[])",
                            ),
                        ),
                    )
                end
                return HTTP.Response(200, JSON3.write(Dict(
                    "id" => "resp_main",
                    "output_text" => "Final answer",
                )))
            end

        provider =
            OpenAIProvider(api_key = "test", base_url = "https://example.test/v1", request = mock_req, max_retries = 0)
        proc = make_llm_processor(
            provider;
            system_prompt = "Sys.",
            memory_store = mstore,
            max_context_tokens = 120,
            enable_history_summarization = true,
        )

        msg = InboundMessage(channel = :test, session_key = "s_compact", user_id = "u1", chat_id = "c1", text = "now")
        h1 = [
            TurnRecord(:user, repeat("alpha ", 120), uuid4(), nothing, now(UTC)),
            TurnRecord(:assistant, repeat("beta ", 120), uuid4(), nothing, now(UTC)),
            TurnRecord(:user, "recent question", uuid4(), nothing, now(UTC)),
        ]

        # 1st call drops 2 turns -> calls summarizer once and persists checkpoint
        proc(msg, h1)
        @test summary_calls[] == 1
        st1 = load_memory_state(mstore, "s_compact")
        @test st1.compacted_up_to == 2
        @test st1.compaction_summary == "Checkpoint summary #1"

        # 2nd call with same dropped prefix -> reuses checkpoint with ZERO summarizer calls!
        proc(msg, h1)
        @test summary_calls[] == 1

        # 3rd call with an additional dropped turn -> folds delta into prior summary
        h2 = vcat(
            h1[1:2],
            [TurnRecord(:user, repeat("gamma ", 120), uuid4(), nothing, now(UTC))],
            [TurnRecord(:user, "latest", uuid4(), nothing, now(UTC))],
        )
        proc(msg, h2)
        @test summary_calls[] == 2
        @test occursin("Prior rolling summary:\nCheckpoint summary #1", summary_prompts[2])
        @test occursin("gamma", summary_prompts[2])
        @test !occursin("alpha", summary_prompts[2])
        st2 = load_memory_state(mstore, "s_compact")
        @test st2.compacted_up_to == 3
        @test st2.compaction_summary == "Checkpoint summary #2"

        # Consolidation preserves existing compaction_summary & compacted_up_to
        consol_provider = OpenAIProvider(
            api_key = "test",
            base_url = "https://example.test/v1",
            request = (m, u, h, b) ->
                HTTP.Response(200, JSON3.write(Dict("id" => "c1", "output_text" => "# Memory\n- Durable fact"))),
            max_retries = 0,
        )
        res = consolidate_session_memory!(
            consol_provider,
            mstore,
            "s_compact",
            h2;
            config = MemoryConsolidatorConfig(unconsolidated_token_threshold = 10),
        )
        @test res.consolidated
        st3 = load_memory_state(mstore, "s_compact")
        @test st3.last_consolidated == length(h2)
        @test st3.compaction_summary == "Checkpoint summary #2"
        @test st3.compacted_up_to == 3
    end

    @testset "Tool-result clearing (micro-compaction) across provider formats" begin
        big_out = repeat("X", 2_000)

        # 1. Codex function_call_output format
        codex_msgs = Any[
            Dict{String,Any}(
                "role" => "user",
                "content" => Any[Dict{String,Any}("type" => "input_text", "text" => "go")],
            ),
            Dict{String,Any}("type" => "function_call", "call_id" => "c1", "name" => "read_file", "arguments" => "{}"),
            Dict{String,Any}("type" => "function_call_output", "call_id" => "c1", "output" => big_out),
            Dict{String,Any}("type" => "function_call", "call_id" => "c2", "name" => "read_file", "arguments" => "{}"),
            Dict{String,Any}("type" => "function_call_output", "call_id" => "c2", "output" => big_out),
            Dict{String,Any}("type" => "function_call", "call_id" => "c3", "name" => "read_file", "arguments" => "{}"),
            Dict{String,Any}("type" => "function_call_output", "call_id" => "c3", "output" => big_out),
        ]
        n = clear_old_tool_results!(codex_msgs; keep_recent = 2, threshold_chars = 1_000)
        @test n == 1
        @test startswith(codex_msgs[3]["output"], "[Cleared older tool output (2000 chars)")
        @test codex_msgs[5]["output"] == big_out
        @test codex_msgs[7]["output"] == big_out
        # Re-running is idempotent
        @test clear_old_tool_results!(codex_msgs; keep_recent = 2, threshold_chars = 1_000) == 0

        # 2. OpenAI-compatible role="tool" format
        compat_msgs = Any[
            Dict{String,Any}("role" => "tool", "tool_call_id" => "t1", "content" => big_out),
            Dict{String,Any}("role" => "assistant", "content" => "next"),
            Dict{String,Any}("role" => "tool", "tool_call_id" => "t2", "content" => big_out),
        ]
        @test clear_old_tool_results!(compat_msgs; keep_recent = 1, threshold_chars = 500) == 1
        @test startswith(compat_msgs[1]["content"], "[Cleared older tool output")
        @test compat_msgs[3]["content"] == big_out

        # 3. Gemini functionResponse format
        gem_msgs = Any[
            Dict{String,Any}(
                "role" => "user",
                "content" => Any[Dict{String,Any}(
                    "functionResponse" => Dict{String,Any}(
                        "name" => "web_fetch",
                        "response" => Dict{String,Any}("result" => big_out),
                    ),
                )],
            ),
            Dict{String,Any}("role" => "assistant", "content" => Any[]),
            Dict{String,Any}(
                "role" => "user",
                "content" => Any[Dict{String,Any}(
                    "functionResponse" => Dict{String,Any}(
                        "name" => "web_fetch",
                        "response" => Dict{String,Any}("result" => big_out),
                    ),
                )],
            ),
        ]
        @test clear_old_tool_results!(gem_msgs; keep_recent = 1, threshold_chars = 500) == 1
        @test startswith(
            gem_msgs[1]["content"][1]["functionResponse"]["response"]["result"],
            "[Cleared older tool output",
        )
        @test gem_msgs[3]["content"][1]["functionResponse"]["response"]["result"] == big_out
    end

    @testset "Async dreaming consolidation & RuntimeState end-to-end integration" begin
        tmp = mktempdir()
        mstore = MemoryStore(; workspace = tmp)

        started_evt = Base.Event()
        release_evt = Base.Event()
        done_evt = Base.Event()
        calls = Ref(0)
        slow_provider = OpenAIProvider(
            api_key = "test",
            base_url = "https://example.test/v1",
            request = (m, u, h, b) -> begin
                calls[] += 1
                notify(started_evt)
                wait(release_evt)
                return HTTP.Response(
                    200,
                    JSON3.write(Dict("id" => "dream_1", "output_text" => "# Dreamed Memory\n- Verified fact")),
                )
            end,
            max_retries = 0,
        )

        dreamer = make_memory_consolidator(
            slow_provider,
            mstore;
            unconsolidated_token_threshold = 10,
            async = true,
        )
        msg = InboundMessage(channel = :test, session_key = "dream:1", user_id = "u1", chat_id = "c1", text = "hi")
        hist = [TurnRecord(:user, repeat("hello world ", 20), uuid4(), nothing, now(UTC))]

        # Returns immediately while provider is still blocked on release_evt
        dreamer(msg, hist)
        # Second immediate call for same session is skipped by in-flight guard
        dreamer(msg, hist)
        wait(started_evt)
        @test isempty(load_memory(mstore, "dream:1"))  # still running in background

        notify(release_evt)
        deadline_dream = time() + 5.0
        while isempty(load_memory(mstore, "dream:1")) && time() < deadline_dream
            sleep(0.02)
        end
        @test calls[] == 1
        @test occursin("Verified fact", load_memory(mstore, "dream:1"))

        # End-to-end RuntimeState: global profile injection + memory_write -> memory_search tool loop
        rt_data = mktempdir()
        rt_ws = mktempdir()
        gstore = GlobalMemoryStore(; data_dir = rt_data)
        save_global_memory!(gstore, "8", "- Lives in Singapore\n- Prefers Julia")

        captured_tools = Ref{Vector{String}}(String[])
        captured_instructions = Ref{String}("")
        llm_step = Ref(0)

        mock_llm =
            (method, url, headers, body) -> begin
                llm_step[] += 1
                payload = JSON3.read(String(body))
                if llm_step[] == 1
                    captured_instructions[] = String(get(payload, :instructions, ""))
                    if haskey(payload, :tools) && payload[:tools] !== nothing
                        captured_tools[] = [String(t[:name]) for t in payload[:tools] if haskey(t, :name)]
                    end
                    return HTTP.Response(
                        200,
                        JSON3.write(
                            Dict(
                                "id" => "resp_rt_1",
                                "output" => Any[Dict(
                                    "type" => "function_call",
                                    "call_id" => "call_mw_1",
                                    "name" => "memory_write",
                                    "arguments" => JSON3.write(
                                        Dict(
                                            "content" => "Target server port is 9091",
                                            "topic" => "server",
                                        ),
                                    ),
                                )],
                            ),
                        ),
                    )
                elseif llm_step[] == 2
                    return HTTP.Response(
                        200,
                        JSON3.write(
                            Dict(
                                "id" => "resp_rt_2",
                                "output" => Any[Dict(
                                    "type" => "function_call",
                                    "call_id" => "call_ms_1",
                                    "name" => "memory_search",
                                    "arguments" => JSON3.write(Dict("query" => "port 9091")),
                                )],
                            ),
                        ),
                    )
                else
                    out_str = String(payload[:input][1][:output])
                    @test occursin("topics/server.md", out_str)
                    @test occursin("9091", out_str)
                    return HTTP.Response(
                        200,
                        JSON3.write(Dict(
                            "id" => "resp_rt_3",
                            "output_text" => "Saved and verified port 9091.",
                        )),
                    )
                end
            end

        sent_texts = String[]
        polled = Ref(false)
        mock_tg =
            (method, url, headers, body) -> begin
                if occursin("getUpdates", url)
                    if !polled[]
                        polled[] = true
                        return HTTP.Response(
                            200,
                            JSON3.write(
                                Dict(
                                    "ok" => true,
                                    "result" => Any[Dict(
                                        "update_id" => 9001,
                                        "message" => Dict(
                                            "message_id" => 1,
                                            "text" => "Remember server port 9091",
                                            "chat" => Dict("id" => 8),
                                            "from" => Dict("id" => 8),
                                        ),
                                    )],
                                ),
                            ),
                        )
                    end
                    return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[])))
                elseif occursin("sendMessage", url)
                    p = JSON3.read(String(body))
                    push!(sent_texts, String(p[:text]))
                    return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 77))))
                end
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => true)))
            end

        tg_client = TelegramClient("tok"; base_url = "https://example.test/botTOK", request = mock_tg)
        ch = TelegramChannel(tg_client; poll_timeout = 0, poll_interval = 0.01, allow_from = ["*"])
        prov = OpenAIProvider(
            api_key = "test",
            base_url = "https://example.openai.test/v1",
            request = mock_llm,
            max_retries = 0,
        )

        agent = Agent(
            prov;
            workspace = rt_ws,
            data_dir = rt_data,
            builtin_tools = BuiltinToolsConfig(enable = false),
            skills = SkillsConfig(enable = false),
            subagents = SubagentConfig(enable = false),
            enable_cron = false,
            memory = MemoryConfig(enable = true, enable_consolidation = false, enable_memory_tools = true),
        )
        rt = RuntimeState(ch, agent)
        start!(rt)
        deadline = time() + 5.0
        while isempty(sent_texts) && time() < deadline
            sleep(0.05)
        end
        shutdown!(rt)

        @test !isempty(sent_texts)
        @test occursin("9091", sent_texts[end])
        @test "memory_search" in captured_tools[]
        @test "memory_get" in captured_tools[]
        @test "memory_write" in captured_tools[]
        @test "sessions_search" in captured_tools[]
        @test "sessions_read" in captured_tools[]
        # Verifies global profile injection bug fix + memory guidance notice
        @test occursin("Lives in Singapore", captured_instructions[])
        @test occursin("Persistent Memory & Recall", captured_instructions[])
    end

    @testset "Codex PR #39 regressions: non-contiguous turn IDs, concurrent memory_write, and atomic state" begin
        # 1. Non-contiguous dropped turns: small A fits while large B drops; later both A and B drop.
        # Must fold A (and NOT re-summarize B or skip A).
        tmp1 = mktempdir()
        mstore1 = MemoryStore(; workspace = tmp1)
        sum_prompts = String[]
        mock_req1 =
            (method, url, headers, body) -> begin
                payload = JSON3.read(String(body))
                instr = String(get(payload, :instructions, ""))
                if occursin("rolling summary", lowercase(instr))
                    txt = String(payload[:input][1][:content][1][:text])
                    push!(sum_prompts, txt)
                    return HTTP.Response(
                        200,
                        JSON3.write(
                            Dict(
                                "id" => "s_$(length(sum_prompts))",
                                "output_text" => "RollingSummary_$(length(sum_prompts))",
                            ),
                        ),
                    )
                end
                return HTTP.Response(200, JSON3.write(Dict("id" => "main", "output_text" => "ok")))
            end
        prov1 =
            OpenAIProvider(api_key = "test", base_url = "https://example.test/v1", request = mock_req1, max_retries = 0)
        proc1 = make_llm_processor(
            prov1;
            system_prompt = "Sys.",
            memory_store = mstore1,
            max_context_tokens = 120,
            enable_history_summarization = true,
        )

        turn_a = TurnRecord(:user, "TURN_A_SMALL_FACT", uuid4(), nothing, now(UTC))
        turn_b = TurnRecord(:assistant, "TURN_B_HUGE " * repeat("filler ", 140), uuid4(), nothing, now(UTC))
        # ~116 tokens: fits inside max_context_tokens=120 alone with Sys.+hi (118 <= 120), pushing turn_a (5 tokens) out
        turn_c = TurnRecord(:user, "TURN_C_MEDIUM " * repeat("recent ", 64), uuid4(), nothing, now(UTC))
        msg1 = InboundMessage(channel = :test, session_key = "noncontig:1", user_id = "u1", chat_id = "c1", text = "hi")

        # Step 1: [A (small), B (huge)] -> B is dropped while A still fits in budget
        proc1(msg1, [turn_a, turn_b])
        @test length(sum_prompts) == 1
        @test occursin("TURN_B_HUGE", sum_prompts[1])
        @test !occursin("TURN_A_SMALL_FACT", sum_prompts[1])
        st_nc1 = load_memory_state(mstore1, "noncontig:1")
        @test st_nc1.compacted_turn_ids == [string(turn_b.message_id)]

        # Step 2: [A (small), B (huge), C (medium)] -> now both A and B are dropped.
        # Only A should be sent as delta alongside RollingSummary_1 (B must not be re-summarized, A must not be skipped).
        proc1(msg1, [turn_a, turn_b, turn_c])
        @test length(sum_prompts) == 2
        @test occursin("Prior rolling summary:\nRollingSummary_1", sum_prompts[2])
        @test occursin("TURN_A_SMALL_FACT", sum_prompts[2])
        @test !occursin("TURN_B_HUGE", sum_prompts[2])
        st_nc2 = load_memory_state(mstore1, "noncontig:1")
        @test Set(st_nc2.compacted_turn_ids) == Set([string(turn_a.message_id), string(turn_b.message_id)])

        # Step 3: repeating [A, B, C] hits exact turn-ID cache with 0 extra summarizer calls
        proc1(msg1, [turn_a, turn_b, turn_c])
        @test length(sum_prompts) == 2

        # 2a. Concurrent append_memory_note! during in-flight consolidation is preserved
        tmp2 = mktempdir()
        mstore2 = MemoryStore(; workspace = tmp2)
        save_memory!(mstore2, "race:append", "# Initial Memory\n- Old fact")
        started_a = Base.Event()
        release_a = Base.Event()
        prov2 = OpenAIProvider(
            api_key = "test",
            base_url = "https://example.test/v1",
            request = (m, u, h, b) -> begin
                notify(started_a)
                wait(release_a)
                return HTTP.Response(
                    200,
                    JSON3.write(Dict(
                            "id" => "c_app",
                            "output_text" => "# Consolidated Memory\n- Dreamed fact",
                        )),
                )
            end,
            max_retries = 0,
        )
        hist2 = [TurnRecord(:user, repeat("topic detail ", 25), uuid4(), nothing, now(UTC))]
        t_app = @async consolidate_session_memory!(
            prov2,
            mstore2,
            "race:append",
            hist2;
            config = MemoryConsolidatorConfig(unconsolidated_token_threshold = 10),
        )
        wait(started_a)
        append_memory_note!(mstore2, "race:append", "Live tool note added mid-dream"; timestamp = DateTime(2026, 6, 15))
        notify(release_a)
        res_app = fetch(t_app)
        @test res_app.consolidated
        merged_mem = load_memory(mstore2, "race:append")
        @test occursin("Dreamed fact", merged_mem)
        @test occursin("Live tool note added mid-dream", merged_mem)

        # 2b. Concurrent full replacement of MEMORY.md during in-flight consolidation is never clobbered
        save_memory!(mstore2, "race:replace", "# Original Memory")
        started_r = Base.Event()
        release_r = Base.Event()
        prov2b = OpenAIProvider(
            api_key = "test",
            base_url = "https://example.test/v1",
            request = (m, u, h, b) -> begin
                notify(started_r)
                wait(release_r)
                return HTTP.Response(
                    200,
                    JSON3.write(Dict(
                        "id" => "c_rep",
                        "output_text" => "# Stale Dream Overwrite",
                    )),
                )
            end,
            max_retries = 0,
        )
        t_rep = @async consolidate_session_memory!(
            prov2b,
            mstore2,
            "race:replace",
            hist2;
            config = MemoryConsolidatorConfig(unconsolidated_token_threshold = 10),
        )
        wait(started_r)
        save_memory!(mstore2, "race:replace", "# User Explicit Replacement")
        notify(release_r)
        res_rep = fetch(t_rep)
        @test !res_rep.consolidated
        @test res_rep.reason === :concurrent_modification
        @test load_memory(mstore2, "race:replace") == "# User Explicit Replacement"
        @test load_memory_state(mstore2, "race:replace").last_consolidated == 0

        # 3. Concurrent dreaming advancing last_consolidated during compaction LLM call is NOT overwritten
        tmp3 = mktempdir()
        mstore3 = MemoryStore(; workspace = tmp3)
        save_memory_state!(mstore3, "race:state", MemoryState(2, 0))
        prov3 = OpenAIProvider(
            api_key = "test",
            base_url = "https://example.test/v1",
            request = (m, u, h, body) -> begin
                payload = JSON3.read(String(body))
                instr = String(get(payload, :instructions, ""))
                if occursin("rolling summary", lowercase(instr))
                    # Simulate background dreamer finishing while summarizer request is in flight
                    update_memory_state!(mstore3, "race:state") do st
                        MemoryState(9, 0, st.compaction_summary, st.compacted_up_to, st.compacted_turn_ids)
                    end
                    return HTTP.Response(
                        200,
                        JSON3.write(Dict("id" => "s_race", "output_text" => "Compacted summary")),
                    )
                end
                return HTTP.Response(200, JSON3.write(Dict("id" => "m_race", "output_text" => "done")))
            end,
            max_retries = 0,
        )
        proc3 = make_llm_processor(
            prov3;
            system_prompt = "Sys.",
            memory_store = mstore3,
            max_context_tokens = 100,
            enable_history_summarization = true,
        )
        msg3 = InboundMessage(channel = :test, session_key = "race:state", user_id = "u1", chat_id = "c1", text = "now")
        h3 = [
            TurnRecord(:user, repeat("long turn ", 120), uuid4(), nothing, now(UTC)),
            TurnRecord(:user, "short", uuid4(), nothing, now(UTC)),
        ]
        proc3(msg3, h3)
        st_final = load_memory_state(mstore3, "race:state")
        @test st_final.last_consolidated == 9
        @test st_final.compaction_summary == "Compacted summary"
        @test st_final.compacted_turn_ids == [string(h3[1].message_id)]
    end
end

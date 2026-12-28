using Base64

@testset "Multimodal: Inbound Media Hydration (Telegram & Discord)" begin
    @testset "Telegram normalize_update preserves tg://file/ URI and filenames" begin
        update = Dict{Symbol,Any}(
            :update_id => 501,
            :message => Dict{Symbol,Any}(
                :message_id => 11,
                :chat => Dict{Symbol,Any}(:id => 42, :type => "private"),
                :from => Dict{Symbol,Any}(:id => 42),
                :caption => "Check this invoice",
                :photo => Any[
                    Dict{Symbol,Any}(:file_id => "small_id"),
                    Dict{Symbol,Any}(:file_id => "large_photo_id"),
                ],
                :document => Dict{Symbol,Any}(
                    :file_id => "doc_file_id",
                    :file_name => "invoice.pdf",
                    :mime_type => "application/pdf",
                ),
                :voice => Dict{Symbol,Any}(
                    :file_id => "voice_file_id",
                    :mime_type => "audio/ogg",
                ),
            ),
        )

        msg = normalize_update(update)
        @test msg !== nothing
        @test message_text(msg) == "Check this invoice"
        bins = [p for p in msg.content_parts if p isa BinaryPart]
        @test length(bins) == 3
        @test bins[1].media_type == "image/jpeg"
        @test bins[1].url == "tg://file/large_photo_id"
        @test bins[1].filename == "photo.jpg"
        @test bins[1].bytes === nothing

        @test bins[2].media_type == "application/pdf"
        @test bins[2].url == "tg://file/doc_file_id"
        @test bins[2].filename == "invoice.pdf"

        @test bins[3].media_type == "audio/ogg"
        @test bins[3].url == "tg://file/voice_file_id"
        @test bins[3].filename == "voice.ogg"
    end

    @testset "Telegram get_file, download_file, and hydrate_media (polling + webhook)" begin
        seen_urls = String[]
        fake_jpeg = UInt8[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]
        mock_tg = function (method, url, headers, body)
            push!(seen_urls, url)
            if endswith(url, "/getFile")
                payload = JSON3.read(String(body))
                fid = String(payload[:file_id])
                if fid == "huge_id"
                    return HTTP.Response(
                        200,
                        JSON3.write(
                            Dict(
                                "ok" => true,
                                "result" =>
                                    Dict("file_id" => fid, "file_size" => 9999, "file_path" => "photos/huge.jpg"),
                            ),
                        ),
                    )
                end
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "ok" => true,
                            "result" => Dict(
                                "file_id" => fid,
                                "file_size" => length(fake_jpeg),
                                "file_path" => "photos/pic.jpg",
                            ),
                        ),
                    ),
                )
            elseif occursin("/file/botTESTTOK/photos/pic.jpg", url)
                return HTTP.Response(200, fake_jpeg)
            end
            return HTTP.Response(404, "not found")
        end

        client = TelegramClient("TESTTOK"; base_url = "https://api.telegram.org/botTESTTOK", request = mock_tg)
        downloaded = download_file(client, "pic_1"; max_bytes = 1024)
        @test downloaded == fake_jpeg
        @test any(u -> endswith(u, "/botTESTTOK/getFile"), seen_urls)
        @test any(u -> endswith(u, "/file/botTESTTOK/photos/pic.jpg"), seen_urls)

        @test_throws ArgumentError download_file(client, "huge_id"; max_bytes = 100)

        # hydrate_media on TelegramChannel and TelegramWebhookChannel
        ch = TelegramChannel(client)
        wh = TelegramWebhookChannel(client; url = "https://example.test/webhook")
        raw_msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:42",
            user_id = "42",
            chat_id = "42",
            content_parts = ContentPart[
                TextPart("describe"),
                BinaryPart("image/jpeg", "tg://file/pic_1", nothing, "photo.jpg"),
                BinaryPart("image/jpeg", "tg://file/huge_id", nothing, "huge.jpg"),
            ],
        )

        hydrated = hydrate_media(ch, raw_msg; max_bytes = 100)
        @test hydrated.content_parts[1] == TextPart("describe")
        @test hydrated.content_parts[2] isa BinaryPart
        @test hydrated.content_parts[2].bytes == fake_jpeg
        @test hydrated.content_parts[2].url === nothing
        @test hydrated.content_parts[2].filename == "photo.jpg"
        # Oversized attachment fails gracefully without breaking hydration of valid parts
        @test hydrated.content_parts[3].bytes === nothing

        hydrated_wh = hydrate_media(wh, raw_msg; max_bytes = 100)
        @test hydrated_wh.content_parts[2].bytes == fake_jpeg
    end

    @testset "Discord discord_download_attachment and hydrate_media" begin
        cdn_bytes = UInt8[0x89, 0x50, 0x4E, 0x47]
        captured_headers = Ref{Any}(nothing)
        mock_dc = function (method, url, headers, body)
            captured_headers[] = headers
            if url == "https://cdn.discordapp.com/attachments/1/2/chart.png"
                return HTTP.Response(200, cdn_bytes)
            elseif url == "https://cdn.discordapp.com/attachments/1/2/big.bin"
                return HTTP.Response(200, zeros(UInt8, 500))
            end
            return HTTP.Response(404, "not found")
        end
        client = DiscordClient("secret-bot-token"; request = mock_dc)
        bytes = discord_download_attachment(
            client,
            "https://cdn.discordapp.com/attachments/1/2/chart.png";
            max_bytes = 1024,
        )
        @test bytes == cdn_bytes
        # Bot Authorization header must NOT be sent to CDN attachment URLs
        @test !any(p -> lowercase(p.first) == "authorization", captured_headers[])
        @test_throws ArgumentError discord_download_attachment(client, "file:///etc/passwd")
        @test_throws ArgumentError discord_download_attachment(
            client,
            "https://cdn.discordapp.com/attachments/1/2/big.bin";
            max_bytes = 100,
        )

        ch = DiscordChannel(client)
        msg = InboundMessage(
            channel = :discord,
            session_key = "discord:dm:1",
            user_id = "u1",
            chat_id = "c1",
            content_parts = ContentPart[
                BinaryPart("image/png", "https://cdn.discordapp.com/attachments/1/2/chart.png", nothing, "chart.png"),
            ],
        )
        hydrated = hydrate_media(ch, msg; max_bytes = 1024)
        @test hydrated.content_parts[1].bytes == cdn_bytes
        @test hydrated.content_parts[1].filename == "chart.png"
    end
end

@testset "Multimodal: Outbound Media Uploads (Telegram & Discord)" begin
    @testset "Telegram multipart send_photo/send_document/send_voice and make_telegram_sender" begin
        calls = Any[]
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            ct = ""
            for (k, v) in headers
                lowercase(k) == "content-type" && (ct = v)
            end
            push!(calls, (endpoint = endpoint, content_type = ct, body = body))
            return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 555))))
        end

        client = TelegramClient("tok"; request = mock_tg)
        png_bytes = UInt8[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A]
        send_photo(client, "42", png_bytes; filename = "plot.png", media_type = "image/png", caption = "<b>Chart</b>")
        @test calls[end].endpoint == "sendPhoto"
        @test startswith(calls[end].content_type, "multipart/form-data; boundary=")
        body_str = String(copy(calls[end].body))
        @test occursin("name=\"chat_id\"\r\n\r\n42", body_str)
        @test occursin("name=\"photo\"; filename=\"plot.png\"", body_str)
        @test occursin("Content-Type: image/png", body_str)
        @test occursin("<b>Chart</b>", body_str)

        # URL mode uses JSON
        send_document(client, "42", "https://example.test/doc.pdf"; caption = "PDF link", parse_mode = nothing)
        @test calls[end].endpoint == "sendDocument"
        @test calls[end].content_type == "application/json"
        doc_payload = JSON3.read(String(calls[end].body))
        @test doc_payload[:document] == "https://example.test/doc.pdf"

        # make_telegram_sender sends single BinaryPart + short caption together via sendPhoto
        empty!(calls)
        sender = make_telegram_sender(client)
        out_img = OutboundMessage(
            channel = :telegram,
            session_key = "telegram:42",
            chat_id = "42",
            content_parts = ContentPart[
                TextPart("Here is **your** chart"),
                BinaryPart("image/png", nothing, png_bytes, "chart.png"),
            ],
            format = :markdown,
        )
        sender(out_img)
        @test length(calls) == 1
        @test calls[1].endpoint == "sendPhoto"
        @test occursin("<b>your</b>", String(copy(calls[1].body)))

        # Voice attachment dispatches to sendVoice
        empty!(calls)
        out_voice = OutboundMessage(
            channel = :telegram,
            session_key = "telegram:42",
            chat_id = "42",
            content_parts = ContentPart[BinaryPart("audio/ogg", nothing, UInt8[0x4F, 0x67, 0x67, 0x53], "reply.ogg")],
            format = :plain,
        )
        sender(out_voice)
        @test length(calls) == 1
        @test calls[1].endpoint == "sendVoice"
    end

    @testset "Discord multipart discord_send_file and make_discord_sender" begin
        calls = Any[]
        mock_dc = function (method, url, headers, body)
            ct = ""
            has_auth = false
            for (k, v) in headers
                lowercase(k) == "content-type" && (ct = v)
                lowercase(k) == "authorization" && (has_auth = true)
            end
            push!(calls, (method = method, url = url, content_type = ct, has_auth = has_auth, body = body))
            return HTTP.Response(200, JSON3.write(Dict("id" => "dc_att_1")))
        end

        client = DiscordClient("dc-tok"; request = mock_dc)
        sender = make_sender(DiscordChannel(client))
        csv_bytes = Vector{UInt8}("a,b\n1,2\n")
        msg = OutboundMessage(
            channel = :discord,
            session_key = "discord:dm:9",
            chat_id = "chan_9",
            content_parts = ContentPart[
                TextPart("# Report"),
                BinaryPart("text/csv", nothing, csv_bytes, "report.csv"),
            ],
            format = :markdown,
        )
        sender(msg)
        @test length(calls) == 1
        @test calls[1].method == "POST"
        @test endswith(calls[1].url, "/channels/chan_9/messages")
        @test calls[1].has_auth === true
        @test startswith(calls[1].content_type, "multipart/form-data; boundary=")
        body_str = String(copy(calls[1].body))
        @test occursin("name=\"payload_json\"", body_str)
        @test occursin("**Report**", body_str)
        @test occursin("name=\"files[0]\"; filename=\"report.csv\"", body_str)
        @test occursin("a,b\n1,2\n", body_str)
    end
end

@testset "Multimodal: Voice Transcription & Cross-Provider Mapping" begin
    @testset "transcribe_audio sends multipart POST /audio/transcriptions" begin
        captured = Ref{Any}(nothing)
        mock_stt = function (method, url, headers, body)
            captured[] = (method = method, url = url, headers = headers, body = body)
            return HTTP.Response(200, JSON3.write(Dict("text" => "  remind me at 9am  ")))
        end

        txt = transcribe_audio(
            UInt8[0x4F, 0x67, 0x67, 0x53];
            api_key = "sk-test",
            model = "gpt-4o-mini-transcribe",
            base_url = "https://api.openai.com/v1",
            filename = "voice.ogg",
            media_type = "audio/ogg",
            language = "en",
            request = mock_stt,
        )
        @test txt == "remind me at 9am"
        @test captured[].method == "POST"
        @test captured[].url == "https://api.openai.com/v1/audio/transcriptions"
        @test any(p -> lowercase(p.first) == "authorization" && p.second == "Bearer sk-test", captured[].headers)
        body_str = String(copy(captured[].body))
        @test occursin("name=\"model\"\r\n\r\ngpt-4o-mini-transcribe", body_str)
        @test occursin("name=\"language\"\r\n\r\nen", body_str)
        @test occursin("name=\"file\"; filename=\"voice.ogg\"", body_str)

        # Error status raises OpenAIAPIError
        mock_err = (m, u, h, b) -> HTTP.Response(401, JSON3.write(Dict("error" => Dict("message" => "invalid key"))))
        @test_throws OpenAIAPIError transcribe_audio(UInt8[0x01]; api_key = "bad", request = mock_err)
    end

    @testset "Cross-provider mapping: tg:// guard, text file decode, audio sanitization, Gemini inlineData" begin
        # 1. Unhydrated tg:// URL never leaks to provider payload
        unhydrated_msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:1",
            user_id = "1",
            chat_id = "1",
            content_parts = ContentPart[BinaryPart("image/jpeg", "tg://file/raw_fid", nothing, "photo.jpg")],
        )
        ctx = build_context("sys", TurnRecord[], unhydrated_msg)
        items = ctx.messages[1]["content"]
        @test length(items) == 1
        @test items[1]["type"] == "input_text"
        @test !occursin("tg://", items[1]["text"])
        @test occursin("photo.jpg", items[1]["text"])

        # 2. OpenAICompatProvider decodes UTF-8 text attachments inline and forwards image_url data URLs
        captured_compat = Ref{Any}(nothing)
        compat = OpenAICompatProvider(
            base_url = "https://api.x.ai/v1",
            model = "grok-4",
            api_key = "xai-k",
            request = (m, u, h, b) -> begin
                captured_compat[] = JSON3.read(String(b))
                HTTP.Response(
                    200,
                    JSON3.write(
                        Dict("id" => "c1", "choices" => Any[Dict("message" => Dict("content" => "ok"))]),
                    ),
                )
            end,
            max_retries = 0,
        )
        csv_msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:1",
            user_id = "1",
            chat_id = "1",
            content_parts = ContentPart[
                TextPart("Summarize"),
                BinaryPart("image/png", nothing, UInt8[0x89, 0x50], "img.png"),
                BinaryPart("text/csv", nothing, Vector{UInt8}("col1,col2\n10,20"), "data.csv"),
            ],
        )
        ctx_csv = build_context("sys", TurnRecord[], csv_msg)
        chat_completion(compat, ctx_csv.messages; instructions = ctx_csv.instructions)
        user_msg = captured_compat[][:messages][end]
        content_parts = user_msg[:content]
        @test any(
            p -> p[:type] == "image_url" && startswith(p[:image_url][:url], "data:image/png;base64,"),
            content_parts,
        )
        @test any(
            p -> p[:type] == "text" && occursin("col1,col2", p[:text]) && occursin("data.csv", p[:text]),
            content_parts,
        )

        # 3. OpenAIProvider sanitizes audio/* input_file instead of sending unsupported audio bytes
        captured_oai = Ref{Any}(nothing)
        oai = OpenAIProvider(
            api_key = "sk-test",
            request = (m, u, h, b) -> begin
                captured_oai[] = JSON3.read(String(b))
                HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "r1",
                            "output" => Any[Dict(
                                "type" => "message",
                                "content" => Any[Dict("type" => "output_text", "text" => "heard")],
                            )],
                        ),
                    ),
                )
            end,
            max_retries = 0,
        )
        voice_msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:1",
            user_id = "1",
            chat_id = "1",
            content_parts = ContentPart[
                BinaryPart("audio/ogg", nothing, UInt8[0x4F, 0x67, 0x67, 0x53], "voice.ogg"),
                TextPart("[Voice transcript]: hello world"),
            ],
        )
        ctx_voice = build_context("sys", TurnRecord[], voice_msg)
        chat_completion(oai, ctx_voice.messages; instructions = ctx_voice.instructions)
        oai_parts = captured_oai[][:input][1][:content]
        @test !any(p -> p[:type] == "input_file", oai_parts)
        @test any(p -> p[:type] == "input_text" && occursin("hello world", p[:text]), oai_parts)

        # 4. GeminiProvider sends BOTH image and audio bytes natively via inlineData
        captured_gem = Ref{Any}(nothing)
        gem = GeminiProvider(
            api_key = "gem-k",
            request = (m, u, h, b) -> begin
                captured_gem[] = JSON3.read(String(b))
                HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "candidates" => Any[
                                Dict(
                                "content" => Dict("role" => "model", "parts" => Any[Dict("text" => "saw and heard")]),
                            ),
                            ],
                        ),
                    ),
                )
            end,
            max_retries = 0,
        )
        gem_msg = InboundMessage(
            channel = :telegram,
            session_key = "telegram:1",
            user_id = "1",
            chat_id = "1",
            content_parts = ContentPart[
                BinaryPart("image/jpeg", nothing, UInt8[0xFF, 0xD8], "photo.jpg"),
                BinaryPart("audio/ogg", nothing, UInt8[0x4F, 0x67, 0x67, 0x53], "voice.ogg"),
            ],
        )
        ctx_gem = build_context("sys", TurnRecord[], gem_msg)
        chat_completion(gem, ctx_gem.messages; instructions = ctx_gem.instructions)
        gem_parts = captured_gem[][:contents][1][:parts]
        @test any(p -> haskey(p, :inlineData) && p[:inlineData][:mimeType] == "image/jpeg", gem_parts)
        @test any(p -> haskey(p, :inlineData) && p[:inlineData][:mimeType] == "audio/ogg", gem_parts)
    end
end

@testset "Multimodal: send_file Builtin Tool & MultimodalConfig" begin
    @testset "MultimodalConfig defaults and validation" begin
        mm = MultimodalConfig()
        @test mm.enable_media_download === true
        @test mm.max_media_bytes == 20 * 1024 * 1024
        @test mm.enable_voice_transcription === true
        @test mm.transcription_model == "gpt-4o-mini-transcribe"
        @test_throws ArgumentError MultimodalConfig(max_media_bytes = 0)
    end

    @testset "send_file tool reads workspace file, infers MIME, and enforces workspace restriction" begin
        mktempdir() do dir
            png_path = joinpath(dir, "chart.png")
            write(png_path, UInt8[0x89, 0x50, 0x4E, 0x47])
            sent = Any[]
            reg = ToolRegistry()
            register_builtin_tools!(
                reg;
                workspace = dir,
                restrict_to_workspace = true,
                send_media_fn = (chat_id, part; caption = nothing) ->
                    push!(sent, (chat_id = chat_id, part = part, caption = caption)),
                max_media_bytes = 1024,
            )

            res = dispatch_tool(
                reg,
                "send_file",
                Dict{String,Any}("chat_id" => "42", "path" => "chart.png", "caption" => "Latest chart"),
            )
            @test occursin("Sent chart.png", res)
            @test length(sent) == 1
            @test sent[1].chat_id == "42"
            @test sent[1].part.media_type == "image/png"
            @test sent[1].part.filename == "chart.png"
            @test sent[1].part.bytes == UInt8[0x89, 0x50, 0x4E, 0x47]
            @test sent[1].caption == "Latest chart"

            # Path outside workspace is blocked when restrict_to_workspace=true
            esc = dispatch_tool(reg, "send_file", Dict{String,Any}("chat_id" => "42", "path" => "../outside.png"))
            @test startswith(esc, "Error:")
        end
    end
end

@testset "Multimodal: End-to-End RuntimeState (Photo, Voice STT, Gemini Native Audio, send_file)" begin
    @testset "Telegram photo + voice note hydrated and transcribed in RuntimeState" begin
        fake_png = UInt8[0x89, 0x50, 0x4E, 0x47]
        fake_ogg = UInt8[0x4F, 0x67, 0x67, 0x53]
        poll_no = Ref(0)
        tg_sent = Any[]
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            if endpoint == "getUpdates"
                poll_no[] += 1
                if poll_no[] == 1
                    upd = Dict(
                        "update_id" => 1,
                        "message" => Dict(
                            "message_id" => 10,
                            "chat" => Dict("id" => 42, "type" => "private"),
                            "from" => Dict("id" => 42),
                            "photo" => Any[Dict("file_id" => "photo_rt_1")],
                            "voice" => Dict("file_id" => "voice_rt_1", "mime_type" => "audio/ogg"),
                        ),
                    )
                    return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[upd])))
                end
                sleep(0.05)
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[])))
            elseif endpoint == "getFile"
                p = JSON3.read(String(body))
                fid = String(p[:file_id])
                fp = fid == "photo_rt_1" ? "photos/p.jpg" : "voice/v.ogg"
                return HTTP.Response(
                    200,
                    JSON3.write(Dict("ok" => true, "result" => Dict("file_id" => fid, "file_path" => fp))),
                )
            elseif occursin("/file/bot", url)
                return endswith(url, ".jpg") ? HTTP.Response(200, fake_png) : HTTP.Response(200, fake_ogg)
            elseif endpoint == "sendChatAction"
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => true)))
            else
                body_str = body isa AbstractString ? String(body) : String(copy(body))
                push!(tg_sent, (endpoint = endpoint, body = body_str))
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 800))))
            end
        end

        seen_llm_input = Ref{Any}(nothing)
        stt_called = Ref(false)
        llm_call_no = Ref(0)
        mock_openai = function (method, url, headers, body)
            if endswith(url, "/audio/transcriptions")
                stt_called[] = true
                return HTTP.Response(200, JSON3.write(Dict("text" => "what is in this photo?")))
            end
            llm_call_no[] += 1
            parsed_req = JSON3.read(String(body))
            if llm_call_no[] == 1
                seen_llm_input[] = parsed_req[:input]
                # Trigger send_file tool to also verify outbound multipart photo delivery
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "resp_mm_1",
                            "output" => Any[
                                Dict(
                                "type" => "function_call",
                                "call_id" => "fc_send_1",
                                "name" => "send_file",
                                "arguments" => JSON3.write(
                                    Dict("chat_id" => "42", "path" => "out.png", "caption" => "Annotated!"),
                                ),
                            ),
                            ],
                        ),
                    ),
                )
            end
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "id" => "resp_mm_2",
                        "output" => Any[
                            Dict(
                            "type" => "message",
                            "content" => Any[Dict("type" => "output_text", "text" => "Sent the annotated chart!")],
                        ),
                        ],
                    ),
                ),
            )
        end

        mktempdir() do dir
            write(joinpath(dir, "out.png"), fake_png)
            ch = TelegramChannel(
                TelegramClient("tok"; request = mock_tg);
                poll_timeout = 0,
                poll_interval = 0.02,
                allow_from = ["*"],
            )
            provider = OpenAIProvider(api_key = "sk-rt", request = mock_openai, max_retries = 0)
            agent = Agent(
                provider;
                workspace = dir,
                data_dir = joinpath(dir, "data"),
                enable_builtin_tools = true,
                enable_builtin_skills = false,
                enable_memory = false,
                enable_cron = false,
                enable_subagents = false,
                multimodal = MultimodalConfig(enable_media_download = true, enable_voice_transcription = true),
            )
            rt = RuntimeState([ch], agent)
            start!(rt)
            try
                deadline = time() + 8.0
                while time() < deadline
                    any(
                        c -> c.endpoint == "sendMessage" && occursin("Sent the annotated chart!", c.body),
                        tg_sent,
                    ) && break
                    sleep(0.05)
                end
            finally
                shutdown!(rt)
            end

            @test stt_called[] === true
            @test seen_llm_input[] !== nothing
            user_content = seen_llm_input[][1][:content]
            @test any(
                p -> p[:type] == "input_image" && startswith(p[:image_url], "data:image/jpeg;base64,"),
                user_content,
            )
            @test any(
                p -> p[:type] == "input_text" && occursin("[Voice transcript]: what is in this photo?", p[:text]),
                user_content,
            )
            @test !any(p -> p[:type] == "input_file", user_content)
            # Outbound send_file uploaded out.png via sendPhoto!
            @test any(c -> c.endpoint == "sendPhoto" && occursin("out.png", c.body), tg_sent)
            @test any(
                c -> c.endpoint == "sendMessage" && occursin("Sent the annotated chart!", c.body),
                tg_sent,
            )
        end
    end

    @testset "Telegram voice note sent natively as inlineData to GeminiProvider without external STT" begin
        fake_ogg = UInt8[0x4F, 0x67, 0x67, 0x53, 0x00, 0x02]
        poll_no = Ref(0)
        tg_sent = Any[]
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            if endpoint == "getUpdates"
                poll_no[] += 1
                if poll_no[] == 1
                    upd = Dict(
                        "update_id" => 1,
                        "message" => Dict(
                            "message_id" => 12,
                            "chat" => Dict("id" => 99, "type" => "private"),
                            "from" => Dict("id" => 99),
                            "voice" => Dict("file_id" => "gem_voice_1", "mime_type" => "audio/ogg"),
                        ),
                    )
                    return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[upd])))
                end
                sleep(0.05)
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[])))
            elseif endpoint == "getFile"
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict("ok" => true, "result" => Dict("file_id" => "gem_voice_1", "file_path" => "voice/v.ogg")),
                    ),
                )
            elseif occursin("/file/bot", url)
                return HTTP.Response(200, fake_ogg)
            elseif endpoint == "sendChatAction"
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => true)))
            else
                body_str = body isa AbstractString ? String(body) : String(copy(body))
                push!(tg_sent, (endpoint = endpoint, body = body_str))
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 801))))
            end
        end

        seen_gem_req = Ref{Any}(nothing)
        mock_gem = function (method, url, headers, body)
            seen_gem_req[] = JSON3.read(String(body))
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "candidates" => Any[
                            Dict(
                            "content" => Dict(
                                "role" => "model",
                                "parts" => Any[Dict("text" => "Heard your voice note!")],
                            ),
                        ),
                        ],
                    ),
                ),
            )
        end

        mktempdir() do dir
            ch = TelegramChannel(
                TelegramClient("tok"; request = mock_tg);
                poll_timeout = 0,
                poll_interval = 0.02,
                allow_from = ["*"],
            )
            provider = GeminiProvider(api_key = "gem-k", request = mock_gem, max_retries = 0)
            agent = Agent(
                provider;
                workspace = dir,
                data_dir = joinpath(dir, "data"),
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
                    any(c -> c.endpoint == "sendMessage" && occursin("Heard your voice note!", c.body), tg_sent) &&
                        break
                    sleep(0.05)
                end
            finally
                shutdown!(rt)
            end

            @test seen_gem_req[] !== nothing
            parts = seen_gem_req[][:contents][1][:parts]
            @test any(
                p ->
                    haskey(p, :inlineData) && p[:inlineData][:mimeType] == "audio/ogg" &&
                    p[:inlineData][:data] == base64encode(fake_ogg),
                parts,
            )
            @test any(c -> c.endpoint == "sendMessage" && occursin("Heard your voice note!", c.body), tg_sent)
        end
    end

    @testset "Voice transcript is persisted in SessionStore history for follow-up turns" begin
        fake_ogg = UInt8[0x4F, 0x67, 0x67, 0x53]
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            if endpoint == "getUpdates"
                sleep(0.05)
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[])))
            elseif endpoint == "getFile"
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict("ok" => true, "result" => Dict("file_id" => "v_hist", "file_path" => "voice/h.ogg")),
                    ),
                )
            elseif occursin("/file/bot", url)
                return HTTP.Response(200, fake_ogg)
            elseif endpoint == "sendChatAction"
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => true)))
            else
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Dict("message_id" => 802))))
            end
        end
        mock_oai = function (method, url, headers, body)
            if endswith(url, "/audio/transcriptions")
                return HTTP.Response(200, JSON3.write(Dict("text" => "my favorite coffee is flat white")))
            end
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "id" => "resp_h1",
                        "output" => Any[
                            Dict(
                            "type" => "message",
                            "content" => Any[Dict("type" => "output_text", "text" => "Noted!")],
                        ),
                        ],
                    ),
                ),
            )
        end

        mktempdir() do dir
            ch = TelegramChannel(TelegramClient("tok"; request = mock_tg); allow_from = ["*"])
            provider = OpenAIProvider(api_key = "sk-h", request = mock_oai, max_retries = 0)
            agent = Agent(
                provider;
                workspace = dir,
                data_dir = joinpath(dir, "data"),
                enable_builtin_tools = false,
                enable_builtin_skills = false,
                enable_memory = false,
                enable_cron = false,
                enable_subagents = false,
            )
            rt = RuntimeState([ch], agent)
            start!(rt)
            try
                voice_msg = InboundMessage(
                    channel = :telegram,
                    session_key = "telegram:55",
                    user_id = "55",
                    chat_id = "55",
                    content_parts = ContentPart[BinaryPart("audio/ogg", "tg://file/v_hist", nothing, "voice.ogg")],
                )
                try_publish_inbound!(rt.hub, voice_msg)
                deadline = time() + 8.0
                while time() < deadline
                    hist = load_history(rt.store, "telegram:55")
                    length(hist) >= 2 && break
                    sleep(0.05)
                end
            finally
                shutdown!(rt)
            end

            hist = load_history(rt.store, "telegram:55")
            @test length(hist) == 2
            @test hist[1].role == :user
            @test occursin("[Voice transcript]: my favorite coffee is flat white", hist[1].text)
            @test hist[2].role == :assistant
            @test hist[2].text == "Noted!"
        end
    end

    @testset "Multi-channel send_file routes to invoking Discord channel when Telegram is registered first" begin
        tg_uploads = Ref(0)
        dc_uploads = String[]
        mock_tg = function (method, url, headers, body)
            endpoint = last(split(url, '/'))
            if endpoint == "getUpdates"
                sleep(0.05)
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => Any[])))
            elseif endpoint == "sendChatAction"
                return HTTP.Response(200, JSON3.write(Dict("ok" => true, "result" => true)))
            end
            tg_uploads[] += 1
            return HTTP.Response(
                400,
                JSON3.write(Dict("ok" => false, "error_code" => 400, "description" => "wrong channel")),
            )
        end
        mock_dc = function (method, url, headers, body)
            if endswith(url, "/typing")
                return HTTP.Response(204, "")
            end
            body_str = body isa AbstractString ? String(body) : String(copy(body))
            push!(dc_uploads, body_str)
            return HTTP.Response(200, JSON3.write(Dict("id" => "dc_ok_1")))
        end

        llm_step = Ref(0)
        mock_oai = function (method, url, headers, body)
            llm_step[] += 1
            if llm_step[] == 1
                return HTTP.Response(
                    200,
                    JSON3.write(
                        Dict(
                            "id" => "r_mc_1",
                            "output" => Any[
                                Dict(
                                "type" => "function_call",
                                "call_id" => "fc_dc_1",
                                "name" => "send_file",
                                "arguments" => JSON3.write(
                                    Dict(
                                        "chat_id" => "discord_chan_99",
                                        "path" => "chart.png",
                                        "caption" => "For Discord",
                                    ),
                                ),
                            ),
                            ],
                        ),
                    ),
                )
            end
            return HTTP.Response(
                200,
                JSON3.write(
                    Dict(
                        "id" => "r_mc_2",
                        "output" => Any[
                            Dict(
                            "type" => "message",
                            "content" => Any[Dict("type" => "output_text", "text" => "Done on Discord!")],
                        ),
                        ],
                    ),
                ),
            )
        end

        mktempdir() do dir
            write(joinpath(dir, "chart.png"), UInt8[0x89, 0x50, 0x4E, 0x47])
            tg_ch = TelegramChannel(
                TelegramClient("tg_tok"; request = mock_tg);
                poll_timeout = 0,
                poll_interval = 0.05,
                allow_from = ["*"],
            )
            dc_ch = DiscordChannel(DiscordClient("dc_tok"; request = mock_dc); allow_from = ["*"])
            provider = OpenAIProvider(api_key = "sk-mc", request = mock_oai, max_retries = 0)
            agent = Agent(
                provider;
                workspace = dir,
                data_dir = joinpath(dir, "data"),
                enable_builtin_tools = true,
                enable_builtin_skills = false,
                enable_memory = false,
                enable_cron = false,
                enable_subagents = false,
            )
            # Telegram is registered FIRST, Discord SECOND
            rt = RuntimeState(Krill.AbstractChannel[tg_ch, dc_ch], agent)
            # Start consumer + dispatch without opening a live Discord WebSocket gateway
            rt.running[] = true
            start_dispatch!(rt.manager)
            rt.consumer_task = Threads.@spawn rt.consumer(rt.hub, rt.running)
            try
                dc_msg = InboundMessage(
                    channel = :discord,
                    session_key = "discord:dm:discord_chan_99",
                    user_id = "u_dc",
                    chat_id = "discord_chan_99",
                    text = "send me chart.png",
                )
                try_publish_inbound!(rt.hub, dc_msg)
                deadline = time() + 8.0
                while time() < deadline
                    any(s -> occursin("Done on Discord!", s), dc_uploads) && break
                    sleep(0.05)
                end
            finally
                shutdown!(rt)
            end

            @test tg_uploads[] == 0
            @test any(s -> occursin("files[0]", s) && occursin("chart.png", s), dc_uploads)
            @test any(s -> occursin("Done on Discord!", s), dc_uploads)
        end
    end

    @testset "Discord attachment size enforced before fetch and during streaming HTTP.open" begin
        # 1. Pre-fetch rejection using Discord Gateway metadata :size
        fetch_calls = Ref(0)
        ch = DiscordChannel(
            DiscordClient(
                "tok";
                request = (m, u, h, b) -> begin
                    fetch_calls[] += 1
                    HTTP.Response(200, zeros(UInt8, 10))
                end,
            ),
        )
        oversized_event = Dict{Symbol,Any}(
            :id => "m1",
            :channel_id => "c1",
            :author => Dict{Symbol,Any}(:id => "u1", :username => "alice"),
            :content => "big file",
            :attachments => Any[
                Dict{Symbol,Any}(
                :url => "https://cdn.discordapp.com/attachments/1/2/huge.bin",
                :content_type => "application/octet-stream",
                :filename => "huge.bin",
                :size => 50_000,
            ),
            ],
        )
        msg = normalize(ch, oversized_event)
        hydrated = hydrate_media(ch, msg; max_bytes = 1024)
        @test fetch_calls[] == 0
        @test hydrated.content_parts[2].bytes === nothing

        # 2. Real HTTP.open streaming byte cap (Content-Length header AND chunked body overflow)
        sock = HTTP.Sockets.listen(HTTP.Sockets.localhost, 0)
        port = Int(HTTP.Sockets.getsockname(sock)[2])
        server = HTTP.listen!("127.0.0.1", port; server = sock) do http::HTTP.Stream
            target = http.message.target
            if occursin("cl_big", target)
                HTTP.setstatus(http, 200)
                HTTP.setheader(http, "Content-Length" => "10000")
                HTTP.startwrite(http)
                write(http, zeros(UInt8, 10000))
            elseif occursin("chunked_big", target)
                HTTP.setstatus(http, 200)
                HTTP.startwrite(http)
                for _ in 1:20
                    write(http, fill(UInt8('x'), 64))
                end
            else
                HTTP.setstatus(http, 200)
                HTTP.startwrite(http)
                write(http, UInt8[0x01, 0x02, 0x03])
            end
        end
        try
            live_client = DiscordClient("tok")  # uses default HTTP.request -> HTTP.open path
            base = "http://127.0.0.1:$(port)"
            @test discord_download_attachment(live_client, "$(base)/ok"; max_bytes = 256) == UInt8[0x01, 0x02, 0x03]
            @test_throws ArgumentError discord_download_attachment(live_client, "$(base)/cl_big"; max_bytes = 256)
            @test_throws ArgumentError discord_download_attachment(live_client, "$(base)/chunked_big"; max_bytes = 256)
        finally
            close(server)
        end
    end
end

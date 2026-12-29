# API Reference

This page is a curated entry point into the public API. For higher-level behavior and composition, start with the guide pages first.

```@meta
CurrentModule = Krill
```

## Agent & Configuration

```@docs
Krill.Agent
Krill.AgentHooks
Krill.RetryConfig
Krill.MemoryConfig
Krill.BuiltinToolsConfig
Krill.SkillsConfig
Krill.ClaudeCodeConfig
Krill.CodexConfig
Krill.PromptContextConfig
Krill.SubagentConfig
Krill.ClawHubConfig
Krill.StreamingConfig
Krill.MultimodalConfig
Krill.RateLimitConfig
Krill.ToolPolicyConfig
Krill.KrillConfig
Krill.load_config
Krill.make_provider
Krill.start_agent!
```

## Guardrails, Rate Limiting & Tool Policies

```@docs
Krill.SessionRateLimiter
Krill.check_rate_limit!
Krill.rate_limit_key
Krill.reset_rate_limit!
Krill.ToolProfile
Krill.BUILTIN_TOOL_PROFILES
Krill.SessionToolPolicy
Krill.ToolPolicyStore
Krill.tool_pattern_match
Krill.is_tool_allowed
Krill.filter_allowed_tools
Krill.get_session_policy
Krill.set_session_profile!
Krill.allow_session_tool!
Krill.deny_session_tool!
Krill.reset_session_policy!
Krill.effective_allowed_tools
Krill.list_tool_profiles
```

## Runtime

```@docs
Krill.RuntimeState
Krill.start!
Krill.shutdown!
```

## Message Contracts

```@docs
Krill.ContentPart
Krill.TextPart
Krill.BinaryPart
Krill.ToolCallPart
Krill.ToolResultPart
Krill.DeliveryPolicy
Krill.ErrorEnvelope
Krill.InboundMessage
Krill.OutboundMessage
Krill.ToolCallEvent
Krill.ToolResultEvent
Krill.message_text
```

## Queues and Dispatch

```@docs
Krill.MessageHubState
Krill.publish_inbound!
Krill.publish_outbound!
Krill.try_publish_inbound!
Krill.try_publish_outbound!
Krill.take_inbound!
Krill.take_outbound!
Krill.try_take_inbound!
Krill.try_take_outbound!
Krill.ChannelManagerState
Krill.DispatchEvent
Krill.register_sender!
Krill.start_dispatch!
Krill.stop_dispatch!
Krill.dispatch_stats
Krill.dead_letters
Krill.flush_dead_letters!
Krill.BoundedDedup
Krill.seen!
Krill.has_seen
```

## Channels & Media

```@docs
Krill.AbstractChannel
Krill.ChannelState
Krill.channel_name
Krill.make_sender
Krill.normalize
Krill.register_channel!
Krill.make_inbound_handler
Krill.start_channel!
Krill.stop_channel!
Krill.send_typing
Krill.send_direct
Krill.edit_direct
Krill.supports_editing
Krill.extract_message_id
Krill.hydrate_media
Krill.send_media_direct
Krill.TelegramClient
Krill.TelegramAPIError
Krill.TelegramChannel
Krill.TelegramWebhookChannel
Krill.get_updates
Krill.get_file
Krill.download_file
Krill.send_message
Krill.edit_message
Krill.send_photo
Krill.send_document
Krill.send_voice
Krill.send_audio
Krill.send_chat_action
Krill.set_webhook
Krill.delete_webhook
Krill.run_polling
Krill.normalize_update
Krill.make_telegram_sender
Krill.DiscordChannel
Krill.discord_send_message
Krill.discord_edit_message
Krill.discord_send_file
Krill.discord_download_attachment
Krill.discord_trigger_typing
```

## Live Streaming

```@docs
Krill.LiveTurnStream
Krill.format_tool_args_summary
Krill.render_stream_preview
Krill.on_tool_start!
Krill.on_tool_done!
Krill.on_text_delta!
Krill.flush_stream!
Krill.stream_message_id
```

## Sessions and Memory

```@docs
Krill.TurnRecord
Krill.SessionStore
Krill.get_session_lock!
Krill.load_history
Krill.append_turn!
Krill.save_history
Krill.session_dir
Krill.sanitize_session_key
Krill.MemoryState
Krill.MemoryStore
Krill.memory_dir
Krill.load_memory
Krill.save_memory!
Krill.list_memory_topics
Krill.load_memory_topic
Krill.save_memory_topic!
Krill.append_memory_note!
Krill.append_history!
Krill.load_memory_state
Krill.save_memory_state!
Krill.bound_memory_for_prompt
Krill.GlobalMemoryStore
Krill.load_global_memory
Krill.save_global_memory!
Krill.consolidate_global_memory!
Krill.BM25Document
Krill.BM25Index
Krill.SearchResult
Krill.add_document!
Krill.bm25_index
Krill.bm25_search
Krill.rrf_fuse
Krill.compute_embeddings
Krill.make_cached_embedder
Krill.search_memory
Krill.search_sessions
Krill.read_session_window
Krill.register_memory_tools!
Krill.SessionCancelScope
Krill.request_cancel!
Krill.is_cancelled
Krill.clear_cancel!
Krill.run_session_loop!
Krill.echo_processor
Krill.MemoryConsolidatorConfig
Krill.consolidate_session_memory!
Krill.make_memory_consolidator
```

## Tools, Skills & ClawHub

```@docs
Krill.ToolDef
Krill.SkillDef
Krill.load_always_skills
Krill.register_builtin_tools!
Krill.ClawHubClient
Krill.SkillStore
Krill.ValidationPolicy
Krill.ValidationResult
Krill.validate_skill
Krill.register_clawhub_tools!
```

## Prompt Context

```@docs
Krill.BootstrapDoc
Krill.load_bootstrap_docs
Krill.render_runtime_metadata
Krill.compose_instructions
Krill.make_prompt_builder
```

## LLM Providers

```@docs
Krill.AbstractLLMProvider
Krill.OpenAIProvider
Krill.OpenAIAPIError
Krill.GeminiProvider
Krill.GeminiOpenAICompatProvider
Krill.OpenAICompatProvider
Krill.CodexProvider
Krill.default_codex_auth_path
Krill.load_codex_auth
Krill.LLMUsage
Krill.LLMToolCall
Krill.LLMResponse
Krill.chat_completion
Krill.transcribe_audio
Krill.clear_old_tool_results!
Krill.make_llm_processor
```

## MCP

```@docs
Krill.MCPServer
```

## Cron

```@docs
Krill.CronJob
Krill.CronService
Krill.add_job!
Krill.remove_job!
Krill.list_jobs
Krill.get_job
Krill.is_due
Krill.parse_schedule
Krill.parse_cron
Krill.save_jobs!
Krill.load_jobs!
```

## Subagents

```@docs
Krill.SubagentTask
Krill.SubagentManager
Krill.spawn_subagent!
Krill.cancel_subagents!
Krill.list_subagents
Krill.subagent_count
Krill.register_spawn_tools!
```

## Durable Queue (Experimental Standalone API)

> `DurableQueueState` is an experimental standalone WAL primitive and is not wired into
> `RuntimeState` message processing by default (runtime queues are currently in-memory).

```@docs
Krill.DurableQueueState
Krill.enqueue!
Krill.ack!
Krill.replay
Krill.compact!
Krill.queue_stats
```

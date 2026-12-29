module Krill

# ─── Transport ────────────────────────────────────────────────────
include("transport/types.jl")
include("transport/message_hub.jl")
include("transport/manager.jl")
include("transport/dedup.jl")
include("transport/channels.jl")
include("transport/durable_queue.jl")

# ─── Sessions & memory ───────────────────────────────────────────
include("sessions/sessions.jl")
include("sessions/policy.jl")
include("sessions/memory.jl")
include("sessions/echo.jl")

# ─── Tools, skills, MCP ─────────────────────────────────────────
include("tools/registry.jl")
include("tools/skills.jl")

# ─── Prompt context ──────────────────────────────────────────────
include("prompt_context.jl")

# ─── Scheduling (cron before builtin_tools — builtin_tools uses Cron) ─
include("scheduling/cron.jl")

# ─── Builtin tools, MCP, ClawHub (depend on Tools + Cron) ───────
include("tools/builtin/builtin_tools.jl")
include("tools/mcp.jl")
include("tools/clawhub/clawhub.jl")

# ─── LLM providers ──────────────────────────────────────────────
include("llm/llm.jl")

# ─── Memory consolidation + global memory (depend on LLM + Sessions) ───
include("sessions/memory_consolidation.jl")
include("sessions/global_memory.jl")
include("sessions/memory_search.jl")
include("tools/memory_tools.jl")
include("sessions/consumer.jl")

# ─── Subagents (depends on LLM + Tools) ─────────────────────────
include("scheduling/subagent.jl")

# ─── Agent config (depends on everything above) ─────────────────
include("agent.jl")

# ─── Channels ────────────────────────────────────────────────────
include("channels/channels.jl")

# ─── Live streaming & tool progress ──────────────────────────────
include("streaming.jl")

# ─── Runtime ─────────────────────────────────────────────────────
include("runtime.jl")

# ─── Config ──────────────────────────────────────────────────────
include("config/config.jl")

# ─── Re-exports from submodules ──────────────────────────────────

using .Types: ContentPart, TextPart, BinaryPart, ToolCallPart, ToolResultPart,
    DeliveryPolicy, ErrorEnvelope, MCPConnectionError, MemoryConsolidationError,
    InboundMessage, OutboundMessage,
    ToolCallEvent, ToolResultEvent,
    message_text

using .MessageHub: MessageHubState,
    publish_inbound!, publish_outbound!,
    try_publish_inbound!, try_publish_outbound!,
    take_inbound!, take_outbound!,
    try_take_inbound!, try_take_outbound!

using .ChannelManager: ChannelManagerState, DispatchEvent,
    register_sender!, start_dispatch!, stop_dispatch!,
    dispatch_stats, dead_letters, flush_dead_letters!

using .Dedup: BoundedDedup, seen!, has_seen

using .ChannelInterface: AbstractChannel, ChannelState,
    channel_name, make_sender, normalize,
    start_channel!, stop_channel!, send_typing, send_direct,
    edit_direct, supports_editing, extract_message_id,
    hydrate_media, send_media_direct,
    register_channel!, make_inbound_handler

using .Sessions: SessionStore, TurnRecord,
    get_session_lock!, load_history, append_turn!, save_history,
    list_sessions, session_dir, sanitize_session_key

using .SessionPolicy: RateLimitConfig, SessionRateLimiter,
    check_rate_limit!, rate_limit_key, reset_rate_limit!,
    ToolProfile, BUILTIN_TOOL_PROFILES, SessionToolPolicy, ToolPolicyConfig, ToolPolicyStore,
    tool_pattern_match, is_tool_allowed, filter_allowed_tools,
    get_session_policy, set_session_profile!, allow_session_tool!, deny_session_tool!,
    reset_session_policy!, effective_allowed_tools, list_tool_profiles

using .Memory: MemoryStore, MemoryState, get_memory_lock!,
    memory_dir, memory_path, history_path, memory_state_path,
    memory_topics_dir, memory_topic_path, sanitize_topic_slug, list_memory_topics,
    load_memory, save_memory!, load_memory_topic, save_memory_topic!,
    append_memory_note!, append_history!,
    load_memory_state, save_memory_state!, update_memory_state!, bound_memory_for_prompt

using .GlobalMemory:
    GlobalMemoryStore,
    global_memory_path, global_memory_topics_dir, global_memory_topic_path,
    list_global_topics, load_global_memory, save_global_memory!,
    load_global_topic, save_global_topic!, append_global_note!,
    consolidate_global_memory!

using .MemorySearch:
    BM25Document, BM25Index, SearchResult,
    tokenize_text, add_document!, bm25_index, bm25_search,
    cosine_similarity, rrf_fuse, chunk_markdown,
    compute_embeddings, make_cached_embedder,
    search_sessions, read_session_window, search_memory

using .MemoryTools: register_memory_tools!

using .Echo: run_echo_loop!

using .SessionConsumer:
    run_session_loop!, echo_processor,
    SessionCancelScope, request_cancel!, is_cancelled, clear_cancel!

using .Tools: AbstractToolDef, ToolDef, ToolRegistry,
    ToolNotFoundError, ToolValidationError, ToolExecutionError,
    register_tool!, unregister_tool!, get_tool, has_tool,
    tool_names, tools_schema, dispatch_tool, @tool

using .Skills: SkillDef,
    discover_skills, read_skill, skills_summary,
    load_always_skills, register_read_skill_tool!,
    parse_skill_frontmatter

using .PromptContext: BootstrapDoc, DEFAULT_BOOTSTRAP_DOCS,
    RUNTIME_CONTEXT_MARKER, TOOL_OUTPUT_SAFETY_NOTICE, MEMORY_GUIDANCE_NOTICE,
    load_bootstrap_docs, render_runtime_metadata,
    compose_instructions, make_prompt_builder

using .BuiltinTools: register_builtin_tools!, register_cron_tools!, set_cron_context!

using .MCP: MCPServer

using .ClawHub: ClawHubClient, SkillStore, SkillManifestEntry,
    ValidationPolicy, ValidationResult,
    clawhub_search, clawhub_skill_info, clawhub_download,
    register_clawhub_tools!, default_policy, validate_skill,
    verified_root

using .LLM: AbstractLLMProvider,
    OpenAIProvider, GeminiProvider, GeminiOpenAICompatProvider,
    OpenAICompatProvider, CodexProvider,
    default_codex_auth_path, load_codex_auth,
    OpenAIAPIError, LLMToolCall, LLMUsage, LLMResponse,
    build_context, clear_old_tool_results!, chat_completion, transcribe_audio, make_llm_processor

using .MemoryConsolidation: MemoryConsolidatorConfig,
    estimate_turn_tokens, estimate_turns_tokens,
    consolidate_session_memory!, make_memory_consolidator

using .Cron: CronJob, CronService,
    add_job!, remove_job!, list_jobs, get_job,
    is_due, parse_schedule, parse_cron,
    save_jobs!, load_jobs!

using .Subagent: SubagentTask, SubagentManager,
    spawn_subagent!, cancel_subagents!, list_subagents, subagent_count,
    register_spawn_tools!, set_spawn_context!

using .DurableQueue: DurableQueueState,
    enqueue!, ack!, replay, compact!, queue_stats

using .AgentModule: RetryConfig, AgentHooks, Agent,
    MemoryConfig, BuiltinToolsConfig, SkillsConfig,
    ClaudeCodeConfig, CodexConfig, PromptContextConfig, SubagentConfig,
    ClawHubConfig, StreamingConfig, MultimodalConfig

using .Channels: Telegram, TelegramClient, TelegramAPIError,
    TelegramChannel, TelegramWebhookChannel,
    get_updates, get_file, download_file, send_message, edit_message,
    send_photo, send_document, send_voice, send_audio, run_polling,
    send_chat_action, set_webhook, delete_webhook,
    normalize_update, make_telegram_sender,
    Discord, DiscordClient, DiscordAPIError, DiscordChannel,
    discord_send_message, discord_edit_message, discord_send_file,
    discord_download_attachment, discord_trigger_typing

using .Streaming: LiveTurnStream,
    format_tool_args_summary, render_stream_preview,
    on_tool_start!, on_tool_done!, on_text_delta!,
    flush_stream!, stream_message_id

using .RuntimeModule: RuntimeState, start!, shutdown!, status

using .Config: KrillConfig, load_config, start_agent!,
    load_dotenv!, expand_env, expand_env_deep!,
    get_cfg, make_provider, provider_tools, provider_include_fields,
    make_mcp_servers, build_channels

# ═══════════════════════════════════════════════════════════════════
# Exports
# ═══════════════════════════════════════════════════════════════════

export # ─── Submodules ───
    Types, MessageHub, ChannelManager, Dedup, ChannelInterface,
    Sessions, SessionPolicy, Memory, GlobalMemory, MemorySearch, MemoryTools,
    Echo, SessionConsumer, Tools, Skills,
    PromptContext, BuiltinTools, MCP, ClawHub, LLM, MemoryConsolidation,
    Cron, Subagent, AgentModule, DurableQueue,
    Channels, Telegram, Discord, Streaming,
    RuntimeModule, Config,

    # ─── Message types ───
    ContentPart, TextPart, BinaryPart, ToolCallPart, ToolResultPart,
    DeliveryPolicy, ErrorEnvelope, MCPConnectionError, MemoryConsolidationError,
    InboundMessage, OutboundMessage,
    ToolCallEvent, ToolResultEvent,
    message_text,

    # ─── Message hub ───
    MessageHubState,
    publish_inbound!, publish_outbound!,
    try_publish_inbound!, try_publish_outbound!,
    take_inbound!, take_outbound!,
    try_take_inbound!, try_take_outbound!,

    # ─── Channel manager & dispatch ───
    AbstractChannel, ChannelState,
    channel_name, make_sender, normalize,
    start_channel!, stop_channel!, send_typing, send_direct,
    edit_direct, supports_editing, extract_message_id,
    hydrate_media, send_media_direct,
    register_channel!, make_inbound_handler,
    ChannelManagerState, DispatchEvent,
    register_sender!, start_dispatch!, stop_dispatch!,
    dispatch_stats, dead_letters, flush_dead_letters!,

    # ─── Dedup ───
    BoundedDedup, seen!, has_seen,

    # ─── Sessions, rate limiting, tool policies & memory ───
    SessionStore, TurnRecord,
    get_session_lock!, load_history, append_turn!, save_history,
    list_sessions, session_dir, sanitize_session_key,
    RateLimitConfig, SessionRateLimiter,
    check_rate_limit!, rate_limit_key, reset_rate_limit!,
    ToolProfile, BUILTIN_TOOL_PROFILES, SessionToolPolicy, ToolPolicyConfig, ToolPolicyStore,
    tool_pattern_match, is_tool_allowed, filter_allowed_tools,
    get_session_policy, set_session_profile!, allow_session_tool!, deny_session_tool!,
    reset_session_policy!, effective_allowed_tools, list_tool_profiles,
    MemoryStore, MemoryState, get_memory_lock!,
    memory_dir, memory_path, history_path, memory_state_path,
    memory_topics_dir, memory_topic_path, sanitize_topic_slug, list_memory_topics,
    load_memory, save_memory!, load_memory_topic, save_memory_topic!,
    append_memory_note!, append_history!,
    load_memory_state, save_memory_state!, update_memory_state!, bound_memory_for_prompt,
    GlobalMemoryStore,
    global_memory_path, global_memory_topics_dir, global_memory_topic_path,
    list_global_topics, load_global_memory, save_global_memory!,
    load_global_topic, save_global_topic!, append_global_note!,
    consolidate_global_memory!,
    BM25Document, BM25Index, SearchResult,
    tokenize_text, add_document!, bm25_index, bm25_search,
    cosine_similarity, rrf_fuse, chunk_markdown,
    compute_embeddings, make_cached_embedder,
    search_sessions, read_session_window, search_memory,
    register_memory_tools!,

    # ─── Echo & session consumer ───
    run_echo_loop!, run_session_loop!, echo_processor,
    SessionCancelScope, request_cancel!, is_cancelled, clear_cancel!,

    # ─── Tools ───
    AbstractToolDef, ToolDef, ToolRegistry,
    ToolNotFoundError, ToolValidationError, ToolExecutionError,
    register_tool!, unregister_tool!, get_tool, has_tool,
    tool_names, tools_schema, dispatch_tool, @tool,
    register_builtin_tools!,

    # ─── Skills ───
    SkillDef,
    discover_skills, read_skill, skills_summary,
    load_always_skills, register_read_skill_tool!,
    parse_skill_frontmatter,

    # ─── Prompt context ───
    BootstrapDoc, DEFAULT_BOOTSTRAP_DOCS,
    RUNTIME_CONTEXT_MARKER, TOOL_OUTPUT_SAFETY_NOTICE, MEMORY_GUIDANCE_NOTICE,
    load_bootstrap_docs, render_runtime_metadata,
    compose_instructions, make_prompt_builder,

    # ─── MCP ───
    MCPServer,

    # ─── ClawHub ───
    ClawHubClient, SkillStore, SkillManifestEntry,
    ValidationPolicy, ValidationResult,
    clawhub_search, clawhub_skill_info, clawhub_download,
    register_clawhub_tools!, default_policy, validate_skill,

    # ─── LLM ───
    AbstractLLMProvider,
    OpenAIProvider, GeminiProvider, GeminiOpenAICompatProvider,
    OpenAICompatProvider, CodexProvider,
    default_codex_auth_path, load_codex_auth,
    OpenAIAPIError, LLMToolCall, LLMUsage, LLMResponse,
    build_context, clear_old_tool_results!, chat_completion, transcribe_audio, make_llm_processor,

    # ─── Memory consolidation ───
    MemoryConsolidatorConfig,
    estimate_turn_tokens, estimate_turns_tokens,
    consolidate_session_memory!, make_memory_consolidator,

    # ─── Cron ───
    CronJob, CronService,
    add_job!, remove_job!, list_jobs, get_job,
    is_due, parse_schedule, parse_cron,
    save_jobs!, load_jobs!,
    register_cron_tools!, set_cron_context!,

    # ─── Subagents ───
    SubagentTask, SubagentManager,
    spawn_subagent!, cancel_subagents!, list_subagents, subagent_count,
    register_spawn_tools!, set_spawn_context!,

    # ─── Durable queue ───
    DurableQueueState,
    enqueue!, ack!, replay, compact!, queue_stats,

    # ─── Agent & config ───
    RetryConfig, AgentHooks, Agent,
    MemoryConfig, BuiltinToolsConfig, SkillsConfig,
    ClaudeCodeConfig, CodexConfig, PromptContextConfig, SubagentConfig,
    ClawHubConfig, StreamingConfig, MultimodalConfig,

    # ─── Channels (Telegram) ───
    TelegramClient, TelegramAPIError,
    TelegramChannel, TelegramWebhookChannel,
    get_updates, get_file, download_file, send_message, edit_message,
    send_photo, send_document, send_voice, send_audio, send_chat_action,
    set_webhook, delete_webhook, run_polling,
    normalize_update, make_telegram_sender,

    # ─── Channels (Discord) ───
    DiscordClient, DiscordAPIError, DiscordChannel,
    discord_send_message, discord_edit_message, discord_send_file,
    discord_download_attachment, discord_trigger_typing,

    # ─── Streaming ───
    LiveTurnStream,
    format_tool_args_summary, render_stream_preview,
    on_tool_start!, on_tool_done!, on_text_delta!,
    flush_stream!, stream_message_id,

    # ─── Runtime ───
    RuntimeState, start!, shutdown!, status,

    # ─── Config ───
    KrillConfig, load_config, start_agent!,
    load_dotenv!, expand_env, expand_env_deep!,
    get_cfg, make_provider, provider_tools, provider_include_fields,
    make_mcp_servers, build_channels

include("precompile.jl")

end

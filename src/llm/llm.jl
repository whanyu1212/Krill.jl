module LLM

# API references used while implementing this module:
# - OpenAI Responses API: https://platform.openai.com/docs/api-reference/responses
# - OpenAI function calling (Responses): https://platform.openai.com/docs/guides/function-calling
# - Gemini native REST generateContent: https://ai.google.dev/api/rest/v1beta/models/generateContent
# - Gemini function calling guide: https://ai.google.dev/gemini-api/docs/function-calling
# - Gemini OpenAI compatibility: https://ai.google.dev/gemini-api/docs/openai
# - Gemini discovery schema (v1beta): https://generativelanguage.googleapis.com/$discovery/rest?version=v1beta

using Base64
using Dates
using HTTP
using JSON3
using UUIDs

using ..Types:
    BinaryPart, ContentPart, ErrorEnvelope, InboundMessage, TextPart, ToolCallEvent, ToolResultEvent, message_text
using ..Sessions: TurnRecord
using ..Memory:
    MemoryStore,
    MemoryState,
    load_memory,
    list_memory_topics,
    load_memory_state,
    save_memory_state!,
    update_memory_state!,
    bound_memory_for_prompt
using ..Tools: ToolRegistry, ToolDef, tools_schema, dispatch_tool, register_tool!, get_tool, tool_names

export AbstractLLMProvider,
    OpenAIProvider,
    GeminiProvider,
    GeminiOpenAICompatProvider,
    OpenAICompatProvider,
    CodexProvider,
    default_codex_auth_path,
    load_codex_auth,
    OpenAIAPIError,
    LLMToolCall,
    LLMUsage,
    LLMResponse,
    build_context,
    clear_old_tool_results!,
    chat_completion,
    transcribe_audio,
    make_llm_processor

include("codex_auth.jl")
include("providers.jl")
include("api.jl")
include("audio.jl")
include("context.jl")
include("parsing.jl")
include("streaming.jl")
include("chat_completion.jl")
include("tool_loop.jl")
include("processor.jl")

end

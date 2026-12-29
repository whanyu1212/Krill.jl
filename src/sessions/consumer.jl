module SessionConsumer

using ..Types: InboundMessage, OutboundMessage, message_text
using ..MessageHub: MessageHubState, try_take_inbound!, publish_outbound!
using ..Sessions: SessionStore, TurnRecord, get_session_lock!, load_history, append_turn!, clear_session!
using ..SessionPolicy:
    SessionRateLimiter,
    check_rate_limit!,
    rate_limit_key,
    ToolPolicyStore,
    get_session_policy,
    set_session_profile!,
    allow_session_tool!,
    deny_session_tool!,
    reset_session_policy!,
    effective_allowed_tools,
    list_tool_profiles
using ..GlobalMemory: GlobalMemoryStore, consolidate_global_memory!

using Dates
using UUIDs

export run_session_loop!, echo_processor, SessionCancelScope, request_cancel!, is_cancelled, clear_cancel!

"""
    SessionCancelScope()

Cooperative cancellation registry for mid-turn `/stop` support.
Each session key maps to an `Atomic{Bool}` flag. The LLM processor's
`stop_check` reads this flag between tool iterations.
"""
struct SessionCancelScope
    flags::Dict{String,Threads.Atomic{Bool}}
    lock::ReentrantLock
end

SessionCancelScope() = SessionCancelScope(Dict{String,Threads.Atomic{Bool}}(), ReentrantLock())

"""
    request_cancel!(scope, session_key) -> Bool

Set the cancellation flag for a session. Returns `true` if a flag existed
(meaning a turn was in progress), `false` otherwise.
"""
function request_cancel!(scope::SessionCancelScope, session_key::AbstractString)
    key = String(session_key)
    lock(scope.lock) do
        flag = get(scope.flags, key, nothing)
        if flag !== nothing
            Threads.atomic_xchg!(flag, true)
            return true
        end
        # No active turn — pre-set the flag so next turn picks it up immediately
        scope.flags[key] = Threads.Atomic{Bool}(true)
        return false
    end
end

"""
    is_cancelled(scope, session_key) -> Bool

Check the cancellation flag for a session without clearing it.
"""
function is_cancelled(scope::SessionCancelScope, session_key::AbstractString)
    lock(scope.lock) do
        flag = get(scope.flags, String(session_key), nothing)
        flag === nothing && return false
        return flag[]
    end
end

"""
    clear_cancel!(scope, session_key) -> Threads.Atomic{Bool}

Clear the cancellation flag and return a fresh atomic for the new turn.
Call this at the start of each turn.
"""
function clear_cancel!(scope::SessionCancelScope, session_key::AbstractString)
    key = String(session_key)
    flag = Threads.Atomic{Bool}(false)
    lock(scope.lock) do
        scope.flags[key] = flag
    end
    return flag
end

const _SLASH_NEW = "new"
const _SLASH_HELP = "help"
const _SLASH_STOP = "stop"
const _SLASH_REMEMBER = "remember"
const _SLASH_PROFILE = "profile"
const _SLASH_TOOLS = "tools"

function _format_help_text(store::SessionStore, session_key::AbstractString)
    history = load_history(store, session_key)
    n_turns = length(history)
    session_age = if n_turns > 0
        first_ts = history[1].timestamp
        delta = now(UTC) - first_ts
        mins = round(Int, Dates.value(delta) / 60_000)
        if mins < 60
            "$(mins)m"
        elseif mins < 1440
            "$(mins ÷ 60)h $(mins % 60)m"
        else
            "$(mins ÷ 1440)d $(mins % 1440 ÷ 60)h"
        end
    else
        "new"
    end

    return """*Commands*
/help — this message
/new — clear session and start fresh
/stop — interrupt the running task
/remember <fact> — save a fact to your global memory
/profile [name] — view or switch this session's tool profile
/tools [allow|deny <name> | reset] — inspect or override session tool permissions

*Session*: $(n_turns) turns, age $(session_age)"""
end

function _strip_message_prefixes(text::AbstractString)
    return strip(String(text))
end

function _slash_command(text::AbstractString)
    raw = _strip_message_prefixes(text)
    !startswith(raw, "/") && return nothing
    m = match(r"^/([A-Za-z]+)\b", raw)
    m === nothing && return nothing
    cap = m.captures[1]
    cap === nothing && return nothing
    return lowercase(String(cap))
end

function _is_command_message(text::AbstractString)
    cmd = _slash_command(text)
    cmd === nothing && return nothing
    if cmd in (_SLASH_HELP, _SLASH_NEW, _SLASH_STOP, _SLASH_REMEMBER, _SLASH_PROFILE, _SLASH_TOOLS)
        return cmd
    end
    return nothing
end

function _slash_command_args(text::AbstractString)
    raw = _strip_message_prefixes(text)
    m = match(r"^/[A-Za-z]+\s+(.*)"s, raw)
    m === nothing && return ""
    cap = m.captures[1]
    return cap === nothing ? "" : strip(String(cap))
end

function _remember_fact(text::AbstractString)
    fact = _slash_command_args(text)
    return isempty(fact) ? nothing : fact
end

function _publish_command_reply!(hub::MessageHubState, msg::InboundMessage, reply::AbstractString)
    reply_msg = OutboundMessage(
        channel = msg.channel,
        session_key = msg.session_key,
        chat_id = msg.chat_id,
        text = String(reply),
        correlation_id = msg.message_id,
    )
    publish_outbound!(hub, reply_msg)
    return nothing
end

function _interrupt_active_session_task!(session_tasks::Dict{String,Task}, session_key::AbstractString)
    running = get(session_tasks, String(session_key), nothing)
    if running === nothing || istaskdone(running)
        return false
    end
    try
        schedule(running, InterruptException(); error = true)
    catch _
        return false
    end
    return true
end

function _format_profiles_reply(
    policy_store::ToolPolicyStore,
    session_key::AbstractString,
)
    active = get_session_policy(policy_store, session_key)
    lines = String["*Active profile*: `$(active.profile)`"]
    if !isempty(active.allow)
        push!(lines, "*Session allow*: $(join(active.allow, ", "))")
    end
    if !isempty(active.deny)
        push!(lines, "*Session deny*: $(join(active.deny, ", "))")
    end
    push!(lines, "")
    push!(lines, "*Available profiles*:")
    for prof in list_tool_profiles(policy_store)
        marker = prof.name == active.profile ? " (active)" : ""
        desc = isempty(prof.description) ? "" : " — $(prof.description)"
        push!(lines, "• `$(prof.name)`$(marker)$(desc)")
    end
    push!(lines, "")
    push!(lines, "Switch with `/profile <name>` or reset with `/tools reset`.")
    return join(lines, "\n")
end

function _format_tools_reply(
    policy_store::ToolPolicyStore,
    session_key::AbstractString,
    available_tools::Vector{String},
    base_allowed::Union{Nothing,Set{String}},
)
    active = get_session_policy(policy_store, session_key)
    sorted_all = sort(unique(available_tools))
    allowed_set = effective_allowed_tools(policy_store, session_key, sorted_all; base_allowed = base_allowed)
    enabled = String[n for n in sorted_all if n in allowed_set]
    disabled = String[n for n in sorted_all if !(n in allowed_set)]

    lines = String["*Session tool policy* (profile: `$(active.profile)`)"]
    if !isempty(active.allow)
        push!(lines, "• *Allow overrides*: $(join(active.allow, ", "))")
    end
    if !isempty(active.deny)
        push!(lines, "• *Deny overrides*: $(join(active.deny, ", "))")
    end
    push!(lines, "• *Enabled ($(length(enabled)))*: $(isempty(enabled) ? "(none)" : join(enabled, ", "))")
    if !isempty(disabled)
        push!(lines, "• *Disabled ($(length(disabled)))*: $(join(disabled, ", "))")
    end
    push!(lines, "")
    push!(lines, "Usage: `/tools allow <name>`, `/tools deny <name>`, or `/tools reset`")
    return join(lines, "\n")
end

function _is_rate_limit_exempt(msg::InboundMessage)
    src = get(msg.metadata, "source", "user")
    src_str = src isa AbstractString ? lowercase(strip(String(src))) : ""
    return src_str in ("cron", "subagent", "system")
end

function _check_inbound_rate_limit!(
    hub::MessageHubState,
    msg::InboundMessage,
    rate_limiter::Union{Nothing,SessionRateLimiter},
)
    rate_limiter === nothing && return true
    rate_limiter.config.enable || return true
    _is_rate_limit_exempt(msg) && return true
    key = rate_limit_key(rate_limiter, msg.session_key, msg.user_id)
    res = check_rate_limit!(rate_limiter, key)
    if res.allowed
        return true
    end
    wait_s = max(1, ceil(Int, res.retry_after_s))
    window_s = round(Int, rate_limiter.config.window_s)
    @warn "rate limit exceeded" key=key scope=rate_limiter.config.scope retry_after_s=wait_s
    _publish_command_reply!(
        hub,
        msg,
        "Rate limit reached ($(rate_limiter.config.max_turns) messages per $(window_s)s). Please try again in $(wait_s)s.",
    )
    return false
end

function _handle_slash_command!(
    hub::MessageHubState,
    store::SessionStore,
    msg::InboundMessage,
    command::AbstractString,
    session_tasks::Dict{String,Task};
    cancel_scope::Union{Nothing,SessionCancelScope} = nothing,
    global_memory_store::Union{Nothing,GlobalMemoryStore} = nothing,
    global_memory_provider = nothing,
    tool_policy_store::Union{Nothing,ToolPolicyStore} = nothing,
    available_tools::Vector{String} = String[],
    base_allowed_tools::Union{Nothing,Set{String}} = nothing,
)
    if command == _SLASH_HELP
        help_text = _format_help_text(store, msg.session_key)
        _publish_command_reply!(hub, msg, help_text)
        return
    end

    if command == _SLASH_NEW
        n_cleared = lock(get_session_lock!(store, msg.session_key)) do
            history = load_history(store, msg.session_key)
            n = length(history)
            clear_session!(store, msg.session_key)
            n
        end
        reply = if n_cleared > 0
            "Cleared $(n_cleared) turns. Fresh session."
        else
            "Session was already empty. Fresh start."
        end
        _publish_command_reply!(hub, msg, reply)
        return
    end

    if command == _SLASH_STOP
        # Cooperative cancellation via flag (checked between tool iterations)
        had_flag = false
        if cancel_scope !== nothing
            had_flag = request_cancel!(cancel_scope, msg.session_key)
        end
        # Also try the blunt interrupt as fallback (catches non-tool-loop blocking)
        was_interrupted = _interrupt_active_session_task!(session_tasks, msg.session_key)
        if was_interrupted || had_flag
            _publish_command_reply!(hub, msg, "Stopped. The running task has been cancelled.")
        else
            _publish_command_reply!(hub, msg, "Nothing running to stop.")
        end
        return
    end

    if command == _SLASH_REMEMBER
        fact = _remember_fact(message_text(msg))
        if fact === nothing
            _publish_command_reply!(hub, msg, "Usage: /remember <fact>")
            return
        end
        if global_memory_store === nothing || global_memory_provider === nothing
            _publish_command_reply!(hub, msg, "Global memory is not enabled.")
            return
        end
        user_id = msg.user_id
        try
            consolidate_global_memory!(global_memory_provider, global_memory_store, user_id, fact)
            _publish_command_reply!(hub, msg, "Remembered.")
        catch e
            @error "global memory consolidation failed" user_id=user_id exception=(e, catch_backtrace())
            _publish_command_reply!(hub, msg, "Failed to save to memory. Please try again.")
        end
        return
    end

    if command == _SLASH_PROFILE
        if tool_policy_store === nothing
            _publish_command_reply!(hub, msg, "Tool profiles are not enabled.")
            return
        end
        arg = _slash_command_args(message_text(msg))
        if isempty(arg)
            _publish_command_reply!(hub, msg, _format_profiles_reply(tool_policy_store, msg.session_key))
            return
        end
        target = lowercase(strip(first(split(arg))))
        try
            set_session_profile!(tool_policy_store, msg.session_key, target)
            allowed = effective_allowed_tools(
                tool_policy_store,
                msg.session_key,
                available_tools;
                base_allowed = base_allowed_tools,
            )
            _publish_command_reply!(
                hub,
                msg,
                "Switched session tool profile to `$(target)` ($(length(allowed)) of $(length(available_tools)) tools enabled).",
            )
        catch e
            _publish_command_reply!(hub, msg, sprint(showerror, e))
        end
        return
    end

    if command == _SLASH_TOOLS
        if tool_policy_store === nothing
            _publish_command_reply!(hub, msg, "Per-session tool controls are not enabled.")
            return
        end
        arg = _slash_command_args(message_text(msg))
        if isempty(arg)
            _publish_command_reply!(
                hub,
                msg,
                _format_tools_reply(tool_policy_store, msg.session_key, available_tools, base_allowed_tools),
            )
            return
        end
        parts = split(arg)
        subcmd = lowercase(String(parts[1]))
        if subcmd == "reset"
            pol = reset_session_policy!(tool_policy_store, msg.session_key)
            _publish_command_reply!(
                hub,
                msg,
                "Reset session tool policy to default profile `$(pol.profile)` with no overrides.",
            )
        elseif subcmd == "allow" && length(parts) >= 2
            pat = String(parts[2])
            allow_session_tool!(tool_policy_store, msg.session_key, pat)
            _publish_command_reply!(hub, msg, "Allowed tool pattern `$(pat)` for this session.")
        elseif subcmd == "deny" && length(parts) >= 2
            pat = String(parts[2])
            deny_session_tool!(tool_policy_store, msg.session_key, pat)
            _publish_command_reply!(hub, msg, "Denied tool pattern `$(pat)` for this session.")
        else
            _publish_command_reply!(
                hub,
                msg,
                "Usage: `/tools`, `/tools allow <name|pattern>`, `/tools deny <name|pattern>`, or `/tools reset`",
            )
        end
        return
    end
end

"""
    echo_processor(msg, history) -> String

Trivial processor that echoes the inbound message text.
Placeholder for the Phase C LLM integration.
"""
echo_processor(msg::InboundMessage, history::Vector{TurnRecord}) = message_text(msg)

"""
    run_session_loop!(hub, running; store, processor, before_process, after_process, rate_limiter, tool_policy_store, ...)

Session-aware consumer loop. For each inbound message, spawns a task that
processes it under the session lock. Different sessions run in parallel;
same-session messages are processed in FIFO order by chaining tasks.

Drains remaining inbound messages sequentially on shutdown.
`before_process` runs before the processor call.
`after_process` runs after user+assistant turns are persisted and outbound is queued.
"""
function run_session_loop!(
    hub::MessageHubState,
    running::Ref{Bool};
    store::SessionStore = SessionStore(),
    processor::Function = echo_processor,
    before_process::Union{Nothing,Function} = nothing,
    after_process::Union{Nothing,Function} = nothing,
    cancel_scope::Union{Nothing,SessionCancelScope} = nothing,
    global_memory_store::Union{Nothing,GlobalMemoryStore} = nothing,
    global_memory_provider = nothing,
    rate_limiter::Union{Nothing,SessionRateLimiter} = nothing,
    tool_policy_store::Union{Nothing,ToolPolicyStore} = nothing,
    available_tools::Vector{String} = String[],
    base_allowed_tools::Union{Nothing,Set{String}} = nothing,
)
    return _run_session_loop_impl!(
        hub,
        running,
        store,
        processor,
        before_process,
        after_process,
        cancel_scope,
        global_memory_store,
        global_memory_provider,
        rate_limiter,
        tool_policy_store,
        available_tools,
        base_allowed_tools,
    )
end

function _run_session_loop_impl!(
    hub::MessageHubState,
    running::Ref{Bool},
    store::SessionStore,
    @nospecialize(processor::Function),
    @nospecialize(before_process::Union{Nothing,Function}),
    @nospecialize(after_process::Union{Nothing,Function}),
    cancel_scope::Union{Nothing,SessionCancelScope},
    global_memory_store::Union{Nothing,GlobalMemoryStore},
    @nospecialize(global_memory_provider),
    rate_limiter::Union{Nothing,SessionRateLimiter},
    tool_policy_store::Union{Nothing,ToolPolicyStore},
    available_tools::Vector{String},
    base_allowed_tools::Union{Nothing,Set{String}},
)
    # Track the last spawned task per session to enforce FIFO ordering
    session_tasks = Dict{String,Task}()
    session_tasks_lock = ReentrantLock()
    resolved_cancel_scope = cancel_scope === nothing ? SessionCancelScope() : cancel_scope

    while running[]
        msg = try_take_inbound!(hub)
        if msg === nothing
            sleep(0.01)
            continue
        end
        command = _is_command_message(message_text(msg))
        if command !== nothing
            lock(session_tasks_lock) do
                _handle_slash_command!(
                    hub,
                    store,
                    msg,
                    command,
                    session_tasks;
                    cancel_scope = resolved_cancel_scope,
                    global_memory_store = global_memory_store,
                    global_memory_provider = global_memory_provider,
                    tool_policy_store = tool_policy_store,
                    available_tools = available_tools,
                    base_allowed_tools = base_allowed_tools,
                )
            end
            continue
        end
        if !_check_inbound_rate_limit!(hub, msg, rate_limiter)
            continue
        end
        _spawn_ordered!(
            session_tasks,
            session_tasks_lock,
            hub,
            store,
            processor,
            msg,
            before_process,
            after_process,
            resolved_cancel_scope,
        )
    end

    # Wait for all in-flight tasks
    _wait_all!(session_tasks)

    # Drain remaining inbound sequentially (preserves ordering)
    while true
        msg = try_take_inbound!(hub)
        msg === nothing && break
        command = _is_command_message(message_text(msg))
        if command !== nothing
            _handle_slash_command!(
                hub,
                store,
                msg,
                command,
                session_tasks;
                cancel_scope = resolved_cancel_scope,
                global_memory_store = global_memory_store,
                global_memory_provider = global_memory_provider,
                tool_policy_store = tool_policy_store,
                available_tools = available_tools,
                base_allowed_tools = base_allowed_tools,
            )
            continue
        end
        if !_check_inbound_rate_limit!(hub, msg, rate_limiter)
            continue
        end
        _process_message!(hub, store, processor, msg, before_process, after_process)
    end
end

function _spawn_ordered!(
    session_tasks::Dict{String,Task},
    session_tasks_lock::ReentrantLock,
    hub::MessageHubState,
    store::SessionStore,
    processor::Function,
    msg::InboundMessage,
    before_process::Union{Nothing,Function},
    after_process::Union{Nothing,Function},
    cancel_scope::SessionCancelScope,
)
    key = msg.session_key
    prev = get(session_tasks, key, nothing)

    task = Threads.@spawn begin
        # Wait for previous task in same session to finish (FIFO guarantee).
        if prev !== nothing && !istaskdone(prev)
            try
                wait(prev)
            catch _
                # previous task failed — continue processing
            end
        end
        # Clear (or create) the cancel flag at the start of each turn
        clear_cancel!(cancel_scope, key)
        try
            _process_message!(hub, store, processor, msg, before_process, after_process)
        catch e
            e isa InterruptException && return nothing
            @error "session task failed" session_key=key message_id=msg.message_id exception=(e, catch_backtrace())
        end
    end
    lock(session_tasks_lock) do
        session_tasks[key] = task
    end
end

function _wait_all!(session_tasks::Dict{String,Task})
    for (_, t) in session_tasks
        if !istaskdone(t)
            try
                wait(t)
            catch e
                @error "session task failed during shutdown" exception=(e, catch_backtrace())
            end
        end
    end
    empty!(session_tasks)
end

function _process_message!(
    hub::MessageHubState,
    store::SessionStore,
    processor::Function,
    msg::InboundMessage,
    before_process::Union{Nothing,Function},
    after_process::Union{Nothing,Function},
)
    session_key = msg.session_key
    session_lock = get_session_lock!(store, session_key)

    lock(session_lock) do
        history = load_history(store, session_key)

        user_text = message_text(msg)
        @info "message received" session_key=session_key chat_id=msg.chat_id chars=length(user_text) source=get(
            msg.metadata,
            "source",
            "user",
        )

        if before_process !== nothing
            try
                before_process(msg, history)
            catch e
                @warn "before_process hook failed" session_key=session_key message_id=msg.message_id exception=(
                    e,
                    catch_backtrace(),
                )
            end
        end

        processor_result = try
            processor(msg, history)
        catch e
            e isa InterruptException && rethrow()
            @error "processor failed" session_key=session_key message_id=msg.message_id exception=(e, catch_backtrace())
            "Sorry, something went wrong."
        end

        reply_text = ""
        reply_format = :plain
        assistant_metadata = Dict{String,Any}()
        if processor_result isa AbstractString
            reply_text = String(processor_result)
        elseif processor_result isa NamedTuple
            if hasproperty(processor_result, :text)
                reply_text = String(getproperty(processor_result, :text))
            else
                reply_text = string(processor_result)
            end
            if hasproperty(processor_result, :usage)
                usage = getproperty(processor_result, :usage)
                if usage !== nothing
                    assistant_metadata["usage"] = usage
                end
            end
            if hasproperty(processor_result, :metadata)
                extra = getproperty(processor_result, :metadata)
                if extra isa Dict
                    merge!(assistant_metadata, extra)
                end
            end
            if hasproperty(processor_result, :format)
                value = getproperty(processor_result, :format)
                if value isa Symbol
                    reply_format = value
                elseif value isa AbstractString
                    reply_format = Symbol(strip(String(value)))
                end
            end
        else
            reply_text = string(processor_result)
        end

        reply = OutboundMessage(
            channel = msg.channel,
            session_key = session_key,
            chat_id = msg.chat_id,
            text = reply_text,
            format = reply_format,
            correlation_id = msg.message_id,
            metadata = assistant_metadata,
        )

        user_turn = TurnRecord(
            :user,
            message_text(msg),
            msg.message_id,
            nothing,
            msg.timestamp,
        )

        assistant_turn = TurnRecord(
            :assistant,
            reply_text,
            reply.message_id,
            msg.message_id,
            reply.timestamp,
            assistant_metadata,
        )

        append_turn!(store, session_key, user_turn)
        append_turn!(store, session_key, assistant_turn)
        push!(history, user_turn)
        push!(history, assistant_turn)

        usage = get(assistant_metadata, "usage", nothing)
        if usage !== nothing
            @info "response sent" session_key=session_key chars=length(reply_text) input_tokens=get(
                usage,
                "input_tokens",
                0,
            ) output_tokens=get(usage, "output_tokens", 0)
        else
            @info "response sent" session_key=session_key chars=length(reply_text)
        end

        publish_outbound!(hub, reply)

        if after_process !== nothing
            try
                after_process(msg, history)
            catch e
                @warn "after_process hook failed" session_key=session_key message_id=msg.message_id exception=(
                    e,
                    catch_backtrace(),
                )
            end
        end
    end
end

end

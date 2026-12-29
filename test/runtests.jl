using Krill
using Test
using Aqua
using Krill.Telegram: HTTP, JSON3
using UUIDs
using Dates

const KRILL_FAST_TESTS = get(ENV, "KRILL_FAST_TESTS", "0") == "1"

# Ordered list of (test_item, relative_weight) for balanced parallel sharding.
# "__AQUA__" runs the Aqua.test_all code-quality suite concurrently with unit/runtime shards.
const KRILL_TEST_ITEMS = Tuple{String,Int}[
    # Heavy runtime / integration suites (placed first for LPT bin-packing)
    ("__AQUA__", 55),
    ("test_multimodal.jl", 42),
    ("test_memory_search.jl", 28),
    ("test_builtin_tools.jl", 22),
    ("test_streaming.jl", 20),
    ("test_tools_mcp.jl", 16),
    ("test_mcp_runtime.jl", 14),
    ("test_runtime_openai.jl", 14),
    ("test_runtime_gemini.jl", 14),
    ("test_prompt_context.jl", 12),
    ("test_runtime_memory.jl", 12),
    ("test_subagent.jl", 10),
    ("test_dispatch.jl", 8),
    ("test_channels.jl", 8),
    ("test_cron.jl", 8),
    ("test_global_memory.jl", 8),
    ("test_runtime.jl", 8),
    ("test_guardrails_policy.jl", 8),
    ("test_runtime_sessions.jl", 6),
    ("test_session_consumer.jl", 6),
    ("test_integration.jl", 6),
    ("test_providers.jl", 6),
    ("test_openai.jl", 6),
    ("test_gemini.jl", 6),
    ("test_agent.jl", 5),
    ("test_clawhub.jl", 5),
    ("test_claude_code.jl", 5),
    ("test_webhook.jl", 5),
    ("test_skills.jl", 5),
    ("test_security.jl", 5),
    ("test_gap_fixes.jl", 5),
    ("test_context_window.jl", 4),
    ("test_memory.jl", 4),
    ("test_sessions.jl", 4),
    ("test_message_hub.jl", 4),
    ("test_durable_queue.jl", 4),
    ("test_telegram_connector.jl", 3),
    ("test_normalize.jl", 3),
    ("test_types.jl", 2),
]

function _run_aqua_suite()
    @testset "Aqua" begin
        Aqua.test_all(
            Krill;
            ambiguities = false,
            stale_deps = (ignore = [:Test, :Dates, :UUIDs],),
            deps_compat = (ignore = [:Test, :Base64, :Dates, :SHA, :Sockets, :TOML, :UUIDs],),
        )
    end
end

function _run_test_items(items::Vector{String})
    include("test_helpers.jl")
    for item in items
        if item == "__AQUA__"
            _run_aqua_suite()
        else
            include(item)
        end
    end
end

function _partition_shards(items::Vector{Tuple{String,Int}}, nworkers::Int)
    shards = [String[] for _ in 1:nworkers]
    loads = zeros(Int, nworkers)
    for (name, weight) in sort(items; by = last, rev = true)
        idx = argmin(loads)
        push!(shards[idx], name)
        loads[idx] += weight
    end
    return filter(!isempty, shards)
end

function _select_test_items()
    filter_raw = strip(get(ENV, "KRILL_TEST_FILTER", ""))
    isempty(filter_raw) && return KRILL_TEST_ITEMS
    needles = [lowercase(strip(p)) for p in split(filter_raw, ',') if !isempty(strip(p))]
    isempty(needles) && return KRILL_TEST_ITEMS
    return filter(KRILL_TEST_ITEMS) do (name, _)
        lname = lowercase(name)
        any(n -> occursin(n, lname), needles)
    end
end

function _run_parallel_suite(items::Vector{Tuple{String,Int}}, nworkers::Int)
    shards = _partition_shards(items, nworkers)
    project_dir = dirname(Base.active_project())
    runtests_path = abspath(@__FILE__)
    worker_threads = max(2, cld(Sys.CPU_THREADS, length(shards)))
    base_cmd = Base.julia_cmd()

    println(
        "Running $(length(items)) test files across $(length(shards)) parallel workers " *
        "($(worker_threads) threads/worker, fast=$(KRILL_FAST_TESTS))...",
    )
    flush(stdout)
    t_all = time()

    results =
        Vector{NamedTuple{(:shard, :files, :ok, :elapsed, :output),Tuple{Int,Vector{String},Bool,Float64,String}}}(
            undef,
            length(shards),
        )

    @sync for (i, shard_files) in enumerate(shards)
        @async begin
            t0 = time()
            env = copy(ENV)
            env["KRILL_TEST_WORKER"] = "1"
            env["KRILL_TEST_FILES"] = join(shard_files, ",")
            env["KRILL_TEST_SHARD_ID"] = string(i)
            env["JULIA_NUM_THREADS"] = string(worker_threads)

            cmd = Cmd(
                `$(base_cmd) --startup-file=no --project=$(project_dir) --threads=$(worker_threads) $(runtests_path)`;
                env = env,
            )
            out_buf = IOBuffer()
            proc = run(pipeline(ignorestatus(cmd); stdout = out_buf, stderr = out_buf))
            elapsed = round(time() - t0; digits = 1)
            output = String(take!(out_buf))
            ok = success(proc)
            results[i] = (shard = i, files = shard_files, ok = ok, elapsed = elapsed, output = output)

            status_mark = ok ? "PASS" : "FAIL"
            println("  [$(status_mark)] Shard $(i)/$(length(shards)) ($(elapsed)s): $(join(shard_files, ", "))")
            flush(stdout)
        end
    end

    total_elapsed = round(time() - t_all; digits = 1)
    println("Parallel suite finished in $(total_elapsed)s.")
    flush(stdout)

    @testset "Krill.jl Parallel Test Suite" begin
        for r in results
            if !r.ok
                println("\n" * "="^72)
                println("FAILURE OUTPUT — Shard $(r.shard): $(join(r.files, ", "))")
                println("="^72)
                println(r.output)
            end
            @testset "Shard $(r.shard)" begin
                @test r.ok
            end
        end
    end
end

if get(ENV, "KRILL_TEST_WORKER", "0") == "1"
    assigned = [String(strip(f)) for f in split(get(ENV, "KRILL_TEST_FILES", ""), ',') if !isempty(strip(f))]
    _run_test_items(assigned)
else
    selected = _select_test_items()
    parallel_enabled = get(ENV, "KRILL_PARALLEL_TESTS", "1") != "0"
    default_workers = min(4, max(1, Sys.CPU_THREADS))
    requested_workers = something(tryparse(Int, get(ENV, "KRILL_TEST_WORKERS", "")), default_workers)
    nworkers = parallel_enabled ? min(max(1, requested_workers), length(selected)) : 1

    if nworkers > 1
        _run_parallel_suite(selected, nworkers)
    else
        _run_test_items(String[first(item) for item in selected])
    end
end

# Bounded current comparison. See runtime.jl for each same-effect manual body.
# No package resolution, installation, or compile-disabling flags.
const CURRENT_NAMES = [
    "exec_before_tiny",
    "exec_before_work",
    "exec_running_tiny",
    "exec_after",
    "exec_around",
    "call_before_tiny",
    "call_args_capture",
    "call_args_consume",
    "typed_call_args_capture",
    "typed_call_args_consume",
    "call_after_args",
    "typed_call_after_args",
    "assign_scalar",
    "assign_array_args",
    "typed_assign_array_args",
    "read_array_args",
    "typed_read_array_args",
    "exception_failure",
    "exec_noop",
    "call_noop"
]
ENV["ASPECT_RUNTIME_CASES"] = join(CURRENT_NAMES, ',')
const LOAD_START = time_ns()
using AspectWeaver
using AspectWeaver.Weaving
const LOAD_SECONDS = (time_ns() - LOAD_START) / 1e9
const SETUP_START = time_ns()
include(joinpath(@__DIR__, "runtime.jl"))
register_case("exec_noop", :execution, :noop)
register_case("call_noop", :call, :noop)
@assert Set(c.name for c in RUNTIME_CASES) == Set(CURRENT_NAMES)
const SETUP_SECONDS = (time_ns() - SETUP_START) / 1e9
statekey(s) = (s.trace, s.consumed, Tuple(s.array), s.value)
statecsv(s) = join((s.trace, s.consumed, s.array..., s.value), ':')

function measure_current(path, outdir)
    println(
        "Julia=",
        VERSION,
        " project=",
        Base.active_project(),
        " package=",
        pathof(AspectWeaver)
    )
    println(
        "package_load_seconds=",
        LOAD_SECONDS,
        " fixture_setup_weave_eval_seconds=",
        SETUP_SECONDS
    )
    # Process identity, computed once and written on every row like runtime.jl.
    run_id =
        (new_run_uuid(), string(VERSION), runtime_fixture_id(), round(Int, time()*1000))
    println(
        "run_uuid=",
        run_id[1],
        " fixture_id=",
        run_id[3],
        " started_unix_ms=",
        run_id[4]
    )
    versioninfo()
    start = time_ns()
    assert_semantics()
    println(
        "first_calls_semantic_checks_seconds=",
        (time_ns()-start)/1e9,
        " (includes JIT and assertion work, not pure compilation)"
    )
    ticks = UInt64[]
    for _ = 1:1000
        a = time_ns()
        b = time_ns()
        b > a && push!(ticks, b-a)
    end
    @assert !isempty(ticks)
    floor_ns = minimum(ticks)
    println("observed_time_ns_min_positive_delta=", floor_ns)
    mkpath(outdir)
    open(path, "w") do io
        println(
            io,
            "case,sample,variant,iterations,seconds,bytes,allocations,gctime,checksum,order,state,run_uuid,julia_version,fixture_id,started_unix_ms"
        )
        for c in RUNTIME_CASES
            plain, aop = timed_callable(c, c.plain), timed_callable(c, c.aop)
            warm = time_ns()
            for f in (plain, aop)
                batch(f, RuntimeState(), 1024)
                sample_batch(f, RuntimeState(), 1024)
            end
            println("WARMUP ", c.name, " seconds=", (time_ns()-warm)/1e9)
            iterations = 1024
            cal = time_ns()
            while true
                t = sample_batch(plain, RuntimeState(), iterations)
                t.time >= 0.02 && break
                iterations >= 2^24 && break
                iterations *= 2
            end
            slow = sample_batch(aop, RuntimeState(), iterations).time
            slow > 0.1 && (iterations=max(1024, round(Int, iterations*0.1/slow)))
            println(
                "CALIBRATION ",
                c.name,
                " seconds=",
                (time_ns()-cal)/1e9,
                " iterations=",
                iterations
            )
            for sample = 1:9
                variants =
                    isodd(sample) ? ((:plain, plain), (:aop, aop)) :
                    ((:aop, aop), (:plain, plain))
                expected = nothing
                for (order, (variant, f)) in enumerate(variants)
                    s = RuntimeState()
                    GC.gc()
                    t = sample_batch(f, s, iterations)
                    @assert t.time*1e9 > 1000floor_ns (c.name, "timer resolution")
                    observed = (t.value, statekey(s))
                    if expected === nothing
                        expected = observed
                    else
                        @assert observed == expected (
                            c.name,
                            sample,
                            "measured final state"
                        )
                    end
                    println(
                        io,
                        join(
                            (
                                c.name,
                                sample,
                                variant,
                                iterations,
                                t.time,
                                t.bytes,
                                Base.gc_alloc_count(t.gcstats),
                                t.gctime,
                                t.value,
                                order,
                                statecsv(s),
                                run_id...
                            ),
                            ','
                        )
                    )
                end
            end
            flush(io)
            println("MEASURED ", c.name)
        end
    end
    # Include real four-argument loop specialization, not just default wrapper.
    for c in RUNTIME_CASES
        open(joinpath(outdir, c.name*".ast.txt"), "w") do io
            show(io, MIME("text/plain"), RUNTIME_ASTS[c.name])
        end
        if c.name in
           ("exec_noop", "call_noop", "call_args_consume", "typed_call_args_consume")
            for (label, f) in (("plain", c.plain), ("aop", c.aop))
                open(joinpath(outdir, c.name*"."*label*".batch.core.llvm.txt"), "w") do io
                    code_llvm(
                        io,
                        batch,
                        Tuple{typeof(f), RuntimeState, Int, UInt64};
                        debuginfo = :none
                    )
                end
            end
        end
    end
    t = @timed [Ref(i) for i = 1:100]
    @assert t.bytes > 0 && Base.gc_alloc_count(t.gcstats) >= 100
    println(
        "ALLOCATION API PASS bytes=",
        t.bytes,
        " allocations=",
        Base.gc_alloc_count(t.gcstats)
    )
end

if abspath(PROGRAM_FILE) == @__FILE__
    measure_current(ARGS[1], ARGS[2])
end

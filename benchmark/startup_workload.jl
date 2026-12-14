# Fresh process per variant. Package timer includes using/compile-cache loading,
# not process startup. External runner measures whole-process wall separately.
const PACKAGE_LOAD = @timed @eval using AspectWeaver
using InteractiveUtils

mutable struct TelemetryState
    calls::UInt64
    captured::UInt64
end
capture!(s, x) = (s.calls += 1; s.captured += x; nothing)
function telemetry_kernel(s, x)
    for _ = 1:64
        x = (x ⊻ (x >> 13))*UInt64(0x9e3779b97f4a7c15) + UInt64(17)
    end
    x
end
function workload_fixture(variant)
    body = quote
        checksum = seed
        for x in data
            checksum = telemetry_kernel(s, x ⊻ checksum)
        end
        checksum
    end
    name = Symbol("telemetry_", variant)
    input = :(function $name(s::TelemetryState, data::Vector{UInt64}, seed::UInt64)
        ;$body;
    end)
    if variant == "plain"
        # Same observable telemetry as the capture advice, hand written.
        input = :(function $name(s::TelemetryState, data::Vector{UInt64}, seed::UInt64)
            checksum = seed
            for x in data
                argument = x ⊻ checksum
                capture!(s, argument)
                checksum = telemetry_kernel(s, argument)
            end
            checksum
        end)
        return input, Core.eval(@__MODULE__, input)
    end
    advice =
        @AdviceBeforeWithArgs(:mutable, jp -> :((refs, info) -> capture!(s, info.args[2])))
    if variant == "typed"
        advice = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(advice.before.generator, :typed)
        )
    end
    diagnostics = WeaveDiagnostic[]
    original = deepcopy(input)
    output = weave(
        input,
        [Aspect(@PointcutCallFunction(:telemetry_kernel), advice)];
        diagnostics,
        sym_prefix = :telemetry,
        call_scope = :complete
    )
    @assert sum(d.selected_count for d in diagnostics; init = 0) == 1
    @assert input == original
    output, Core.eval(@__MODULE__, output)
end
function telemetry_batch(f::F, data, n) where F
    state = TelemetryState(0, 0)
    checksum = UInt64(7)
    for _ = 1:n
        checksum = f(state, data, checksum)
    end
    (checksum, state.calls, state.captured)
end
function reference_workload(data, n)
    state = TelemetryState(0, 0)
    checksum = UInt64(7)
    for _ = 1:n, x in data
        argument = x ⊻ checksum
        capture!(state, argument)
        checksum = telemetry_kernel(state, argument)
    end
    (checksum, state.calls, state.captured)
end
workload_nodes(x) = x isa Expr ? 1 + sum(workload_nodes, x.args; init = 0) : 1
function write_workload_row(io, phase, variant, sample, iterations, t)
    checksum =
        t.value isa Tuple{UInt64, UInt64, UInt64} ? join(string.(t.value), ':') : "na"
    println(
        io,
        join(
            (
                phase,
                variant,
                sample,
                iterations,
                t.time,
                t.bytes,
                Base.gc_alloc_count(t.gcstats),
                t.gctime,
                checksum,
                getpid()
            ),
            ','
        )
    )
    flush(io)
end
function run_workload(path, variant; smoke = false)
    variant in ("plain", "mutable", "typed") || error("unknown variant")
    println(
        "Julia=",
        VERSION,
        " package=",
        pathof(AspectWeaver),
        " project=",
        Base.active_project()
    )
    versioninfo()
    println(
        "Local representative telemetry: 256 evolving integer transactions, kernel64, capture count+checksum. Applicability limited to this batch/capture pattern."
    )
    println(
        "firstcall = one batch invocation via invokelatest, includes wrapper specialization/JIT; steady uses same boundary. No baseline subtraction."
    )
    data = UInt64.(1:256)
    fixture = @timed workload_fixture(variant)
    ast, f = fixture.value
    # No invocation of f or measurement barrier before this firstcall timer.
    cold = @timed Base.invokelatest(telemetry_batch, f, data, 1)
    @assert cold.value == reference_workload(data, 1)
    n = smoke ? 2 : 32
    expected = reference_workload(data, n)
    Base.invokelatest(telemetry_batch, f, data, n)
    open(path, "w") do io
        println(
            io,
            "phase,variant,sample,iterations,seconds,bytes,allocations,gctime,checksum,pid"
        )
        write_workload_row(io, "package_load", variant, 1, 0, PACKAGE_LOAD)
        write_workload_row(io, "fixture_weave_eval", variant, 1, 0, fixture)
        write_workload_row(io, "firstcall_batch", variant, 1, 1, cold)
        for sample = 1:(smoke ? 1 : 5)
            GC.gc()
            t = @timed Base.invokelatest(telemetry_batch, f, data, n)
            @assert t.value == expected
            write_workload_row(io, "steady_batch", variant, sample, n, t)
        end
    end
    # Text proxies, not executable section size, resident JIT memory or sysimage growth.
    llvm = sprint(
        io -> code_llvm(
            io,
            f,
            Tuple{TelemetryState, Vector{UInt64}, UInt64};
            debuginfo = :none
        )
    )
    native = sprint(
        io -> code_native(
            io,
            f,
            Tuple{TelemetryState, Vector{UInt64}, UInt64};
            debuginfo = :none
        )
    )
    write(path*".llvm.txt", llvm)
    write(path*".native.txt", native)
    open(path*".size.csv", "w") do io
        println(io, "variant,ast_nodes,llvm_text_utf8_bytes,native_text_utf8_bytes")
        println(io, join((variant, workload_nodes(ast), sizeof(llvm), sizeof(native)), ','))
    end
    println("SEMANTICS PASS ", variant, " checksum/state=", expected)
end
if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) >= 2 ||
        error("usage: startup_workload.jl output.csv plain|mutable|typed [--smoke]")
    run_workload(ARGS[1], ARGS[2]; smoke = "--smoke" in ARGS)
end

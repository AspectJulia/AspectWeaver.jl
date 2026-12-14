# Run cost of woven calls with exit advice:
#   julia --startup-file=no --project=. benchmark/exit_advice.jl [output.csv]
# Each case weaves After, AfterThrowing or both onto one call through 1 or 3 layers and
# times a loop of woven calls on the success path and on the exception path.
# `regions` counts the exception regions (`:enter` statements) in the lowered loop.
using AspectWeaver

const SAMPLES = 7
const WARMUP = 2
const CALLS = Dict("success" => 1_000_000, "exception" => 20_000)

const KINDS = Dict(
    "after" => [@AdviceAfter(jp -> :(() -> (counter[] += 1)))],
    "after_throwing" => [@AdviceAfterThrowing(jp -> :(e -> (counter[] += 1)))],
    "both" => [
        @AdviceAfterThrowing(jp -> :(e -> (counter[] += 1))),
        @AdviceAfter(jp -> :(() -> (counter[] += 1)))
    ]
)

function woven_loop(scope, name, kind, layers, path)
    aspects =
        [Aspect(@PointcutCallFunction(:target), foldl(&, KINDS[kind])) for _ = 1:layers]
    call = :(target(x))
    body = path == "success" ? :(total += $call) : :(
        try
            $call
        catch
            total += 1
        end
    )
    definition = :(function $name(n)
        total = 0
        for i = 1:n
            x = $(path == "success" ? :i : :(-i))
            $body
        end
        total
    end)
    Core.eval(scope, weave(definition, aspects; call_scope = :complete))
    Core.eval(scope, name)
end

lowered_regions(f) = count(
    x -> Meta.isexpr(x, :enter) || nameof(typeof(x)) === :EnterNode,
    only(code_lowered(f, (Int,))).code
)

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path)
    scope = Module(:ExitAdvice)
    Core.eval(scope, quote
        const counter = Ref(0)
        @noinline target(x) = x < 0 ? throw(ArgumentError("negative")) : x
    end)
    open(path, "w") do io
        println(
            io,
            "case,regions,calls,min_seconds,median_seconds,median_allocations,median_bytes,samples,warmup,julia"
        )
        for kind in ("after", "after_throwing", "both"),
            layers in (1, 3),
            path in ("success", "exception")

            name = Symbol(kind, "_", layers, "_", path)
            f = woven_loop(scope, name, kind, layers, path)
            n = CALLS[path]
            run() = Base.invokelatest(f, n)
            for _ = 1:WARMUP
                run()
            end
            times = Float64[]
            allocations = Int[]
            bytes = Int[]
            for _ = 1:SAMPLES
                GC.gc()
                measurement = @timed run()
                push!(times, measurement.time)
                push!(allocations, Base.gc_alloc_count(measurement.gcstats))
                push!(bytes, measurement.bytes)
            end
            row = (
                name,
                lowered_regions(f),
                n,
                minimum(times),
                median(times),
                median(allocations),
                median(bytes),
                SAMPLES,
                WARMUP,
                VERSION
            )
            println(io, join(row, ','))
            flush(io)
            println(join(row, " | "))
        end
    end
end

run_benchmark(isempty(ARGS) ? joinpath(@__DIR__, "exit_advice.csv") : ARGS[1])

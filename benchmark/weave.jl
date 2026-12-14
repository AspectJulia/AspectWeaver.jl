# Dependency-free benchmark: julia --startup-file=no --project=. benchmark/weave.jl output.csv
using AspectWeaver

const CASES = [
    (name = "empty_small", width = 10, depth = 1, aspects = 0, matches = true),
    (name = "empty_large", width = 1000, depth = 1, aspects = 0, matches = true),
    (name = "single_small", width = 10, depth = 1, aspects = 1, matches = true),
    (name = "single_medium", width = 100, depth = 1, aspects = 1, matches = true),
    (name = "single_large", width = 1000, depth = 1, aspects = 1, matches = true),
    (name = "nested", width = 20, depth = 10, aspects = 1, matches = true),
    (name = "ten_aspects", width = 100, depth = 1, aspects = 10, matches = true),
    (name = "twenty_aspects", width = 100, depth = 1, aspects = 20, matches = true),
    (name = "no_matches", width = 1000, depth = 1, aspects = 20, matches = false)
]

function fixture(case)
    expressions = Any[]
    for i = 1:case.width
        ex = i
        for _ = 1:case.depth
            ex = Expr(:call, :identity, ex)
        end
        push!(expressions, ex)
    end
    input = Expr(:toplevel, expressions...)
    aspects = [
        Aspect(
            @PointcutCallFunction(case.matches ? :identity : :missing),
            @AdviceBefore(jp -> :(() -> nothing))
        ) for _ = 1:case.aspects
    ]
    input, aspects
end

node_count(x) = x isa Expr ? 1 + sum(node_count.(x.args); init = 0) : 1
median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path; samples = 7, warmup = 2)
    open(path, "w") do io
        open(path * ".samples.csv", "w") do raw
            println(
                io,
                "case,width,depth,aspects,selected_count,ast_nodes,median_seconds,median_allocations,median_bytes,min_seconds,samples,warmup,julia,os"
            )
            println(raw, "case,sample,seconds,allocations,bytes")
            for case in CASES
                input, aspects = fixture(case)
                original = deepcopy(input)
                diagnostics = WeaveDiagnostic[]
                weave(input, aspects; diagnostics)
                selected = sum(d.selected_count for d in diagnostics; init = 0)
                for _ = 1:warmup
                    weave(input, aspects)
                end
                times = Float64[]
                allocations = Int[]
                bytes = Int[]
                for sample = 1:samples
                    GC.gc()
                    measurement = @timed weave(input, aspects)
                    push!(times, measurement.time)
                    push!(allocations, Base.gc_alloc_count(measurement.gcstats))
                    push!(bytes, measurement.bytes)
                    println(
                        raw,
                        join(
                            (case.name, sample, times[end], allocations[end], bytes[end]),
                            ','
                        )
                    )
                end
                @assert input == original
                println(
                    io,
                    join(
                        (
                            case.name,
                            case.width,
                            case.depth,
                            case.aspects,
                            selected,
                            node_count(input),
                            median(times),
                            median(allocations),
                            median(bytes),
                            minimum(times),
                            samples,
                            warmup,
                            VERSION,
                            Sys.KERNEL
                        ),
                        ','
                    )
                )
                flush(io)
                flush(raw)
                println(
                    case.name,
                    " | median seconds=",
                    median(times),
                    " | allocations=",
                    median(allocations),
                    " | bytes=",
                    median(bytes)
                )
            end
        end
    end
end

run_benchmark(isempty(ARGS) ? joinpath(@__DIR__, "results.csv") : ARGS[1])

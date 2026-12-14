# Dependency-free benchmark of precedence ordering:
#   julia --startup-file=no --project=<root> benchmark/precedence_order.jl output.csv
# Run it with the candidate root and with a fixed copy of the base root, in
# alternating fresh processes, and compare the per-call columns.
using AspectWeaver

const SIZES = (8, 64, 1024)
const SAMPLES = 9
const WARMUP = 2
# Each sample repeats the call until roughly this many calls have run.
const TARGET_CALLS = 200_000

const POINTCUT = @PointcutExecutionFunction(:work)
const ADVICE = @AdviceNothing()

named_aspects(n) = Aspect[Aspect(POINTCUT, ADVICE; name = Symbol(:a, i)) for i = 1:n]

# A = 2m with `m + k => k`: each later registration releases an earlier one.
chain_constraints(n) = [Symbol(:a, n ÷ 2 + k) => Symbol(:a, k) for k = 1:(n÷2)]

# 2A edges consistent with a scrambled topological order; a fixed LCG keeps
# the input identical across Julia versions.
function random_constraints(n)
    state = UInt64(0x9e3779b97f4a7c15)
    next() = (state = state * 0x5851f42d4c957f2d + 0x14057b7ef767814f; state >> 33)
    topo = collect(1:n)
    for i = n:-1:2
        j = Int(next() % i) + 1
        topo[i], topo[j] = topo[j], topo[i]
    end
    constraints = Pair{Symbol, Symbol}[]
    for _ = 1:(2n)
        i, j = Int(next() % n) + 1, Int(next() % n) + 1
        i == j && continue
        i > j && ((i, j) = (j, i))
        push!(constraints, Symbol(:a, topo[i]) => Symbol(:a, topo[j]))
    end
    constraints
end

const CASES = [
    (name = "$(kind)_$n", aspects = named_aspects(n), precedence = build(n)) for
    n in SIZES for (kind, build) in (
        ("none", _ -> Pair{Symbol, Symbol}[]),
        ("chain", chain_constraints),
        ("random", random_constraints)
    )
]

function repeat_order(aspects, precedence, reps)
    total = 0
    for _ = 1:reps
        total += first(AspectWeaver.Weaving.aspect_order(aspects, precedence))
    end
    total
end

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path)
    open(path, "w") do io
        println(
            io,
            "case,aspects,constraints,reps,order_hash,min_ns_per_call,median_ns_per_call,allocs_per_call,bytes_per_call,julia,os"
        )
        for case in CASES
            order = AspectWeaver.Weaving.aspect_order(case.aspects, case.precedence)
            n = length(case.aspects)
            reps = max(1, TARGET_CALLS ÷ max(1, n + length(case.precedence)))
            for _ = 1:WARMUP
                repeat_order(case.aspects, case.precedence, reps)
            end
            times = Float64[]
            allocs = Float64[]
            bytes = Float64[]
            for _ = 1:SAMPLES
                GC.gc()
                measurement = @timed repeat_order(case.aspects, case.precedence, reps)
                push!(times, measurement.time * 1e9 / reps)
                push!(allocs, Base.gc_alloc_count(measurement.gcstats) / reps)
                push!(bytes, measurement.bytes / reps)
            end
            println(
                io,
                join(
                    (
                        case.name,
                        n,
                        length(case.precedence),
                        reps,
                        string(hash(order); base = 16),
                        round(minimum(times); digits = 1),
                        round(median(times); digits = 1),
                        median(allocs),
                        median(bytes),
                        VERSION,
                        Sys.KERNEL
                    ),
                    ","
                )
            )
        end
    end
end

length(ARGS) == 1 || error("usage: precedence_order.jl output.csv")
run_benchmark(only(ARGS))

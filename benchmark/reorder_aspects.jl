# Dependency-free benchmark of `reorder_aspects`:
#   julia --startup-file=no --project=<root> benchmark/reorder_aspects.jl output.csv
# Run it with the candidate root and with a fixed copy of the base root, in
# alternating fresh processes, and compare the per-call columns.
using AspectWeaver

const SIZES = (10, 1000, 100_000)
const SAMPLES = 9
const WARMUP = 2
# Each sample repeats the call until roughly this many Aspects have been reordered.
const TARGET_ASPECTS = 2_000_000

const POINTCUT = @PointcutExecutionFunction(:work)
const ADVICE = @AdviceNothing()

snapshot(n) = inspect_aspects(
    Aspect[Aspect(POINTCUT, ADVICE; name = Symbol(:a, i)) for i = 1:n];
    sym_prefix = :bench
)

# A fixed LCG keeps the scrambled permutation identical across Julia versions.
function scrambled(n)
    state = UInt64(0x9e3779b97f4a7c15)
    permutation = collect(1:n)
    for i = n:-1:2
        state = state * 0x5851f42d4c957f2d + 0x14057b7ef767814f
        j = Int((state >> 33) % i) + 1
        permutation[i], permutation[j] = permutation[j], permutation[i]
    end
    permutation
end

const CASES = [
    (name = "$(kind)_$n", snapshot = snapshot(n), permutation = build(n)) for n in SIZES for
    (kind, build) in (
        ("reverse", n -> collect(n:-1:1)),
        ("scrambled", scrambled),
        ("scrambled_uint", n -> UInt.(scrambled(n)))
    )
]

function repeat_reorder(snapshot, permutation, reps)
    total = 0
    for _ = 1:reps
        total += first(reorder_aspects(snapshot, permutation).registration_indices)
    end
    total
end

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path)
    open(path, "w") do io
        println(
            io,
            "case,aspects,reps,result_hash,min_ns_per_call,median_ns_per_call,allocs_per_call,bytes_per_call,julia,os"
        )
        for case in CASES
            n = length(case.snapshot.aspects)
            result = reorder_aspects(case.snapshot, case.permutation)
            result_hash = hash((result.registration_indices, result.order))
            reps = max(1, TARGET_ASPECTS ÷ n)
            for _ = 1:WARMUP
                repeat_reorder(case.snapshot, case.permutation, reps)
            end
            times = Float64[]
            allocs = Float64[]
            bytes = Float64[]
            for _ = 1:SAMPLES
                GC.gc()
                measurement = @timed repeat_reorder(case.snapshot, case.permutation, reps)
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
                        reps,
                        string(result_hash; base = 16),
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

length(ARGS) == 1 || error("usage: reorder_aspects.jl output.csv")
run_benchmark(only(ARGS))

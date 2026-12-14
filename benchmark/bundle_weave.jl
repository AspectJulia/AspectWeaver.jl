# Dependency-free benchmark of weaving a small AST with an AspectBundle:
#   julia --startup-file=no --project=<root> benchmark/bundle_weave.jl output.csv
# Run it with the candidate root and with a fixed copy of the base root, in
# alternating fresh processes, and compare the per-call columns.
using AspectWeaver

module BundleOwner end

const SIZES = (4, 32, 256)
const SAMPLES = 9
const WARMUP = 2
# Each sample repeats the call until roughly this many Aspects have been ordered.
const TARGET_WORK = 200_000

const POINTCUT = @PointcutExecutionFunction(:work)
const ADVICE = @AdviceNothing()
const SOURCE = :(f(x) = x + 1)

bundle(n) = AspectBundle(
    BundleOwner;
    aspects = NamedTuple{ntuple(i -> Symbol(:a, i), n)}(
        ntuple(_ -> Aspect(POINTCUT, ADVICE), n)
    )
)

qualified(i) = Symbol("Main.BundleOwner.a", i)
# A = 2m with `m + k => k`: each later registration releases an earlier one.
chain_constraints(n) = [qualified(n ÷ 2 + k) => qualified(k) for k = 1:(n÷2)]

const CASES = [
    (name = "$(kind)_$(api)_$n", api, bundle = bundle(n), precedence = build(n)) for
    n in SIZES for (kind, build) in
    (("none", _ -> Pair{Symbol, Symbol}[]), ("chain", chain_constraints)) for
    api in (:weave, :preview)
]

call(case) =
    case.api === :weave ?
    weave(SOURCE, case.bundle; sym_prefix = :p, precedence = case.precedence) :
    preview_weave(
        SOURCE,
        case.bundle;
        sym_prefix = :p,
        precedence = case.precedence,
        detail = :generated
    ).after

function repeat_call(case, reps)
    total = 0
    for _ = 1:reps
        total += length(call(case).args)
    end
    total
end

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path)
    open(path, "w") do io
        println(
            io,
            "case,aspects,constraints,reps,output_hash,min_ns_per_call,median_ns_per_call,allocs_per_call,bytes_per_call,julia,os"
        )
        for case in CASES
            output = call(case)
            n = length(case.bundle.aspects)
            reps = max(1, TARGET_WORK ÷ (8 * (n + length(case.precedence))))
            for _ = 1:WARMUP
                repeat_call(case, reps)
            end
            times = Float64[]
            allocs = Float64[]
            bytes = Float64[]
            for _ = 1:SAMPLES
                GC.gc()
                measurement = @timed repeat_call(case, reps)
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
                        string(hash(string(output)); base = 16),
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

length(ARGS) == 1 || error("usage: bundle_weave.jl output.csv")
run_benchmark(only(ARGS))

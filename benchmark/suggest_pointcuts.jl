# Pointcut suggestions on many identical and distinct targets, and on targets under
# deep named-function or alternating module/function nesting. Identical targets make
# every candidate select the same occurrences (high overlap); distinct names make
# most candidates select one target (low overlap, many candidates). Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/suggest_pointcuts.jl output.csv
# Each case runs once to compile, then `samples` times; time, bytes and allocation
# count (`Base.gc_alloc_count`, Julia's tracked allocations) per run, and the
# result's retained size (`Base.summarysize`).
using AspectWeaver

identical(n) = Expr(:block, (:(@attr target f(1)) for _ = 1:n)...)
distinct(n) = Expr(:block, (:(@attr target $(Symbol("g", i))(1)) for i = 1:n)...)
scoped(n) = Expr(
    :module,
    true,
    :App,
    Expr(
        :block,
        Expr(
            :function,
            :(work()),
            Expr(:block, (:(@attr target f(1)) for _ = 1:n)..., :(@attr target x = 1))
        )
    )
)

# `count` identical targets inside `depth` nested named functions; with `modules`,
# every other level is a module so each target also has module-path scopes.
function nested(depth, count; modules = false, names = false)
    code = Expr(
        :block,
        (
            names ? :(@attr target $(Symbol("g", i))(1)) : :(@attr target f(1)) for
            i = 1:count
        )...
    )
    for level = depth:-1:1
        code =
            modules && isodd(level) ?
            Expr(:module, true, Symbol("M", level), Expr(:block, code)) :
            Expr(:function, Expr(:call, Symbol("w", level)), Expr(:block, code))
    end
    code
end

const CASES = [
    ("identical_1", identical(1)),
    ("identical_100", identical(100)),
    ("identical_1000", identical(1000)),
    ("distinct_100", distinct(100)),
    ("distinct_300", distinct(300)),
    ("scoped_identical_1000", scoped(1000)),
    ("depth_4_targets_100", nested(4, 100)),
    ("depth_16_targets_100", nested(16, 100)),
    ("depth_64_targets_100", nested(64, 100)),
    ("depth_256_targets_100", nested(256, 100)),
    ("depth_64_targets_10", nested(64, 10)),
    ("depth_64_targets_1000", nested(64, 1000)),
    ("mixed_depth_64_targets_100", nested(64, 100; modules = true)),
    ("depth_64_distinct_100", nested(64, 100; names = true))
]

function measure(f, samples)
    f()
    times, bytes, allocs = Float64[], Int[], Int[]
    for _ = 1:samples
        GC.gc()
        stats = @timed f()
        push!(times, stats.time)
        push!(bytes, stats.bytes)
        push!(allocs, Base.gc_alloc_count(stats.gcstats))
    end
    times, bytes, allocs
end

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path; samples = 7)
    open(path, "w") do io
        println(
            io,
            "case,candidates,min_ms,median_ms,min_bytes,median_bytes,min_allocs,retained_bytes"
        )
        for (name, code) in CASES
            result = suggest_pointcuts(code)
            count, retained = length(result.candidates), Base.summarysize(result)
            times, bytes, allocs =
                measure(() -> suggest_pointcuts(code), name == "identical_1" ? 50 : samples)
            line = join(
                (
                    name,
                    count,
                    round(1000 * minimum(times); digits = 4),
                    round(1000 * median(times); digits = 4),
                    minimum(bytes),
                    median(bytes),
                    minimum(allocs),
                    retained
                ),
                ","
            )
            println(io, line)
            println(line)
        end
    end
end

run_benchmark(get(ARGS, 1, "suggest_pointcuts.csv"))

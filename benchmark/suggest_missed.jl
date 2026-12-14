# Retained misses of Pointcut suggestions on T distinctly named targets, where each
# name-specific candidate misses the other T-1 targets. Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/suggest_missed.jl output.csv [T...]
# Each case runs once to compile, then `samples` times with `GC.gc()` before each run.
# Columns: candidates, total missed elements, retained result size
# (`Base.summarysize`), minimum and median time, allocated bytes and allocation count.
using AspectWeaver

distinct(n) = Expr(:block, (:(@attr target $(Symbol("g", i))(1)) for i = 1:n)...)

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path, sizes)
    open(path, "w") do io
        header = "case,candidates,missed_total,retained_bytes,min_ms,median_ms,min_bytes,min_allocs"
        println(io, header)
        println(header)
        for n in sizes
            code = distinct(n)
            result = suggest_pointcuts(code)
            samples = n <= 100 ? 15 : n <= 1000 ? 7 : 3
            times, bytes, allocs = Float64[], Int[], Int[]
            for _ = 1:samples
                GC.gc()
                stats = @timed suggest_pointcuts(code)
                push!(times, stats.time)
                push!(bytes, stats.bytes)
                push!(allocs, Base.gc_alloc_count(stats.gcstats))
            end
            line = join(
                (
                    "distinct_$n",
                    length(result.candidates),
                    sum(c -> c.missed_count, result.candidates),
                    Base.summarysize(result),
                    round(1000 * minimum(times); digits = 3),
                    round(1000 * median(times); digits = 3),
                    minimum(bytes),
                    minimum(allocs)
                ),
                ","
            )
            println(io, line)
            println(line)
        end
    end
end

run_benchmark(
    get(ARGS, 1, "suggest_missed.csv"),
    length(ARGS) > 1 ? parse.(Int, ARGS[2:end]) : [1, 10, 100, 1000, 3000]
)

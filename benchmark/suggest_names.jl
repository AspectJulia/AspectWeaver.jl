# Pointcut suggestions on T targets with distinct names, T targets sharing one or 30
# names, and T distinct targets each inside its own named function (name-specific
# Within candidates). Distinct names give about 4T name-specific candidates.
# Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/suggest_names.jl output.csv [T...]
# Each case runs once to compile, then `samples` times with `GC.gc()` before each run.
# Columns: candidates, minimum and median time, allocated bytes and allocation count.
using AspectWeaver

distinct(n) = Expr(:block, (:(@attr target $(Symbol("g", i))(1)) for i = 1:n)...)
same(n) = Expr(:block, (:(@attr target f($i)) for i = 1:n)...)
shared(n) = Expr(:block, (:(@attr target $(Symbol("p", i % 30))($i)) for i = 1:n)...)
functions(n) = Expr(
    :block,
    (
        Expr(
            :function,
            Expr(:call, Symbol("w", i)),
            Expr(:block, :(@attr target $(Symbol("g", i))(1)))
        ) for i = 1:n
    )...
)

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path, sizes)
    open(path, "w") do io
        header = "case,candidates,min_ms,median_ms,min_bytes,min_allocs"
        println(io, header)
        println(header)
        for n in sizes,
            (label, build) in (
                ("distinct", distinct),
                ("same", same),
                ("shared30", shared),
                ("functions", functions)
            )

            code = build(n)
            result = suggest_pointcuts(code)
            samples = n <= 100 ? 15 : n <= 1000 ? 5 : 3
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
                    "$(label)_$n",
                    length(result.candidates),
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
    get(ARGS, 1, "suggest_names.csv"),
    length(ARGS) > 1 ? parse.(Int, ARGS[2:end]) : [1, 10, 100, 1000, 3000]
)

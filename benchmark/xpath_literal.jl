# XPath string literals (`xpath_literal`) for values with both quote kinds, and the
# selection that uses them. Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/xpath_literal.jl output.csv
# For each case: the literal's length and `concat` argument count, the time and
# allocations of building it, and the time of `PointcutCallFunction(pattern)` selecting
# on a prebuilt XML index (fresh query cache per run). Each measurement warms up, runs
# `GC.gc()` and is repeated `SAMPLES` times; the CSV keeps the minimum and median.
using AspectWeaver
using SHA

const W = AspectWeaver.Weaving
const SAMPLES = 15
const LITERAL_REPEATS = 1000
const CALLS = 200

const CASES = [
    "single_quote_heavy" => repeat("a'", 1000) * "b\"c",
    "single_quote_heavy_400" => repeat("a'", 400) * "b\"c",
    "double_quote_heavy" => repeat("a\"", 1000) * "b'c",
    "balanced" => repeat("a'b\"", 200),
    "single_kind" => repeat("a'", 1000),
    "short_mixed" => "名'\"x"
]

# `CALLS` calls; every fourth one is to a function whose name contains the pattern.
function fixture(pattern)
    calls = Any[]
    for i = 1:CALLS
        name = i % 4 == 0 ? string("f", i, pattern, "g") : string("f", i, "_other")
        push!(calls, Expr(:call, Symbol(name), i))
    end
    Expr(:block, calls...)
end

function measure(f)
    f()
    f()
    samples = map(1:SAMPLES) do _
        GC.gc()
        m = @timed f()
        (m.time, Base.gc_alloc_count(m.gcstats), m.bytes)
    end
    times = sort(first.(samples))
    allocs = minimum(s -> s[2], samples)
    bytes = minimum(s -> s[3], samples)
    times[1], times[cld(SAMPLES, 2)], allocs, bytes
end

function main(path)
    rows = String[]
    push!(
        rows,
        "case,literal_bytes,concat_args,literal_min_ns,literal_median_ns," *
        "literal_allocs,literal_bytes_alloc,select_min_ms,select_median_ms," *
        "select_allocs,select_bytes,selected,result_sha256"
    )
    for (case, pattern) in CASES
        literal = W.xpath_literal(pattern)
        # Each separator `,"'",` (or `,'"',`) is one argument and adds two commas.
        args =
            startswith(literal, "concat(") ?
            count(==(','), literal) - count(==(','), pattern) + 1 : 1
        lmin, lmed, lallocs, lbytes = measure(() -> for _ = 1:LITERAL_REPEATS
            W.xpath_literal(pattern)
        end)
        index = W.structure_index(fixture(pattern))
        pointcut = W.PointcutCallFunction(pattern)
        selected() = first.(W.selected_occurrences(index, pointcut))
        # libxml2 rejects an expression with about 1,000 `concat` arguments.
        select_columns = try
            result = selected()
            smin, smed, sallocs, sbytes = measure(selected)
            (
                round(smin * 1e3; digits = 3),
                round(smed * 1e3; digits = 3),
                sallocs,
                sbytes,
                length(result),
                bytes2hex(sha256(repr(result)))
            )
        catch err
            err isa W.EzXML.XMLError || rethrow()
            ("ERROR", "ERROR", "", "", "", "ERROR")
        end
        push!(
            rows,
            join(
                (
                    case,
                    sizeof(literal),
                    args,
                    round(lmin / LITERAL_REPEATS * 1e9; digits = 1),
                    round(lmed / LITERAL_REPEATS * 1e9; digits = 1),
                    lallocs ÷ LITERAL_REPEATS,
                    lbytes ÷ LITERAL_REPEATS,
                    select_columns...
                ),
                ","
            )
        )
    end
    write(path, join(rows, "\n") * "\n")
    println(join(rows, "\n"))
end

length(ARGS) == 1 || error("usage: benchmark/xpath_literal.jl output.csv")
main(ARGS[1])

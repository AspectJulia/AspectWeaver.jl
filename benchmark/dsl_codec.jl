# Pointcut DSL reader and writer on large inputs. Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/dsl_codec.jl output.csv
# Each case runs once to compile, then `samples` times; time and bytes per run.
using AspectWeaver

const W = AspectWeaver.Weaving

keywords_text(k) =
    "PC(:call_function) & RuntimeArgs(; " * join(("k$i = :Int" for i = 1:k), ", ") * ")"
flat_text(n) = "|(" * join(fill("PC(:call_function)", n), ", ") * ")"
vector_text(T, n) =
    "PC(:execution_function; args=[ArgumentSpec(:normal, nothing, nothing, false, false, " *
    T *
    "[" *
    join(("$i" for i = 1:n), ", ") *
    "])])"
long_string = repeat("x", 1024)
over_limit = PC(:execution_function; args = [AType(Any[long_string for _ = 1:10_000])])
large_write = PC(
    :execution_function;
    args = [AType(Any[i for i = 1:20_000]), AType(Symbol[Symbol("s", i) for i = 1:20_000])]
)
# Quoted syntax: wide and deep type syntax in conditions, and a large expression.
wide_type =
    Expr(:curly, :Tuple, (:(Dict{Symbol, Vector{$(Symbol("T", i % 4))}}) for i = 1:2000)...)
deep_type = foldl((t, _) -> Expr(:curly, :Vector, t), 1:100; init = :Int)
dotted = foldl((t, i) -> Expr(:., t, QuoteNode(Symbol("M", i))), 1:100; init = :Main)
large_expression = Expr(
    :call,
    :g,
    (:(f(x.y, $i, $("s$i"), $(QuoteNode(Symbol("q", i))))) for i = 1:2000)...
)
runtime_write =
    PC(:call_function) & RuntimeArgs(wide_type; k = deep_type) & RuntimeIf(dotted)
atype_write = PC(:execution_function; args = [AType(wide_type), AType(deep_type, :x)])
expression_write = PC(
    :execution_function;
    args = [ArgumentSpec(:normal, nothing, nothing, false, false, large_expression)]
)
runtime_text = W._dsl_write(runtime_write)
small = PC(:call_function; pattern = :f) & Tagged(:t) & RuntimeArgs(:Int; k = :String)
small_text = W._dsl_write(small)

# Cases over a limit must fail with ArgumentError.
attempt(f) =
    try
        f()
    catch error
        error isa ArgumentError || rethrow()
        nothing
    end

keywords_100, keywords_1000, keywords_10000 = keywords_text.((100, 1000, 10_000))
flat_100, flat_1000 = flat_text.((100, 1000))
vector_int, vector_any, vector_untyped = vector_text.(("Int", "Any", ""), 10_000)

const CASES = [
    ("read_keywords_100", () -> parse_pointcut(keywords_100)),
    ("read_keywords_1000", () -> parse_pointcut(keywords_1000)),
    ("read_keywords_10000", () -> parse_pointcut(keywords_10000)),
    ("read_flat_union_1000", () -> attempt(() -> parse_pointcut(flat_1000))),
    ("read_flat_union_100", () -> parse_pointcut(flat_100)),
    ("read_vector_Int_10000", () -> parse_pointcut(vector_int)),
    ("read_vector_Any_10000", () -> parse_pointcut(vector_any)),
    ("read_vector_untyped_10000", () -> parse_pointcut(vector_untyped)),
    ("write_over_limit", () -> attempt(() -> W._dsl_write(over_limit))),
    ("write_large", () -> W._dsl_write(large_write)),
    ("show_large", () -> repr(large_write)),
    ("write_runtime_syntax", () -> W._dsl_write(runtime_write)),
    ("write_atype_syntax", () -> W._dsl_write(atype_write)),
    ("write_expression", () -> W._dsl_write(expression_write)),
    ("read_runtime_syntax", () -> parse_pointcut(runtime_text)),
    ("read_small", () -> parse_pointcut(small_text)),
    ("write_small", () -> W._dsl_write(small)),
    ("show_small", () -> repr(small))
]

function measure(f, samples)
    f()
    times, bytes = Float64[], Int[]
    for _ = 1:samples
        GC.gc()
        stats = @timed f()
        push!(times, stats.time)
        push!(bytes, stats.bytes)
    end
    times, bytes
end

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path; samples = 7)
    open(path, "w") do io
        println(io, "case,min_ms,median_ms,min_bytes,median_bytes")
        for (name, f) in CASES
            times, bytes = measure(f, endswith(name, "small") ? 200 : samples)
            line = join(
                (
                    name,
                    round(1000 * minimum(times); digits = 4),
                    round(1000 * median(times); digits = 4),
                    minimum(bytes),
                    median(bytes)
                ),
                ","
            )
            println(io, line)
            println(line)
        end
    end
end

run_benchmark(get(ARGS, 1, "dsl_codec.csv"))

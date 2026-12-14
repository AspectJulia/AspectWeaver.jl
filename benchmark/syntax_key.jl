# Time and allocations of `syntax_key` on type syntax of varying depth and width.
#
#   julia --startup-file=no --project=. benchmark/syntax_key.jl out.csv [--smoke]
#
# Each case builds its syntax outside the measured section, checks it is unchanged
# afterwards, warms up twice, runs `GC.gc()` before each of the samples and records the
# time, allocated bytes and allocation count of `repeat` calls. The CSV keeps the
# minimum and median time, median bytes and count per call, and the key's SHA-256 so
# that runs of two revisions can be compared.
using AspectWeaver
using SHA

const key = AspectWeaver.Weaving.syntax_key

median(v) = (
    s = sort(v);
    n = length(s);
    isodd(n) ? s[div(n + 1, 2)] : (s[div(n, 2)] + s[div(n, 2)+1]) / 2
)

# `Vector{Vector{...{Int}}}` nested `depth` times.
deep_curly(depth) = foldl((inner, _) -> Expr(:curly, :Vector, inner), 1:depth; init = :Int)
# `Tuple{T1, ..., Twidth}`, every parameter a distinct name.
wide_curly(width) = Expr(:curly, :Tuple, (Symbol("T", i) for i = 1:width)...)
# `M1.M2. ... .Mdepth`, which nests `.` with a QuoteNode at every level.
deep_dot(depth) =
    foldl((inner, i) -> Expr(:., inner, QuoteNode(Symbol("M", i))), 2:depth; init = :M1)
# A square tree: `Dict{K, Dict{K, ...}}` with `width` parameters per level.
tree(depth, width) =
    depth == 0 ? :Int : Expr(:curly, :Dict, (tree(depth - 1, width) for _ = 1:width)...)

const CASES = [
    ("symbol", :Int, 20_000),
    ("vector_int", :(Vector{Int}), 20_000),
    ("dict_nested", :(Dict{Symbol, Vector{Float64}}), 20_000),
    ("union_val", :(Union{Val{:x}, Base.Int, NTuple{3, Int}}), 20_000),
    ("escaped", Expr(:curly, :Tuple, Symbol("a,b"), Symbol("c(d)")), 20_000),
    ("deep_curly_10", deep_curly(10), 5_000),
    ("deep_curly_100", deep_curly(100), 500),
    ("deep_curly_1000", deep_curly(1000), 20),
    ("deep_dot_100", deep_dot(100), 500),
    ("deep_dot_1000", deep_dot(1000), 20),
    ("wide_curly_10", wide_curly(10), 5_000),
    ("wide_curly_1000", wide_curly(1000), 50),
    ("tree_4x4", tree(4, 4), 200),
    ("tree_8x2", tree(8, 2), 200)
]

function run_case(syntax, repeat)
    local result
    for _ = 1:repeat
        result = key(syntax)
    end
    result
end

function main(args)
    out = args[1]
    smoke = "--smoke" in args
    samples = smoke ? 2 : 9
    rows =
        String["case,repeat,samples,min_ns_per_call,median_ns_per_call,bytes_per_call,allocs_per_call,key_sha256,julia,os",]
    for (name, syntax, repeat) in CASES
        repeat = smoke ? max(1, div(repeat, 100)) : repeat
        before = repr(syntax)
        expected = run_case(syntax, 1)
        run_case(syntax, repeat)
        run_case(syntax, repeat)
        times = Float64[]
        bytes = Float64[]
        counts = Float64[]
        for _ = 1:samples
            GC.gc()
            m = @timed run_case(syntax, repeat)
            m.value == expected || error("$name: key changed between runs")
            push!(times, m.time * 1e9 / repeat)
            push!(bytes, m.bytes / repeat)
            push!(counts, Base.gc_alloc_count(m.gcstats) / repeat)
        end
        repr(syntax) == before || error("$name: input changed")
        digest = bytes2hex(sha256(expected))
        push!(
            rows,
            join(
                (
                    name,
                    repeat,
                    samples,
                    round(minimum(times); digits = 1),
                    round(median(times); digits = 1),
                    round(median(bytes); digits = 1),
                    round(median(counts); digits = 2),
                    digest,
                    VERSION,
                    Sys.KERNEL
                ),
                ","
            )
        )
        println(rows[end])
    end
    write(out, join(rows, "\n") * "\n")
end

main(ARGS)

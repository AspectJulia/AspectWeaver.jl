# Time and allocations of copying isbits vectors in syntax and of a preview that copies one.
#
#   julia --startup-file=no --project=. benchmark/vector_copy.jl out.csv [--smoke]
#
# `helper_K` copies a `Vector{Int}` of length K through `syntax_deepcopy_internal` with a
# fresh table. `preview_K` repeats `preview_weave` on a prepared context of
# `sink30(1, ..., K)` with a before Advice selecting `sink30`; the selected occurrence's
# `arg_exprs` is a `Vector{Int}` copied on first access. Each case warms up twice, runs
# `GC.gc()` before each sample and records the time, bytes and allocation count per call.
# The CSV keeps the minimum and median time, median bytes and count, and a SHA-256 of
# the result so that two revisions can be compared.
using AspectWeaver
using SHA

const W = AspectWeaver.Weaving

median(v) = (
    s = sort(v);
    n = length(s);
    isodd(n) ? s[div(n + 1, 2)] : (s[div(n, 2)] + s[div(n, 2)+1]) / 2
)

function copy_helper(x)
    W.syntax_deepcopy_internal(x, IdDict{Any, Any}())
end

function check_helper(x)
    stackdict = IdDict{Any, Any}()
    y = W.syntax_deepcopy_internal(x, stackdict)
    y == x && typeof(y) == typeof(x) && y !== x || error("helper copy differs")
    W.syntax_deepcopy_internal(x, stackdict) === y || error("table not used")
    # One vector reached twice in a tuple keeps one copy.
    t = W.syntax_deepcopy_internal((x, x), IdDict{Any, Any}())
    t[1] === t[2] && t[1] !== x || error("sharing differs")
    repr(y)
end

const ADVICE = @AdviceBefore(jp -> :(() -> nothing))

function cases(smoke)
    ks = smoke ? (10, 1000) : (10, 1000, 100_000)
    helper = [
        (
            name = "helper_$k",
            repeat = smoke ? 10 : div(1_000_000, k) + 10,
            setup = () -> collect(1:k),
            run = copy_helper,
            digest = check_helper
        ) for k in ks
    ]
    preview = [
        (
            name = "preview_$k",
            repeat = smoke ? 1 : (k <= 1000 ? 20 : 2),
            setup = () -> prepare_inspection_context(
                Expr(:toplevel, Expr(:call, :sink30, collect(1:k)...))
            ),
            run = context -> preview_weave(
                context,
                [Aspect(@PCCallFunc(:sink30), ADVICE)];
                sym_prefix = :bench
            ),
            digest = p -> string(p.after) * string(p.summary)
        ) for k in ks
    ]
    [helper; preview]
end

function run_case(run, input, repeat)
    local result
    for _ = 1:repeat
        result = run(input)
    end
    result
end

function main(args)
    out = args[1]
    smoke = "--smoke" in args
    samples = smoke ? 2 : 7
    rows =
        String["case,repeat,samples,min_ns_per_call,median_ns_per_call,bytes_per_call,allocs_per_call,result_sha256,julia,os",]
    for case in cases(smoke)
        input = case.setup()
        expected = bytes2hex(sha256(case.digest(case.run(input))))
        run_case(case.run, input, case.repeat)
        run_case(case.run, input, case.repeat)
        times = Float64[]
        bytes = Float64[]
        counts = Float64[]
        for _ = 1:samples
            GC.gc()
            m = @timed run_case(case.run, input, case.repeat)
            bytes2hex(sha256(case.digest(m.value))) == expected ||
                error("$(case.name): result changed between runs")
            push!(times, m.time * 1e9 / case.repeat)
            push!(bytes, m.bytes / case.repeat)
            push!(counts, Base.gc_alloc_count(m.gcstats) / case.repeat)
        end
        push!(
            rows,
            join(
                (
                    case.name,
                    case.repeat,
                    samples,
                    round(minimum(times); digits = 1),
                    round(median(times); digits = 1),
                    round(median(bytes); digits = 1),
                    round(median(counts); digits = 2),
                    expected,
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

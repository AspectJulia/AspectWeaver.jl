# Time and allocations of the static positional arity of a call, as the index XML and
# the walk selection of `@PCCallFunc(name, argc)` compute it.
#
#   julia --startup-file=no --project=. benchmark/call_arity.jl out.csv [--smoke]
#
# Each case is a call `work(a1, ..., aP; k1 = 1, ..., kK)` with P + K = N for N in 4, 64
# and 1024: all positional (`pos`), half keywords (`mixed`), or with a positional splat
# first (`splat`, no static arity). `argc` calls `static_argc` on its node, `xml` builds
# the node's index element with `to_xml`, `match` runs the walk selection's
# `occurrence_matches` for `@PCCallFunc(:work, P)`, and `select` runs `select_joinpoints`
# on the call. Each case warms up twice, runs `GC.gc()` before each sample and records
# the time, bytes and allocation count per call. The CSV keeps the minimum and median
# time, median bytes and count, and a SHA-256 of the result so that two revisions can be
# compared.
using AspectWeaver
using SHA

const AJ = AspectWeaver

median(v) = (
    s = sort(v);
    n = length(s);
    isodd(n) ? s[div(n + 1, 2)] : (s[div(n, 2)] + s[div(n, 2)+1]) / 2
)

function call_args(shape, n)
    p = shape == :mixed ? div(n, 2) : n
    k = n - p
    positional = Any[Symbol(:a, i) for i = 1:p]
    shape == :splat && (positional[1] = Expr(:(...), :xs))
    args =
        k == 0 ? positional :
        Any[Expr(:parameters, (Expr(:kw, Symbol(:k, i), i) for i = 1:k)...); positional]
    args, p
end

callnode(args) =
    AJ.Weaving.FunctionCallNode(Expr(:call, :work, args...), :work, [], args, false, [])

function cases(smoke)
    ns = smoke ? (4, 64) : (4, 64, 1024)
    result = []
    for n in ns, shape in (:pos, :mixed, :splat)
        args, p = call_args(shape, n)
        node = callnode(args)
        pc = @PCCallFunc(:work, p)
        fast = smoke ? 10 : div(200_000, n) + 10
        push!(
            result,
            (
                name = "argc_$(shape)_$n",
                repeat = fast,
                input = node,
                run = AJ.Weaving.static_argc,
                digest = repr
            ),
            (
                name = "xml_$(shape)_$n",
                repeat = fast,
                input = node,
                run = AJ.to_xml,
                digest = x -> join(("$(a.name)=$(a.content)" for a in EzXMLattrs(x)), ";")
            ),
            (
                name = "match_$(shape)_$n",
                repeat = fast,
                input = node,
                run = node -> AJ.Weaving.occurrence_matches(pc, node),
                digest = repr
            ),
            (
                name = "select_$(shape)_$n",
                repeat = smoke ? 2 : div(20_000, n) + 5,
                input = Expr(:toplevel, Expr(:call, :work, args...)),
                run = ex -> select_joinpoints(ex, pc),
                digest = repr
            )
        )
    end
    result
end

EzXMLattrs(x) = AJ.Weaving.EzXML.attributes(x)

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
        expected = bytes2hex(sha256(case.digest(case.run(case.input))))
        run_case(case.run, case.input, case.repeat)
        run_case(case.run, case.input, case.repeat)
        times = Float64[]
        bytes = Float64[]
        counts = Float64[]
        for _ = 1:samples
            GC.gc()
            m = @timed run_case(case.run, case.input, case.repeat)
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

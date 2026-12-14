# Time and allocations of selecting a union of K selectors, and of weaving, guarding and
# explaining composites with runtime conditions.
#
#   julia --startup-file=no --project=. benchmark/composite_selection.jl out.csv [--smoke]
#   julia --startup-file=no --project=. benchmark/composite_selection.jl out.csv --first ROUTE SHAPE INPUT K
#
# A case is a route, a shape, an input and a size K. The route `xml` calls
# `select_joinpoints` on the input expression; `context` calls it on one
# `InspectionContext` prepared outside the measured section; `walk` selects occurrence
# numbers with `select_occurrences!` on a walk index built outside it, with a fresh
# query cache per call. The route `weave` weaves the input with one Before advice and
# `call_scope = :complete` (its printed code drops the counters of generated names);
# `guard` selects on an XML index built outside the measured section and plans the
# runtime guards (`guarded_occurrences`), with a fresh query cache per call; `explain`
# calls `explain_selection` on one `InspectionContext` prepared outside it, for
# occurrence 1 of the input `calls` and every occurrence of `empty`. The shape `left`
# is `foldl(|, leaves)` and `balanced` splits the leaves in halves at every level. The
# shape `dynamic` adds `RuntimeIf(:ready)` at every level of `left`, so each union is
# the base of a filtered Pointcut; `dynamic_flat` is `left` of leaves that each carry
# `RuntimeIf(:ready)`. Leaf `i` selects calls to `f<i>`. The input `empty` is
# `begin end`; `calls` calls every third of the leaves' functions, `f1` twice.
#
# Without `--first`, each case warms up twice, runs `GC.gc()` before each sample and
# records the minimum and median time and the median bytes of one call. With `--first`,
# one process measures one case: the first call, which compiles what the case needs, and
# then the minimum of 9 later calls. Compare first calls only between fresh processes.
# Every row keeps the SHA-256 of the result (the selected occurrence numbers, the guarded
# ones, the printed woven code or the printed explanation) so that runs of two revisions
# can be compared.
using AspectWeaver
using SHA

const W = AspectWeaver.Weaving

median(v) = (
    s = sort(v);
    n = length(s);
    isodd(n) ? s[div(n + 1, 2)] : (s[div(n, 2)] + s[div(n, 2)+1]) / 2
)

leaves(k) = [PC(:call_function; pattern = Symbol("f", i)) for i = 1:k]

function shape_pointcut(shape, k)
    pcs = leaves(k)
    shape == "left" && return foldl(|, pcs)
    if shape == "balanced"
        tree(lo, hi) =
            lo == hi ? pcs[lo] : (mid = (lo + hi) >>> 1; tree(lo, mid) | tree(mid + 1, hi))
        return tree(1, k)
    end
    ready = RuntimeIf(:ready)
    shape == "dynamic" &&
        return foldl((a, p) -> (a | p) & ready, pcs[2:end]; init = pcs[1] & ready)
    shape == "dynamic_flat" && return foldl(|, [p & ready for p in pcs])
    error("unknown shape $shape")
end

function input(kind, k)
    kind == "empty" && return Expr(:block)
    kind == "calls" || error("unknown input $kind")
    Expr(:block, :(f1()), (:($(Symbol("f", i))()) for i = 1:3:k)...)
end

function selector(route, shape, kind, k)
    pc = shape_pointcut(shape, k)
    ex = input(kind, k)
    if route == "xml"
        return () -> [o.id for o in select_joinpoints(ex, pc).occurrences]
    elseif route == "context"
        context = prepare_inspection_context(ex)
        return () -> [o.id for o in select_joinpoints(context, pc).occurrences]
    elseif route == "weave"
        aspects = [Aspect(pc, @AdviceBefore(jp -> :(() -> nothing)))]
        # Generated names differ between calls only in their counters.
        return () -> [
            replace(
                sprint(
                    show,
                    weave(ex, aspects; sym_prefix = :bench, call_scope = :complete)
                ),
                r"#\d+" => "#"
            )
        ]
    elseif route == "guard"
        xml = W.structure_index(ex)
        return () -> begin
            queries = Dict{Any, Vector{W.EzXML.Node}}()
            nodes = W.select_occurrences!(xml, pc, queries)
            ids = map(W.occurrence_id, nodes)
            [ids; -1; W.guarded_occurrences(xml, pc, nodes, queries)]
        end
    elseif route == "explain"
        context = prepare_inspection_context(ex)
        occurrence = kind == "calls" ? 1 : nothing
        return () -> [sprint(show, explain_selection(context, pc; occurrence))]
    end
    route == "walk" || error("unknown route $route")
    plan = W.WalkPlan()
    W.plan_pointcut!(plan, pc) || error("not walkable")
    index = W.structure_index(ex; plan)
    () -> map(W.occurrence_id, W.select_occurrences!(index, pc, Dict{Any, Vector{Int}}()))
end

const HEADER = "case,route,shape,input,k,samples,first_s,min_ms,median_ms,bytes,ids_sha256,julia,os"

row(route, shape, kind, k, samples, first, times, bytes, ids) = join(
    (
        "$(route)_$(shape)_$(kind)_$k",
        route,
        shape,
        kind,
        k,
        samples,
        isnothing(first) ? "" : round(first; digits = 4),
        round(minimum(times) * 1e3; digits = 4),
        round(median(times) * 1e3; digits = 4),
        round(median(bytes); digits = 1),
        bytes2hex(sha256(join(ids, ","))),
        VERSION,
        Sys.KERNEL
    ),
    ","
)

function measure(run, samples, expected)
    times = Float64[]
    bytes = Float64[]
    for _ = 1:samples
        GC.gc()
        m = @timed run()
        m.value == expected || error("selection changed between calls")
        push!(times, m.time)
        push!(bytes, m.bytes)
    end
    times, bytes
end

function first_case(out, route, shape, kind, k)
    run = selector(route, shape, kind, k)
    first = @timed run()
    times, bytes = measure(run, 9, first.value)
    line = row(route, shape, kind, k, 9, first.time, times, bytes, first.value)
    println(line)
    write(out, HEADER * "\n" * line * "\n")
end

function main(args)
    out = args[1]
    i = findfirst(==("--first"), args)
    isnothing(i) ||
        return first_case(out, args[i+1], args[i+2], args[i+3], parse(Int, args[i+4]))
    smoke = "--smoke" in args
    samples = smoke ? 2 : 9
    sizes = smoke ? (16,) : (16, 32, 64, 128, 256, 512)
    rows = String[HEADER]
    for route in ("xml", "context", "walk"),
        shape in ("left", "balanced"),
        kind in ("empty", "calls"),
        k in sizes

        run = selector(route, shape, kind, k)
        expected = run()
        run()
        times, bytes = measure(run, samples, expected)
        push!(rows, row(route, shape, kind, k, samples, nothing, times, bytes, expected))
        println(rows[end])
    end
    for route in ("weave", "guard", "explain"),
        shape in ("dynamic", "dynamic_flat"),
        kind in ("empty", "calls"),
        k in (smoke ? (16,) : (16, 32, 64, 128, 256))

        run = selector(route, shape, kind, k)
        expected = run()
        run()
        times, bytes = measure(run, samples, expected)
        push!(rows, row(route, shape, kind, k, samples, nothing, times, bytes, expected))
        println(rows[end])
    end
    write(out, join(rows, "\n") * "\n")
end

main(ARGS)

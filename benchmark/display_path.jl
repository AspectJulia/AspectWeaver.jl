# Display-path benchmark (dependency-free):
# julia --startup-file=no --project=. benchmark/display_path.jl out.csv [--smoke]
# `out.csv.outputs.txt` records each case's output hash, for comparing two roots.
using AspectWeaver
using SHA

chain(depth, leaf = 1) = foldl((ex, _) -> Expr(:call, :identity, ex), 1:depth; init = leaf)

const SOURCE = joinpath(@__DIR__, "..", "src", "weaving", "epath", "select.jl")

# `listepath` returns every display path; inspection builds paths for selected nodes.
function cases(smoke)
    depths = smoke ? (20,) : (100, 200, 400)
    deep = [
        (
            name = "listepath_chain_$d",
            setup = () -> chain(d),
            run = ex -> AspectWeaver.Weaving.listepath(ex)
        ) for d in depths
    ]
    inspect = [
        (
            name = "inspect_$(label)_$d",
            setup = () ->
                prepare_inspection_context(Expr(:toplevel, chain(d, :(sin(1))))),
            run = context ->
                [o.path for o in select_joinpoints(context, pc).occurrences]
        ) for d in depths for (label, pc) in (
            ("deepest", @PointcutCallFunction(:sin)),
            ("all", @PointcutCallFunction(:identity))
        )
    ]
    siblings = [
        (
            name = "inspect_siblings_$d",
            setup = () -> prepare_inspection_context(
                Expr(:toplevel, chain(d, :(pair(target(1), target(2)))))
            ),
            run = context -> [
                o.path for o in
                select_joinpoints(context, @PointcutCallFunction(:target)).occurrences
            ]
        ) for d in depths
    ]
    shallow = [
        (
            name = "listepath_wide_1000",
            setup = () -> Expr(:toplevel, (chain(1, i) for i = 1:1000)...),
            run = ex -> AspectWeaver.Weaving.listepath(ex)
        ),
        (
            name = "listepath_source",
            setup = () -> Meta.parseall(read(SOURCE, String)),
            run = ex -> AspectWeaver.Weaving.listepath(ex)
        ),
        (
            name = "inspect_source_all",
            setup = () ->
                prepare_inspection_context(Meta.parseall(read(SOURCE, String))),
            run = context -> [
                o.path for o in
                select_joinpoints(context, @PointcutCallFunction(nothing)).occurrences
            ]
        )
    ]
    [deep; inspect; siblings; shallow]
end

median(values) = sort(values)[cld(length(values), 2)]

function outcome(f, x)
    try
        bytes2hex(sha256(join(f(x), '\n')))
    catch err
        "error: " * sprint(showerror, err)
    end
end

function run_benchmark(path; smoke = false, samples = smoke ? 2 : 5, warmup = 1)
    open(path, "w") do io
        open(path * ".outputs.txt", "w") do outputs
            println(
                io,
                "case,median_seconds,min_seconds,median_allocs,median_bytes,samples"
            )
            for case in cases(smoke)
                input = case.setup()
                println(outputs, case.name, ' ', outcome(case.run, input))
                for _ = 1:warmup
                    case.run(input)
                end
                times, allocs, bytes = Float64[], Int[], Int[]
                for _ = 1:samples
                    GC.gc()
                    m = @timed case.run(input)
                    push!(times, m.time)
                    push!(allocs, Base.gc_alloc_count(m.gcstats))
                    push!(bytes, m.bytes)
                end
                row = (
                    case.name,
                    median(times),
                    minimum(times),
                    median(allocs),
                    median(bytes),
                    samples
                )
                println(io, join(row, ','))
                flush(io)
                flush(outputs)
                println(join(row, " | "))
            end
        end
    end
end

run_benchmark(
    isempty(ARGS) || startswith(ARGS[1], "--") ? joinpath(@__DIR__, "display_path.csv") :
    ARGS[1];
    smoke = "--smoke" in ARGS
)

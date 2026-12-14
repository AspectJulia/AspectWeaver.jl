# CFlow state cost against nesting depth and the number of distinct conditions,
# comparing the per-Task table (`propagate_tasks=false`) with the scoped value.
# No package resolution, installation, or compile-disabling flags.
#
#   julia --project=. benchmark/runtime_cflow_depth.jl OUTDIR [PROCESSES]
#
# Runs PROCESSES (default 3) fresh worker processes, each writing raw samples, then
# prints per-case medians of the process medians with their range.
using AspectWeaver
using AspectWeaver.Weaving
using Statistics: median

const DEPTHS = (1, 4, 16, 64, 256)
const CONDITIONS = (1, 8, 32)
const SAMPLES = 7

# One operation is `entry(depth, x)`: `depth` nested executions of `entry`, each
# calling `target` once. In `hit`, every condition has `entry` as its entry point,
# so each call checks conditions entered at every level. In `miss`, one condition
# on `entry` is active and the others name `other`, which never runs, so each
# check looks for a condition that is not in the state.
const SOURCE = quote
    const HITS = Ref(0)
    target(x) = x + 1
    other() = nothing
    function entry(n, x)
        x = target(x)
        n > 1 ? entry(n - 1, x) : x
    end
end

function case_module(mode, variant, conditions)
    m = Module(gensym(:cflow_case))
    Core.eval(m, :(using Base))
    target = @PointcutCallFunction(:target)
    count = @AdviceBefore(jp -> :(() -> (HITS[] += 1; nothing)))
    if mode == :plain
        aspects = Aspect[]
    else
        propagate = mode == :scoped
        on(name) = CFlow(@PointcutExecutionFunction(name); propagate_tasks = propagate)
        flows =
            variant == :hit ? [on(:entry) for _ = 1:conditions] :
            [on(:entry); [on(:other) for _ = 1:conditions]]
        aspects = [Aspect(target & flow, count) for flow in flows]
    end
    woven = isempty(aspects) ? SOURCE : weave(SOURCE, aspects; call_scope = :complete)
    Core.eval(m, woven)
    m
end

expected_hits(mode, variant, depth, conditions) =
    mode == :plain ? 0 : variant == :hit ? depth * conditions : depth

@noinline function batch(f, depth, iterations)
    acc = 0
    for i = 1:iterations
        acc += f(depth, i)
    end
    acc
end

timed_batch(f, depth, iterations) = @timed batch(f, depth, iterations)

function cases()
    list = [(:plain, :none, 0)]
    for mode in (:task, :scoped), variant in (:hit, :miss), k in CONDITIONS
        push!(list, (mode, variant, k))
    end
    list
end

function worker(path)
    println(
        "Julia=",
        VERSION,
        " threads=",
        Threads.nthreads(),
        " package=",
        pathof(AspectWeaver)
    )
    open(path, "w") do io
        println(
            io,
            "mode,variant,conditions,depth,sample,iterations,seconds,bytes,allocations"
        )
        for (mode, variant, k) in cases()
            m = case_module(mode, variant, k)
            f = Base.invokelatest(getfield, m, :entry)
            hits = Base.invokelatest(getfield, m, :HITS)
            for depth in DEPTHS
                Base.invokelatest(timed_batch, f, depth, 16)
                hits[] = 0
                Base.invokelatest(batch, f, depth, 1)
                @assert hits[] == expected_hits(mode, variant, depth, k) (
                    mode,
                    variant,
                    k,
                    depth,
                    hits[]
                )
                iterations = 16
                while true
                    t = Base.invokelatest(timed_batch, f, depth, iterations)
                    (t.time >= 0.02 || iterations >= 2^22) && break
                    iterations *= 2
                end
                for sample = 1:SAMPLES
                    GC.gc()
                    t = Base.invokelatest(timed_batch, f, depth, iterations)
                    @assert t.value == sum(i -> i + depth, 1:iterations)
                    println(
                        io,
                        join(
                            (
                                mode,
                                variant,
                                k,
                                depth,
                                sample,
                                iterations,
                                t.time,
                                t.bytes,
                                Base.gc_alloc_count(t.gcstats)
                            ),
                            ','
                        )
                    )
                end
                flush(io)
            end
            println("MEASURED ", mode, " ", variant, " conditions=", k)
        end
    end
end

function read_rows(path)
    lines = readlines(path)
    header = Symbol.(split(first(lines), ','))
    [NamedTuple{Tuple(header)}(Tuple(split(line, ','))) for line in lines[2:end]]
end

function summarize(paths, io = stdout)
    # Process median of per-call ns and bytes for each case, then across processes.
    per = Dict{Any, Vector{Tuple{Float64, Float64}}}()
    for path in paths
        groups = Dict{Any, Vector{Tuple{Float64, Float64}}}()
        for r in read_rows(path)
            key = (
                Symbol(r.mode),
                Symbol(r.variant),
                parse(Int, r.conditions),
                parse(Int, r.depth)
            )
            n = parse(Int, r.iterations)
            push!(
                get!(groups, key, Tuple{Float64, Float64}[]),
                (parse(Float64, r.seconds) * 1e9 / n, parse(Int, r.bytes) / n)
            )
        end
        for (key, values) in groups
            push!(
                get!(per, key, Tuple{Float64, Float64}[]),
                (median(first.(values)), median(last.(values)))
            )
        end
    end
    fmt(x) = x >= 1e5 ? string(round(Int, x)) : string(round(x; digits = 1))
    println(
        io,
        "| mode | variant | conditions | depth | ns/op median [range] | ns per level | B/op median [range] |"
    )
    println(io, "| :--- | :--- | ---: | ---: | ---: | ---: | ---: |")
    for (mode, variant, k) in cases(), depth in DEPTHS
        values = per[(mode, variant, k, depth)]
        ns, bytes = first.(values), last.(values)
        println(
            io,
            "| $mode | $variant | $k | $depth | $(fmt(median(ns))) [$(fmt(minimum(ns)))–$(fmt(maximum(ns)))] | $(fmt(median(ns) / depth)) | $(fmt(median(bytes))) [$(fmt(minimum(bytes)))–$(fmt(maximum(bytes)))] |"
        )
    end
end

function driver(outdir, processes)
    processes >= 1 || error("PROCESSES must be a positive integer, got $processes")
    mkpath(outdir)
    paths = String[]
    for p = 1:processes
        path = joinpath(outdir, "process$p.csv")
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(Base.active_project()) $(@__FILE__) --worker $path`
        run(
            pipeline(
                cmd;
                stdout = joinpath(outdir, "process$p.log"),
                stderr = joinpath(outdir, "process$p.log")
            )
        )
        push!(paths, path)
    end
    open(joinpath(outdir, "summary.md"), "w") do io
        summarize(paths, io)
    end
    summarize(paths)
end

if abspath(PROGRAM_FILE) == @__FILE__
    if first(ARGS) == "--worker"
        worker(ARGS[2])
    else
        driver(ARGS[1], length(ARGS) > 1 ? parse(Int, ARGS[2]) : 3)
    end
end

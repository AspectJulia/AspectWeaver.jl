# Weave cost of pointcuts with runtime conditions:
#   julia --startup-file=no --project=. benchmark/dynamic_guard.jl output.csv \
#       [--weaving-src DIR] [--chain-256]
# `chain_M` and `tree_M` select every site through M overlapping `|` branches, each with
# its own RuntimeIf; `source_*` weaves the `src/weaving` fixture with dynamic pointcuts.
using AspectWeaver

const BEFORE = @AdviceBefore(jp -> :(() -> nothing))
const SAMPLES = 7
const WARMUP = 2
const SITES = 200

# As in weave_source.jl: `include(...)` calls are removed, since the weave expands them.
isinclude(x) = Meta.isexpr(x, :call) && !isempty(x.args) && x.args[1] === :include
function strip_includes(x)
    x isa Expr || return x
    args = Any[]
    for a in x.args
        if isinclude(a)
            x.head in (:toplevel, :block) || push!(args, nothing)
        else
            push!(args, strip_includes(a))
        end
    end
    Expr(x.head, args...)
end
function source_fixture(dir)
    files = String[]
    for (root, _, names) in walkdir(dir), name in names
        endswith(name, ".jl") && push!(files, joinpath(root, name))
    end
    statements = Any[]
    for file in sort!([replace(relpath(f, dir), '\\' => '/') for f in files])
        parsed = Meta.parseall(read(joinpath(dir, file), String); filename = file)
        append!(statements, strip_includes(parsed).args)
    end
    Expr(:toplevel, statements...)
end

union_of(a, b) = UnionPointcut(a, b)
balanced(parts) =
    length(parts) == 1 ? only(parts) :
    union_of(balanced(parts[1:(end÷2)]), balanced(parts[(end÷2+1):end]))

# `chain_M` is left-nested and `tree_M` balanced, so the same conditions are guarded
# at depth M and at depth log2(M).
function chain_case(m; tree = false)
    input = Expr(:toplevel, (:(target($i)) for i = 1:SITES)...)
    target = @PointcutCallFunction(:target)
    parts = [target & RuntimeIf(Symbol(:p, i)) for i = 1:m]
    pc = tree ? balanced(parts) : foldl(union_of, parts)
    (
        name = (tree ? "tree_" : "chain_") * string(m),
        input,
        aspects = [Aspect(pc, BEFORE)],
        stage = false
    )
end

function source_case(dir)
    calls = @PointcutCallFunction(:push!)
    gets = @PointcutCallFunction(:get!)
    defs = @PointcutExecutionFunction(:weaver)
    aspects = [
        Aspect(calls & RuntimeIf(:enabled), BEFORE),
        Aspect((calls & RuntimeArgs(:_, :...)) | (gets & CFlow(defs)), BEFORE),
        Aspect(Except(gets & RuntimeIf(:ready), gets & Tagged(:cold)) | calls, BEFORE)
    ]
    # Emitting guards fails at some real call sites, so this case measures the selection
    # stage, which builds the guards, on the prepared input.
    input = AspectWeaver.Weaving.pre_weave(pwd(), true; copy = true)(source_fixture(dir))
    (name = "source_dynamic_stage", input, aspects, stage = true)
end

median(values) = sort(values)[cld(length(values), 2)]

function run_benchmark(path, dir, args_cases)
    cases = [
        chain_case(16),
        chain_case(64),
        chain_case(256; tree = true),
        args_cases...,
        source_case(dir)
    ]
    open(path, "w") do io
        println(
            io,
            "case,first_seconds,first_bytes,min_seconds,median_seconds,median_allocations,median_bytes,samples,warmup,julia"
        )
        for case in cases
            run() =
                case.stage ? AspectWeaver.Weaving.weaver(case.aspects)(case.input) :
                weave(case.input, case.aspects; call_scope = :complete)
            first = @timed run()
            for _ = 2:WARMUP
                run()
            end
            times = Float64[]
            allocations = Int[]
            bytes = Int[]
            for _ = 1:SAMPLES
                GC.gc()
                measurement = @timed run()
                push!(times, measurement.time)
                push!(allocations, Base.gc_alloc_count(measurement.gcstats))
                push!(bytes, measurement.bytes)
            end
            row = (
                case.name,
                first.time,
                first.bytes,
                minimum(times),
                median(times),
                median(allocations),
                median(bytes),
                SAMPLES,
                WARMUP,
                VERSION
            )
            println(io, join(row, ','))
            flush(io)
            println(join(row, " | "))
        end
    end
end

let args = copy(ARGS), dir = joinpath(@__DIR__, "..", "src", "weaving")
    i = findfirst(==("--weaving-src"), args)
    if !isnothing(i)
        dir = args[i+1]
        deleteat!(args, i:(i+1))
    end
    # `--chain-256` adds the left-nested M=256 case.
    extra = "--chain-256" in args ? [chain_case(256)] : []
    filter!(!=("--chain-256"), args)
    run_benchmark(
        isempty(args) ? joinpath(@__DIR__, "dynamic_guard.csv") : args[1],
        dir,
        extra
    )
end

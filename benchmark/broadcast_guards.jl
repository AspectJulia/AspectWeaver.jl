# Cost of the unexpanded `@.` guard when the selection lies outside every `@.`.
#   julia --startup-file=no --project=. benchmark/broadcast_guards.jl output.csv [--only REGEX]
# Each case varies one of: the `@.` argument size, the number of `@.` macros, the AST
# size outside them and the number of selected calls. The `nodot_*` cases are the same
# ASTs with `begin` in place of `@.`, so the guard has no `@.` to record.
using AspectWeaver

include(joinpath(@__DIR__, "..", "test", "support", "generated_names.jl"))

const STATEMENT = :(x = g(y) + h(z))
const CASES = [
    # name, statements outside @., @. macros, statements per macro, selected calls
    (name = "dotargs_100", outer = 0, macros = 1, inner = 100, selected = 1),
    (name = "dotargs_1000", outer = 0, macros = 1, inner = 1_000, selected = 1),
    (name = "dotargs_10000", outer = 0, macros = 1, inner = 10_000, selected = 1),
    (name = "nodot_100", outer = 0, macros = -1, inner = 100, selected = 1),
    (name = "nodot_1000", outer = 0, macros = -1, inner = 1_000, selected = 1),
    (name = "nodot_10000", outer = 0, macros = -1, inner = 10_000, selected = 1),
    (name = "dotcount_10", outer = 0, macros = 10, inner = 1_000, selected = 1),
    (name = "dotcount_100", outer = 0, macros = 100, inner = 100, selected = 1),
    (name = "dotcount_1000", outer = 0, macros = 1_000, inner = 10, selected = 1),
    (name = "outer_1000", outer = 1_000, macros = 1, inner = 100, selected = 1),
    (name = "outer_10000", outer = 10_000, macros = 1, inner = 100, selected = 1),
    (name = "selected_10", outer = 0, macros = 1, inner = 1_000, selected = 10),
    (name = "selected_100", outer = 0, macros = 1, inner = 1_000, selected = 100),
    (name = "selected_1000", outer = 0, macros = 1, inner = 1_000, selected = 1_000),
    (name = "nodot_selected_1000", outer = 0, macros = -1, inner = 1_000, selected = 1_000)
]

# `macros = -1` puts the statements in one plain block instead of a `@.`.
function fixture(case)
    statements = Any[Expr(:call, :f, i) for i = 1:case.selected]
    append!(statements, (copy(STATEMENT) for _ = 1:case.outer))
    for _ = 1:max(case.macros, 1)
        body = Expr(:block, (copy(STATEMENT) for _ = 1:case.inner)...)
        push!(
            statements,
            case.macros < 0 ? body :
            Expr(:macrocall, Symbol("@."), LineNumberNode(1, :bench), body)
        )
    end
    input = Expr(:toplevel, statements...)
    input, [Aspect(@PointcutCallFunction(:f), @AdviceBefore(jp -> :(() -> nothing)))]
end

node_count(x) = x isa Expr ? 1 + sum(node_count.(x.args); init = 0) : 1
median(values) = sort(values)[cld(length(values), 2)]
# Gensym numbers depend on what ran before; compare outputs with only generated names
# renamed, in first-appearance order (see test/support). `source` names are kept.
output_hash(ex, source) = hash(
    repr(
        GeneratedNames.rename_generated(
            ex,
            GeneratedNames.Renamer(GeneratedNames.source_symbols(source))
        )
    )
)

function run_benchmark(path, only; samples = 7, warmup = 2)
    open(path, "w") do io
        open(path * ".samples.csv", "w") do raw
            println(
                io,
                "case,outer,macros,inner,selected,selected_count,ast_nodes,output_hash,median_seconds,median_allocations,median_bytes,min_seconds,min_bytes,samples,warmup,julia,os"
            )
            println(raw, "case,sample,seconds,allocations,bytes")
            for case in CASES
                isnothing(only) || occursin(only, case.name) || continue
                input, aspects = fixture(case)
                original = deepcopy(input)
                diagnostics = WeaveDiagnostic[]
                hashed = output_hash(weave(input, aspects; diagnostics), input)
                selected = sum(d.selected_count for d in diagnostics; init = 0)
                for _ = 1:warmup
                    output_hash(weave(input, aspects), input) == hashed ||
                        error("$(case.name): output changed between runs")
                end
                times = Float64[]
                allocations = Int[]
                bytes = Int[]
                for sample = 1:samples
                    GC.gc()
                    measurement = @timed weave(input, aspects)
                    output_hash(measurement.value, input) == hashed ||
                        error("$(case.name): output changed between runs")
                    push!(times, measurement.time)
                    push!(allocations, Base.gc_alloc_count(measurement.gcstats))
                    push!(bytes, measurement.bytes)
                    println(
                        raw,
                        join(
                            (case.name, sample, times[end], allocations[end], bytes[end]),
                            ','
                        )
                    )
                end
                input == original || error("$(case.name): input changed")
                println(
                    io,
                    join(
                        (
                            case.name,
                            case.outer,
                            case.macros,
                            case.inner,
                            case.selected,
                            selected,
                            node_count(input),
                            hashed,
                            median(times),
                            median(allocations),
                            median(bytes),
                            minimum(times),
                            minimum(bytes),
                            samples,
                            warmup,
                            VERSION,
                            Sys.KERNEL
                        ),
                        ','
                    )
                )
                flush(io)
                flush(raw)
                println(
                    case.name,
                    " | median seconds=",
                    median(times),
                    " | allocations=",
                    median(allocations),
                    " | bytes=",
                    median(bytes)
                )
            end
        end
    end
end

function main(args)
    only = nothing
    rest = String[]
    i = 1
    while i <= length(args)
        if args[i] == "--only"
            only = Regex(args[i+1])
            i += 2
        else
            push!(rest, args[i])
            i += 1
        end
    end
    run_benchmark(
        isempty(rest) ? joinpath(@__DIR__, "broadcast_guards.csv") : rest[1],
        only
    )
end

main(ARGS)

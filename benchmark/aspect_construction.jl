# Cost of building Aspects and AspectBundles whose advice slots share one
# generator, against the same slots filled by distinct generators.
# Dependency-free:
#   julia --startup-file=no --project=<root> benchmark/aspect_construction.jl output.csv [regex]
# The optional regex keeps only matching case names. `<root>` chooses the package source being measured. Each row is
# `case,sample,seconds,allocs,bytes` for one batch of `REPEAT` constructions;
# compare minimum time and allocations between processes that load different
# package sources.
using AspectWeaver

const AJ = AspectWeaver.Weaving
const REPEAT = 200
const SAMPLES = 9
const BUNDLE_SIZE = 10

"""A generic function in a fresh module with `count` methods."""
function generator_with_methods(count, tag)
    scope = Module(Symbol(:Gen, tag))
    Core.eval(scope, :(gen(jp) = :(nothing)))
    for i = 2:count
        Core.eval(scope, :(gen(jp, ::Val{$i}) = :(nothing)))
    end
    Core.eval(scope, :gen)
end

# Slots in field order; Around is excluded so Before/After combinations validate.
const SLOTS = (:before, :after_returning, :after_throwing, :after)

function advices_for(generators)
    kwargs = (slot => AJ.AdviceNoArg(gen) for (slot, gen) in zip(SLOTS, generators))
    AJ.Advices(; kwargs...)
end

const POINTCUT = @PointcutCallFunction(:never_called)

function cases()
    out = Pair{String, Function}[]
    for methods_count in (1, 20, 200)
        shared = generator_with_methods(methods_count, Symbol(:s, methods_count))
        distinct = [
            generator_with_methods(methods_count, Symbol(:d, methods_count, :_, i)) for
            i = 1:length(SLOTS)
        ]
        for slots in (1, 2, 4)
            for (kind, gens) in
                (("shared", fill(shared, slots)), ("distinct", distinct[1:slots]))
                slots == 1 && kind == "distinct" && continue
                advices = advices_for(gens)
                push!(
                    out,
                    "aspect_$(kind)_s$(slots)_m$(methods_count)" =>
                        () -> Aspect(POINTCUT, advices)
                )
                aspects = NamedTuple{Tuple(Symbol(:a, i) for i = 1:BUNDLE_SIZE)}(
                    Tuple(Aspect(POINTCUT, advices) for _ = 1:BUNDLE_SIZE)
                )
                push!(
                    out,
                    "bundle_$(kind)_s$(slots)_m$(methods_count)" =>
                        () -> AspectBundle(@__MODULE__; aspects)
                )
            end
        end
    end
    out
end

function batch(f)
    local last
    for _ = 1:REPEAT
        last = f()
    end
    last
end

function main(path, only = r"")
    open(path, "w") do io
        println(io, "case,sample,seconds,allocs,bytes")
        for (name, f) in cases()
            occursin(only, name) || continue
            batch(f)
            batch(f)
            for sample = 1:SAMPLES
                GC.gc()
                m = @timed batch(f)
                allocs = Base.gc_alloc_count(m.gcstats)
                println(io, name, ",", sample, ",", m.time, ",", allocs, ",", m.bytes)
            end
        end
    end
end

main(ARGS[1], length(ARGS) > 1 ? Regex(ARGS[2]) : r"")

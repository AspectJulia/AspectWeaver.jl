# Runtime cost of WithArgs Advice at indexed callee calls, such as `functions[i](x)`,
# `arrays[i][j](x)`, `holder.functions[i](x)` and `x |> functions[i]`, with typed
# Before and exit Advice, a typed callback that reads `refs`, and a mixed
# `:mutable` and `:typed` position. Dependency-free:
#   julia --startup-file=no --project=<root> benchmark/indexed_call_refs.jl output.csv [--smoke]
# Each row is `case,sample,seconds,bytes,allocs,hash`. Each sample calls a woven
# function `CALLS` times. `hash` is the SHA-256 of what the Advice observed and the
# result of one recorded call (types included). Run it with the candidate root and
# with a fixed copy of the base root, in alternating fresh processes; compare the
# minimum time, bytes and allocs. The hashes must be equal.
using AspectWeaver
using SHA

module Bench
const EVENTS = Any[]
const ACC = Ref(0)
const RECORD = Ref(false)
end

const CALLS = 100_000

# The callback records only in the recorded call, so samples measure the frame.
record(tag) = :(
    (refs, info) -> begin
        $(Bench).RECORD[] && push!($(Bench).EVENTS, ($(QuoteNode(tag)), refs, info))
        nothing
    end
)
const TYPED = @AdviceBeforeWithArgs :typed (jp -> record(:typed))
const AFTER = @AdviceAfterWithArgs :typed (jp -> record(:after))
const MUTABLE = @AdviceBeforeWithArgs :mutable (jp -> record(:mutable))
# Reads the index values, as Advice that uses its references.
const READS = @AdviceBeforeWithArgs :typed (
    jp -> :(
        (refs, info) -> begin
            $(Bench).ACC[] += refs[end].value
            $(Bench).RECORD[] && push!($(Bench).EVENTS, (:reads, refs, info))
            nothing
        end
    )
)

const SOURCES = (
    functions = :(functions[i](x)),
    arrays = :(arrays[i][j](x)),
    holder = :(holder.functions[i](x)),
    pipe = :(x |> functions[i])
)
const ROOTS =
    (functions = :functions, arrays = :arrays, holder = :holder, pipe = :functions)

const ADVICE = (
    typed = (pc -> [Aspect(pc, TYPED)]),
    after = (pc -> [Aspect(pc, AFTER)]),
    reads = (pc -> [Aspect(pc, READS)]),
    mixed = (pc -> [Aspect(pc, MUTABLE), Aspect(pc, TYPED)])
)

function woven(name, source, aspects)
    loop = Expr(
        :function,
        :($name(functions, arrays, holder, i, j, n)),
        Expr(:block, :(s = 0), Expr(:for, :(x = 1:n), Expr(:block, :(s += $source))), :s)
    )
    weave(loop, aspects; call_scope = :complete)
end

const FUNCTIONS = Function[identity, abs, x->x+1]
const ARRAYS = [FUNCTIONS, Function[x->2x, identity]]
const HOLDER = (functions = FUNCTIONS,)

function cases()
    list = []
    for (site, source) in pairs(SOURCES), (kind, aspects) in pairs(ADVICE)
        pc = AspectWeaver.Weaving.PointcutCallFunction(ROOTS[site])
        name = Symbol(:work_, site, :_, kind)
        Core.eval(Bench, woven(name, source, aspects(pc)))
        push!(list, ("$(site)_$(kind)", name))
    end
    list
end

function observe(f)
    empty!(Bench.EVENTS)
    Bench.RECORD[] = true
    result = try
        f(FUNCTIONS, ARRAYS, HOLDER, 2, 1, 3)
    finally
        Bench.RECORD[] = false
    end
    text = repr((result, Bench.EVENTS)) * "\n" * repr(map(typeof, Bench.EVENTS))
    bytes2hex(sha256(text))
end

function run_benchmark(path, cases; smoke = false)
    samples, warmup = smoke ? (2, 1) : (9, 2)
    calls = smoke ? 100 : CALLS
    open(path, "w") do io
        println(io, "case,sample,seconds,bytes,allocs,hash")
        for (name, f) in cases
            hash = observe(f)
            for _ = 1:warmup
                f(FUNCTIONS, ARRAYS, HOLDER, 2, 1, calls)
            end
            for sample = 1:samples
                GC.gc()
                t = @timed f(FUNCTIONS, ARRAYS, HOLDER, 2, 1, calls)
                allocs = Base.gc_alloc_count(t.gcstats)
                println(io, join((name, sample, t.time, t.bytes, allocs, hash), ','))
            end
        end
    end
end

# Define the woven functions in a top-level statement before running them.
const NAMES = isempty(ARGS) ? [] : cases()
const CASES = [(label, getfield(Bench, name)) for (label, name) in NAMES]
isempty(ARGS) || run_benchmark(ARGS[1], CASES; smoke = "--smoke" in ARGS)

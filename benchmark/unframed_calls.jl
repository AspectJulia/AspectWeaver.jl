# Cost of auditing generated Advice against unframed source calls. Each input is
# one function with `unframed` unselected calls `quiet(x)` of an uncaptured local
# function and `selected` selected calls `target(1)` whose generated closure reads
# a name the audit looks up. Dependency-free:
#   julia --startup-file=no --project=. benchmark/unframed_calls.jl output.csv [--smoke]
# Each row is `case,sample,seconds,bytes,allocs,pairs,outcome,hash`. `pairs` is the
# number of collected unframed reads, `outcome` is `ok` or the exception type and
# `hash` the SHA-256 of the gensym-normalized output `repr` (or exception message)
# and diagnostics. Compare minimum time, bytes and allocs between processes that
# load different package sources; the hashes must be equal.
using AspectWeaver
using SHA

include(joinpath(@__DIR__, "..", "test", "support", "generated_names.jl"))

const W = AspectWeaver.Weaving

# The call sites are generated in the AST; a runtime loop would not add sites.
function program(selected, unframed)
    io = IOBuffer()
    println(io, "function work(x)")
    println(io, "    quiet = y -> y")
    foreach(_ -> println(io, "    quiet(x)"), 1:unframed)
    foreach(_ -> println(io, "    target(1)"), 1:selected)
    println(io, "    x")
    println(io, "end")
    Meta.parseall(String(take!(io)))
end

const SELECT = @PointcutCallFunction(:target)

# `param` reads the function parameter, which no unframed call reads, so every
# selected call looks it up and is accepted. `capture` reads the unframed callee
# and is rejected at the first selected call.
const ADVICE =
    (param = @AdviceBefore(jp -> :(() -> x)), capture = @AdviceBefore(jp -> :(() -> quiet)))


# The measured call: the woven output or the rejection, with the diagnostics.
function run_weave(source, advice)
    diagnostics = WeaveDiagnostic[]
    result = try
        weave(source, [Aspect(SELECT, advice)]; call_scope = :complete, diagnostics)
    catch err
        err isa ArgumentError || rethrow()
        err
    end
    (result, diagnostics)
end

# Only generated names are renamed, in first-appearance order (see test/support): the
# output as a tree, the message and diagnostics as text. `source` names are kept.
function outcome(source, (result, diagnostics))
    names = GeneratedNames.Renamer(GeneratedNames.source_symbols(source))
    failed = result isa Exception
    text =
        failed ? sprint(showerror, result) :
        repr(GeneratedNames.rename_generated(result, names))
    text = GeneratedNames.rename_text(names, text * "\n" * repr(diagnostics))
    (failed ? string(typeof(result)) : "ok", text)
end

pair_count(source) = length(W.call_source_unframed(source, W.call_scope_analysis(source)))

function cases(smoke)
    sizes =
        smoke ? ((1, 1), (10, 10)) :
        ((1, 1), (10, 10), (100, 100), (400, 400), (1600, 100), (100, 1600), (1600, 6400))
    result = Pair{String, Any}[]
    for (kind, advice) in pairs(ADVICE), (n, u) in sizes
        push!(result, "$(kind)_n$(n)_u$(u)" => (program(n, u), advice))
    end
    result
end

function run_benchmark(path; smoke = false)
    samples, warmup = smoke ? (2, 1) : (9, 2)
    open(path, "w") do io
        println(io, "case,sample,seconds,bytes,allocs,pairs,outcome,hash")
        for (name, (source, advice)) in cases(smoke)
            count = pair_count(source)
            reference = outcome(source, run_weave(source, advice))
            for _ = 1:warmup
                outcome(source, run_weave(source, advice)) == reference ||
                    error("unstable output: $name")
            end
            hash = bytes2hex(sha256(reference[2]))
            for sample = 1:samples
                GC.gc()
                t = @timed run_weave(source, advice)
                outcome(source, t.value) == reference || error("unstable output: $name")
                allocs = Base.gc_alloc_count(t.gcstats)
                row = (name, sample, t.time, t.bytes, allocs, count, reference[1], hash)
                println(io, join(row, ','))
            end
        end
    end
end

isempty(ARGS) || run_benchmark(ARGS[1]; smoke = "--smoke" in ARGS)

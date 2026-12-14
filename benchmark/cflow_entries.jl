# Weave cost of control-flow entries when several Aspects use CFlow conditions on a
# fixed set of entries. Dependency-free:
#   julia --startup-file=no --project=. benchmark/cflow_entries.jl output.csv
# `shared_A` gives A Aspects the same CFlow value; `unshared_A` gives each Aspect its
# own CFlow on the same entries. Each row is `case,sample,seconds,bytes`; compare
# minimum time and bytes between processes that load different package sources.
using AspectWeaver

const ENTRY_COUNT = 64
const ASPECT_COUNTS = (1, 8, 64)

# Entry functions call a guarded target; the entries are called once each.
function program()
    io = IOBuffer()
    println(io, "target(x) = x")
    for i = 1:ENTRY_COUNT
        println(io, "entry$i(x) = target(x) + $i")
    end
    for i = 1:ENTRY_COUNT
        println(io, "entry$i($i)")
    end
    Meta.parseall(String(take!(io)))
end

const ENTRIES =
    reduce(|, [Pointcut(:call_function; pattern = Symbol(:entry, i)) for i = 1:ENTRY_COUNT])
const TARGET = @PointcutCallFunction(:target)
const BEFORE = @AdviceBefore(jp -> :(() -> nothing))

function weave_case(source, conditions)
    aspects = [Aspect(TARGET & condition, BEFORE) for condition in conditions]
    () -> weave(source, aspects; call_scope = :complete)
end

function cases()
    source = program()
    shared = CFlow(ENTRIES)
    result = Pair{String, Any}[]
    for count in ASPECT_COUNTS
        push!(result, "shared_$count" => weave_case(source, fill(shared, count)))
        push!(
            result,
            "unshared_$count" => weave_case(source, [CFlow(ENTRIES) for _ = 1:count])
        )
    end
    result
end

function run_benchmark(path; samples = 15, warmup = 2)
    open(path, "w") do io
        println(io, "case,sample,seconds,bytes")
        for (name, f) in cases()
            for _ = 1:warmup
                f()
            end
            for sample = 1:samples
                GC.gc()
                t = @timed f()
                println(io, join((name, sample, t.time, t.bytes), ','))
            end
        end
    end
end

isempty(ARGS) || run_benchmark(ARGS[1])

# Pointcut conditions added one by one with `&`, at once, and read from DSL text.
# Dependency-free:
#   julia --startup-file=no --project=<package copy> benchmark/pointcut_conditions.jl first <case> <K>
#   julia --startup-file=no --project=<package copy> benchmark/pointcut_conditions.jl steady output.csv [largest]
# `first` times one first call of a case in this process; run each in a fresh process.
# `steady` runs each case once to compile, then `samples` times; time and bytes per run.
using AspectWeaver

const W = AspectWeaver.Weaving
const COUNTS = (8, 64, 256, 1024)

condition(i) = isodd(i) ? Tagged(Symbol("t", i)) : NamePrefix("p$i")
conditions(k) = Any[condition(i) for i = 1:k]
condition_text(i) = isodd(i) ? "Tagged(:t$i)" : "NamePrefix(\"p$i\")"
# One `(&)(...)` call with every condition: no nesting, so any count is within the limits.
dsl_text(k) = "(&)(PC(:call_function), " * join((condition_text(i) for i = 1:k), ", ") * ")"
# `a & b & c` nests one level per condition, so it is read only for counts up to 64.
chain_text(k) = join(("PC(:call_function)", (condition_text(i) for i = 1:k)...), " & ")

const CASES = Dict(
    "sequential" =>
        k -> (cs = conditions(k); () -> foldl(&, cs; init = PC(:call_function))),
    "bulk" =>
        k ->
            (cs = conditions(k); () -> FilteredPointcut(PC(:call_function), Tuple(cs))),
    # One `&` on a pointcut that already has k - 1 conditions.
    "single" =>
        k -> (
            pc = FilteredPointcut(PC(:call_function), Tuple(conditions(k - 1)));
            c = condition(k);
            () -> pc & c
        ),
    "dsl_read" => k -> (text = dsl_text(k); () -> parse_pointcut(text)),
    "dsl_chain" => k -> (text = chain_text(k); () -> parse_pointcut(text))
)

function check(pc, k)
    pc isa FilteredPointcut && length(pc.conditions) == k ||
        error("unexpected result for $k conditions")
    pc
end

if first(ARGS) == "first"
    name, k = ARGS[2], parse(Int, ARGS[3])
    run = CASES[name](k)
    seconds = @elapsed check(run(), k)
    println(name, ",", k, ",", seconds)
elseif first(ARGS) == "steady"
    samples = 5
    # Optional largest count, for a copy that cannot compile the largest in time.
    largest = length(ARGS) > 2 ? parse(Int, ARGS[3]) : maximum(COUNTS)
    open(ARGS[2], "w") do io
        println(io, "case,k,seconds,bytes")
        for name in sort!(collect(keys(CASES))), k in COUNTS
            (k > largest || name == "dsl_chain" && k > 64) && continue
            run = CASES[name](k)
            check(run(), k)
            seconds, bytes = Inf, typemax(Int)
            for _ = 1:samples
                stats = @timed check(run(), k)
                seconds = min(seconds, stats.time)
                bytes = min(bytes, stats.bytes)
            end
            println(io, name, ",", k, ",", seconds, ",", bytes)
            flush(io)
        end
    end
else
    error("expected first or steady")
end

# Cost of the whole-program call scope analysis when few calls of a large input
# are selected. Dependency-free:
#   julia --startup-file=no --project=. benchmark/call_scope_cost.jl output.csv
# Each row is `case,sample,seconds,bytes,accepted`; compare minimum time and bytes
# between processes that load different package sources.
using AspectWeaver

const FUNCTION_COUNT = 1500

# Ordinary functions with locals, closures, loops and `let`, followed by a few
# selected calls whose operands are literals or a parameter.
function program(operand)
    io = IOBuffer()
    for i = 1:FUNCTION_COUNT
        println(
            io,
            """
            function work$i(x, y)
                total = 0
                step = () -> total + x
                for k = 1:y
                    total += helper$(i % 7)(k, x)
                end
                let scale = 2
                    total = scale * total + step()
                end
                while total > 100
                    total = div(total, 2)
                end
                total
            end"""
        )
    end
    for i = 1:3
        println(io, "function probe_caller$i(x)\n    probe_target($operand)\nend")
    end
    Meta.parseall(String(take!(io)))
end

# Functions whose selected call sits under `depth` nested `let` scopes after
# `references` reads of either an undeclared global or a local of the function.
function nested_program(depth, references, name; copies = 10)
    io = IOBuffer()
    for i = 1:copies
        println(io, "function nested$i(x)")
        println(io, "    local_state = x")
        foreach(d -> println(io, "    let level$d = $d"), 1:depth)
        println(io, "    keep = (", join(fill(name, references), ", "), ")")
        println(io, "    probe_target(x)")
        foreach(_ -> println(io, "    end"), 1:depth)
        println(io, "end")
    end
    Meta.parseall(String(take!(io)))
end

const SELECT = @PointcutCallFunction(:probe_target)

# Capture-free callbacks use only their own parameters and literals; capturing
# ones read a name that the generated code does not bind.
const ADVICE = (
    free_before = @AdviceBefore(jp -> :(() -> 0)),
    free_withargs = @AdviceBeforeWithArgs(jp -> :((refs, info) -> 0)),
    capture_before = @AdviceBefore(jp -> :(() -> probe_state)),
    capture_withargs = @AdviceBeforeWithArgs(jp -> :((refs, info) -> probe_state))
)

function weave_case(source, advice, call_scope)
    aspects = [Aspect(SELECT, advice)]
    function run()
        try
            weave(source, aspects; call_scope)
            true
        catch err
            err isa ArgumentError || rethrow()
            false
        end
    end
end

function cases()
    literal = program("1, :a")
    parameter = program("x")
    [
        "complete_literal_free_before" =>
            weave_case(literal, ADVICE.free_before, :complete),
        "complete_literal_free_withargs" =>
            weave_case(literal, ADVICE.free_withargs, :complete),
        "fragment_literal_free_withargs" =>
            weave_case(literal, ADVICE.free_withargs, :fragment),
        "complete_literal_capture_before" =>
            weave_case(literal, ADVICE.capture_before, :complete),
        "complete_literal_capture_withargs" =>
            weave_case(literal, ADVICE.capture_withargs, :complete),
        # Fragment input rejects the unbound name.
        "fragment_literal_capture_withargs" =>
            weave_case(literal, ADVICE.capture_withargs, :fragment),
        # A parameter operand needs the scope to decide the callee read time.
        "complete_parameter_free_withargs" =>
            weave_case(parameter, ADVICE.free_withargs, :complete),
        "complete_parameter_capture_withargs" =>
            weave_case(parameter, ADVICE.capture_withargs, :complete),
        (
            "nested_$(kind)_depth$(depth)_refs$(references)" => weave_case(
                nested_program(depth, references, name),
                ADVICE.free_withargs,
                :complete
            ) for (kind, name) in (("global", "global_state"), ("local", "local_state")) for
            depth in (4, 16, 64) for references in (10, 100, 1000)
        )...
    ]
end

function run_benchmark(path; samples = 15, warmup = 2)
    open(path, "w") do io
        println(io, "case,sample,seconds,bytes,accepted")
        for (name, f) in cases()
            for _ = 1:warmup
                f()
            end
            for sample = 1:samples
                GC.gc()
                t = @timed f()
                println(io, join((name, sample, t.time, t.bytes, t.value), ','))
            end
        end
    end
end

isempty(ARGS) || run_benchmark(ARGS[1])

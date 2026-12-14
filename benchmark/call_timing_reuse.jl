# Cost of the call frame timing analysis when many Advice share one selected call.
# Dependency-free:
#   julia --startup-file=no --project=. benchmark/call_timing_reuse.jl output.csv [--dump out.txt] [--count]
# Each row is `case,sample,seconds,bytes,accepted`; compare minimum time and bytes
# between processes that load different package sources. `--dump` writes each
# case's woven code or error text and its log records, for an identity check
# between sources. `--count` appends `case,count,<n>` rows with the number of
# `call_frame_timing` calls per weave, and `case,update_count,<n>` and
# `case,scope_count,<n>` rows with the `update_operator_timing` and
# `call_scope_analysis` calls; it redefines methods, so it runs last.
using AspectWeaver
using Logging

# Functions whose selected call sits in a `let` scope, with operands that need the
# enclosing scope (`x, y`), none (literals) or a keyword.
function program(operand; copies = 20)
    io = IOBuffer()
    for i = 1:copies
        println(io, "function caller$i(x, y)")
        println(io, "    total = x + y")
        println(io, "    let scale = 2")
        println(io, "        total = scale * probe_target($operand)")
        println(io, "    end")
        println(io, "    total")
        println(io, "end")
    end
    Meta.parseall(String(take!(io)))
end

# The callee is a local of each function.
local_program(operand; copies = 20) = Meta.parseall(
    join(
        (
            "function caller$i(x)\n    probe_target = identity\n    probe_target($operand)\nend"
            for i = 1:copies
        ),
        "\n"
    )
)

# Functions with an update of `x` whose operator is a captured or an uncaptured local.
function update_program(captured; copies = 20)
    io = IOBuffer()
    for i = 1:copies
        println(io, "function updater$i(y)")
        println(io, "    var\"+\" = Base.:+")
        captured && println(io, "    peek = () -> var\"+\"")
        println(io, "    x = 10")
        println(io, "    x += y")
        println(io, "    x")
        println(io, "end")
    end
    Meta.parseall(String(take!(io)))
end

const SELECT = @PointcutCallFunction(:probe_target)
const SELECT_UPDATE = @PointcutUpdateAssignment(:x)

# Five Advice kinds on one selected call; Around keeps the call frame open.
five_kinds() =
    @AdviceBefore(jp -> :(() -> 0)) & @AdviceAround(jp -> :(p -> p())) &
    @AdviceAfterReturning(jp -> :(_ -> nothing)) &
    @AdviceAfterThrowing(jp -> :(_ -> nothing)) & @AdviceAfter(jp -> :(() -> nothing))

five_kinds_withargs() =
    @AdviceBeforeWithArgs(jp -> :((refs, info) -> 0)) & @AdviceAround(jp -> :(p -> p())) &
    @AdviceAfterReturningWithArgs(jp -> :((refs, info, _) -> nothing)) &
    @AdviceAfterThrowingWithArgs(jp -> :((refs, info, _) -> nothing)) &
    @AdviceAfterWithArgs(jp -> :((refs, info) -> nothing))

update_kinds() =
    @AdviceBeforeWithArgs(jp -> :((refs, value, op) -> 0)) &
    @AdviceAfterReturningWithArgs(jp -> :((refs, value, op, _) -> nothing)) &
    @AdviceAfterWithArgs(jp -> :((refs, value, op) -> nothing))

function weave_case(source, n, call_scope; strict = true, withargs = false, update = false)
    aspects = [
        update ? Aspect(SELECT_UPDATE, update_kinds()) :
        Aspect(SELECT, withargs ? five_kinds_withargs() : five_kinds()) for _ = 1:n
    ]
    function run()
        try
            weave(source, aspects; call_scope, strict)
        catch err
            err isa ArgumentError || rethrow()
            err
        end
    end
end

function cases()
    parameter = program("x, y")
    literal = program("1, :a")
    keyword = program("x; k = y")
    local_callee = local_program("x")
    small = program("x"; copies = 1)
    captured = update_program(true)
    uncaptured = update_program(false)
    list = Pair{String, Any}[]
    for n in (1, 2, 4, 8)
        push!(list, "complete_parameter_n$n" => weave_case(parameter, n, :complete))
        push!(list, "complete_literal_n$n" => weave_case(literal, n, :complete))
        push!(list, "complete_keyword_n$n" => weave_case(keyword, n, :complete))
        push!(list, "complete_local_n$n" => weave_case(local_callee, n, :complete))
        push!(
            list,
            "complete_withargs_n$n" => weave_case(parameter, n, :complete; withargs = true)
        )
        push!(
            list,
            "relaxed_parameter_n$n" => weave_case(parameter, n, :complete; strict = false)
        )
        # Fragment input rejects a scope-dependent call frame.
        push!(list, "fragment_parameter_n$n" => weave_case(parameter, n, :fragment))
        push!(
            list,
            "relaxed_fragment_n$n" => weave_case(parameter, n, :fragment; strict = false)
        )
        push!(
            list,
            "update_captured_n$n" => weave_case(captured, n, :complete; update = true)
        )
        push!(
            list,
            "update_uncaptured_n$n" => weave_case(uncaptured, n, :complete; update = true)
        )
    end
    push!(list, "small_complete_n1" => weave_case(small, 1, :complete))
    list
end

render(value) = value isa Exception ? "ERROR " * sprint(showerror, value) : string(value)

# Records level, message and keyword values without source file paths.
struct RecordLogger <: AbstractLogger
    io::IO
end
Logging.min_enabled_level(::RecordLogger) = Logging.Debug
Logging.shouldlog(::RecordLogger, args...) = true
Logging.catch_exceptions(::RecordLogger) = false
function Logging.handle_message(logger::RecordLogger, level, message, args...; kwargs...)
    println(
        logger.io,
        "LOG ",
        level,
        " ",
        message,
        " ",
        sort!([string(k, "=", v) for (k, v) in pairs(kwargs)])
    )
end

function dump_cases(path, list)
    open(path, "w") do io
        for (name, f) in list
            println(io, "== ", name)
            value = with_logger(() -> f(), RecordLogger(io))
            println(io, render(value))
        end
    end
end

function count_calls(io, list)
    counter = Ref(0)
    updates = Ref(0)
    scopes = Ref(0)
    @eval AspectWeaver.Weaving function update_operator_timing(
        op::Symbol,
        scope::CallLexicalScope
    )
        $updates[] += 1
        invoke(update_operator_timing, Tuple{Any, Any}, op, scope)
    end
    @eval AspectWeaver.Weaving function call_scope_analysis(st::Expr)
        $scopes[] += 1
        invoke(call_scope_analysis, Tuple{Any}, st)
    end
    @eval AspectWeaver.Weaving function call_frame_timing(
        param::JoinPointParamCallFunction,
        scope,
        declaration::Symbol
    )
        $counter[] += 1
        invoke(call_frame_timing, Tuple{Any, Any, Any}, param, scope, declaration)
    end
    for (name, f) in list
        counter[] = updates[] = scopes[] = 0
        with_logger(() -> Base.invokelatest(f), NullLogger())
        println(io, join((name, "count", counter[]), ','))
        println(io, join((name, "update_count", updates[]), ','))
        println(io, join((name, "scope_count", scopes[]), ','))
    end
end

function run_benchmark(path; samples = 15, warmup = 2, dump = nothing, count = false)
    list = cases()
    open(path, "w") do io
        println(io, "case,sample,seconds,bytes,accepted")
        with_logger(NullLogger()) do
            for (name, f) in list
                for _ = 1:warmup
                    f()
                end
                for sample = 1:samples
                    GC.gc()
                    t = @timed f()
                    accepted = !(t.value isa Exception)
                    println(io, join((name, sample, t.time, t.bytes, accepted), ','))
                end
            end
        end
        isnothing(dump) || dump_cases(dump, list)
        count && count_calls(io, list)
    end
end

if abspath(PROGRAM_FILE) == @__FILE__() && !isempty(ARGS)
    dump_at = findfirst(==("--dump"), ARGS)
    run_benchmark(
        ARGS[1];
        dump = isnothing(dump_at) ? nothing : ARGS[dump_at+1],
        count = "--count" in ARGS
    )
end

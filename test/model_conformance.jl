# Conformance scenarios C01-C40. Each scenario is also asserted, with the same literal
# outcome and trace (and, for C23 and C24, the same final value of the global `g`),
# against the Lean model in formal/lean/AspectWeaver/Conformance.lean.
# They sample the agreement between the model and `weave`; they do not prove it.

conf_weave(ex, aspects; precedence = Pair{Symbol, Symbol}[]) = weave(
    ex,
    aspects;
    call_scope = :complete,
    precedence,
    config = AspConfig(
        preserve_linenumbernodes = true,
        debug_print_generated_syntax_tree = false
    )
)

"""
Run `body` woven with `aspects`: the outcome (`:val` or `:exn`) and the trace. With
`global_name`, also the final value of that global, as `global_value`.
"""
function conf_run(
    body,
    aspects;
    precedence = Pair{Symbol, Symbol}[],
    init = :(nothing),
    global_name = nothing
)
    observe = isnothing(global_name) ? :(copy(events)) : :((copy(events), $global_name))
    result = run_fixture(
        (init = Expr(:block, :(events = Any[]), init), body, observe);
        transform = ex -> conf_weave(ex, aspects; precedence)
    )
    outcome = result.threw ? (:exn, result.exception) : (:val, result.value)
    isnothing(global_name) && return (; outcome, trace = result.observation)
    (; outcome, trace = result.observation[1], global_value = result.observation[2])
end

# Only the ordered elements of the event container belong to the observation.
function conf_matches(actual, expected)
    keys(actual) == keys(expected) &&
        actual.outcome === expected.outcome &&
        Tuple(actual.trace) === Tuple(expected.trace) &&
        (!haskey(expected, :global_value) || actual.global_value === expected.global_value)
end

# Before that records the first argument.
conf_arg() =
    @AdviceBeforeWithArgs(jp -> :((context...) -> push!(events, last(context).args[1])))

conf_before(label) = @AdviceBefore(jp -> :(() -> push!(events, $label)))

# One layer with every Advice kind but AfterThrowing, labeled with `label`.
conf_layer(label) =
    @AdviceBefore(jp -> :(() -> push!(events, $(label * "_before")))) &
    @AdviceAround(jp -> :(p -> begin
        push!(events, $(label * "_enter"))
        r = p()
        push!(events, $(label * "_exit"))
        r
    end)) & @AdviceAfterReturning(jp -> :(x -> push!(events, $(label * "_running")))) &
    @AdviceAfter(jp -> :(() -> push!(events, $(label * "_after"))))

conf_nested(labels) = Any[
    (s for l in labels for s in (l*"_before", l*"_enter"))...,
    "start",
    (s for l in reverse(labels) for s in (l*"_exit", l*"_running", l*"_after"))...
]

conf_exit(;
    returning = :(x -> push!(events, x)),
    throwing = :(err -> push!(events, err)),
    after = :(() -> push!(events, "after"))
) =
    @AdviceAfterReturning(jp -> returning) & @AdviceAfterThrowing(jp -> throwing) &
    @AdviceAfter(jp -> after)

@testset "Model conformance: Pointcut composition" begin
    ea = @PointcutExecutionFunction(:a)
    eb = @PointcutExecutionFunction(:b)
    body = quote
        a(x) = x
        b(x) = x
        c(x) = x
        a(1)
        b(2)
        c(3)
    end
    # C01: union selects what either side selects.
    actual = conf_run(body, [Aspect(ea | eb, conf_arg())])
    @test conf_matches(actual, (outcome = (:val, 3), trace = Any[1, 2]))
    # C02: Within selects only inside the scope.
    inside = quote
        leaf(x) = x
        wrapper(x) = leaf(x)
        leaf(10)
        wrapper(20)
    end
    pc = @PointcutCallFunction(:leaf) & Within(@PointcutExecutionFunction(:wrapper))
    actual = conf_run(inside, [Aspect(pc, conf_arg())])
    @test conf_matches(actual, (outcome = (:val, 20), trace = Any[20]))
    # C03: Except is a set difference.
    actual = conf_run(body, [Aspect(Except(ea | eb, eb), conf_arg())])
    @test conf_matches(actual, (outcome = (:val, 3), trace = Any[1]))
    # C04: one join point selected twice by a composite runs its Advice once.
    once = quote
        a(x) = x
        a(1)
    end
    actual = conf_run(once, [Aspect(ea | ea, conf_arg())])
    @test conf_matches(actual, (outcome = (:val, 1), trace = Any[1]))
end

@testset "Model conformance: precedence" begin
    work = @PointcutExecutionFunction(:work)
    body = quote
        work() = (push!(events, "start"); 41)
        work()
    end
    a = Aspect(work, conf_layer("a"); name = :a)
    b = Aspect(work, conf_layer("b"); name = :b)
    # C05: without constraints the first registration has the highest precedence.
    actual = conf_run(body, [a, b])
    @test conf_matches(actual, (outcome = (:val, 41), trace = conf_nested(["a", "b"])))
    # C06: a constraint overrides registration order.
    actual = conf_run(body, [b, a]; precedence = [:a => :b])
    @test conf_matches(actual, (outcome = (:val, 41), trace = conf_nested(["a", "b"])))
    # C07: a cyclic constraint is rejected.
    @test_throws ArgumentError conf_weave(body, [a, b]; precedence = [:a => :b, :b => :a])
end

@testset "Model conformance: nested Around and proceed" begin
    work = @PointcutExecutionFunction(:work)
    body = quote
        work() = (push!(events, "body"); 4)
        work()
    end
    outer = @AdviceAround(jp -> :(p -> (push!(events, "outer"); p())))
    inner = @AdviceAround(jp -> :(p -> (push!(events, "inner"); p())))
    # C08: an Around that never calls proceed skips the lower layers.
    skip = conf_before("high_before") & @AdviceAround(jp -> :(p -> 12))
    actual = conf_run(body, [Aspect(work, skip), Aspect(work, conf_before("low_before"))])
    @test conf_matches(actual, (outcome = (:val, 12), trace = Any["high_before"]))
    # C09: proceed once runs each layer once.
    actual = conf_run(body, [Aspect(work, outer), Aspect(work, inner)])
    @test conf_matches(actual, (outcome = (:val, 4), trace = Any["outer", "inner", "body"]))
    # C10: proceed twice runs the lower layers, with their callbacks, twice.
    twice = @AdviceAround(jp -> :(p -> (push!(events, "outer"); p() + p())))
    callbacks =
        conf_before("before") &
        @AdviceAfterReturning(jp -> :(x -> push!(events, "running"))) &
        @AdviceAfter(jp -> :(() -> push!(events, "after")))
    actual = conf_run(body, [Aspect(work, twice), Aspect(work, inner & callbacks)])
    @test conf_matches(
        actual,
        (
            outcome = (:val, 8),
            trace = Any[
                "outer",
                "before",
                "inner",
                "body",
                "running",
                "after",
                "before",
                "inner",
                "body",
                "running",
                "after"
            ]
        )
    )
    # C11: the operands of a call are evaluated once, however often proceed runs.
    target = @PointcutCallFunction(:target)
    operand = quote
        target(x) = (push!(events, "body"); x)
        target((push!(events, "operand"); 3))
    end
    double = @AdviceAround(jp -> :(p -> p() + p()))
    actual = conf_run(operand, [Aspect(target, double)])
    @test conf_matches(
        actual,
        (outcome = (:val, 6), trace = Any["operand", "body", "body"])
    )
end

@testset "Model conformance: completion Advice on each exit path" begin
    work = @PointcutExecutionFunction(:work)
    plain = conf_exit()
    # C12: normal exit runs AfterReturning, then After.
    actual = conf_run(quote
        work() = 42
        work()
    end, [Aspect(work, plain)])
    @test conf_matches(actual, (outcome = (:val, 42), trace = Any[42, "after"]))
    # C13: a failure runs AfterThrowing, then After, and keeps the exception.
    actual = conf_run(quote
        work() = throw("E")
        work()
    end, [Aspect(work, plain)])
    @test conf_matches(actual, (outcome = (:exn, "E"), trace = Any["E", "after"]))
    # C14: an explicit return is a normal exit.
    actual = conf_run(quote
        function work()
            return 42
        end
        work()
    end, [Aspect(work, plain)])
    @test conf_matches(actual, (outcome = (:val, 42), trace = Any[42, "after"]))
    # C15: a failing AfterReturning reaches AfterThrowing, then After.
    failing_return = conf_exit(; returning = :(x -> throw("F")))
    actual = conf_run(quote
        work() = 1
        work()
    end, [Aspect(work, failing_return)])
    @test conf_matches(actual, (outcome = (:exn, "F"), trace = Any["F", "after"]))
    # C16: a failing AfterThrowing still runs After; its exception leaves.
    failing_throw = conf_exit(; throwing = :(err -> (push!(events, err); throw("F"))))
    actual = conf_run(quote
        work() = throw("E")
        work()
    end, [Aspect(work, failing_throw)])
    @test conf_matches(actual, (outcome = (:exn, "F"), trace = Any["E", "after"]))
    # C17: a failing After takes precedence.
    failing_after = conf_exit(; after = :(() -> (push!(events, "after"); throw("G"))))
    actual = conf_run(quote
        work() = throw("E")
        work()
    end, [Aspect(work, failing_after)])
    @test conf_matches(actual, (outcome = (:exn, "G"), trace = Any["E", "after"]))
end

@testset "Model conformance: runtime conditions" begin
    target = @PointcutCallFunction(:target)
    calls = quote
        target(x) = x
        target(1)
        target("s")
        target(2)
    end
    # C18: RuntimeArgs is decided on each entry.
    actual = conf_run(calls, [Aspect(target & RuntimeArgs(:Int), conf_arg())])
    @test conf_matches(actual, (outcome = (:val, 2), trace = Any[1, 2]))
    # C19: RuntimeIf calls the predicate with the argument information.
    signs = quote
        target(x) = x
        target(1)
        target(-1)
        target(2)
    end
    actual = conf_run(
        signs,
        [Aspect(target & RuntimeIf(:positive), conf_arg())];
        init = :(positive(info) = info.args[1] > 0)
    )
    @test conf_matches(actual, (outcome = (:val, 2), trace = Any[1, 2]))
    # C20, C21: CFlow includes and CFlowBelow excludes the entry, in recursion.
    f = @PointcutExecutionFunction(:f)
    recursive = quote
        f(n) = n > 0 ? f(n-1) : nothing
        f(2)
    end
    actual = conf_run(recursive, [Aspect(f & CFlow(f), conf_arg())])
    @test conf_matches(actual, (outcome = (:val, nothing), trace = [2, 1, 0]))
    @test !conf_matches(actual, (outcome = (:val, nothing), trace = Any[2, true, false]))
    actual = conf_run(recursive, [Aspect(f & CFlowBelow(f), conf_arg())])
    @test conf_matches(actual, (outcome = (:val, nothing), trace = Any[1, 0]))
    # C22: an outer Around proceeds with the original arguments, then with (5,); the
    # inner RuntimeIf is decided again on the replaced arguments. A guard fixed at the
    # first proceed would give ["arg", -5, 5]; one fixed at the last,
    # ["arg", "before", -5, "before", 5].
    replaced = quote
        target(x) = (push!(events, x); x)
        target((push!(events, "arg"); -5))
    end
    outer = @AdviceAround(jp -> :(p -> (p(); p((5,), NamedTuple()))))
    actual = conf_run(
        replaced,
        [
            Aspect(target, outer),
            Aspect(target & RuntimeIf(:positive), conf_before("before"))
        ];
        init = :(positive(info) = info.args[1] > 0)
    )
    @test conf_matches(actual, (outcome = (:val, 5), trace = Any["arg", -5, "before", 5]))
end

@testset "Model conformance: final globals" begin
    work = @PointcutExecutionFunction(:work)
    before = [Aspect(work, conf_before("before"))]
    returning = quote
        work() = (global g = 7; 42)
        g = 0
        work()
    end
    throwing = quote
        work() = (global g = 7; throw("E"))
        g = 0
        work()
    end
    # C23: a global written before a normal exit keeps its value.
    normal = conf_run(returning, before; global_name = :g)
    @test conf_matches(
        normal,
        (outcome = (:val, 42), trace = Any["before"], global_value = 7)
    )
    # C24: a global written before an exception keeps its value.
    failed = conf_run(throwing, before; global_name = :g)
    @test conf_matches(
        failed,
        (outcome = (:exn, "E"), trace = Any["before"], global_value = 7)
    )
    # Without the write, outcome and trace still agree, and only the global
    # comparison rejects the run.
    unwritten_returning = quote
        work() = 42
        g = 0
        work()
    end
    unwritten_throwing = quote
        work() = throw("E")
        g = 0
        work()
    end
    for (body, expected) in ((unwritten_returning, normal), (unwritten_throwing, failed))
        unwritten = conf_run(body, before; global_name = :g)
        @test unwritten.outcome === expected.outcome &&
              Tuple(unwritten.trace) === Tuple(expected.trace)
        @test unwritten.global_value === 0
        @test !conf_matches(unwritten, expected)
    end
end

@testset "Model conformance: scalars and exceptions" begin
    # C25: numeric promotion, numeric equality and unsupported negation.
    sub = conf_run(:(true - true), Aspect[])
    eq = conf_run(:(true == 1), Aspect[])
    neg = conf_run(:(!1), Aspect[])
    @test sub.outcome === (:val, 0) && isempty(sub.trace)
    @test eq.outcome === (:val, true) && isempty(eq.trace)
    @test first(neg.outcome) === :exn &&
          last(neg.outcome) isa MethodError &&
          isempty(neg.trace)

    # C26: signed 64-bit addition and subtraction cross each endpoint.
    lo, hi = typemin(Int64), typemax(Int64)
    for (expr, expected) in ((:($hi + 1), lo), (:($lo - 1), hi))
        got = conf_run(expr, Aspect[])
        @test got.outcome === (:val, expected) && isempty(got.trace)
    end

    # C27: the thrown object survives monitoring, catch and rethrow.
    for (body, kind) in ((:(
        if 1
            ;2;
        else
            ;3;
        end
    ), TypeError), (:(throw("TypeError")), String))
        result = conf_run(
            quote
                work() = $body
                try
                    work()
                catch err
                    push!(events, err)
                    rethrow()
                end
            end,
            [Aspect(@PointcutExecutionFunction(:work), conf_exit())]
        )
        err = last(result.outcome)
        @test first(result.outcome) === :exn && err isa kind
        @test length(result.trace) == 3 && result.trace[1] === result.trace[3] === err
        @test result.trace[2] === "after"
        kind === String && @test err == "TypeError"
    end

    # C28: Int guards exclude Bool even when true == 1.
    target = @PointcutCallFunction(:target)
    runtime = conf_run(quote
        target(x) = x
        target(true)
        target(1)
    end, [Aspect(target & RuntimeArgs(:Int), conf_arg())])
    @test runtime.outcome === (:val, 1) && only(runtime.trace) === 1
end

@testset "Model conformance: named calls and source operators" begin
    target = @PointcutCallFunction(:target)
    skip = @AdviceAround(jp -> :(p -> (push!(events, "around"); 42)))
    go = @AdviceAround(jp -> :(p -> (push!(events, "around"); p())))
    call = :(target((push!(events, "arg"); 1)))

    # C29: an unresolved name prevents Around entry, even for replacing Around.
    missing = conf_run(call, [Aspect(target, skip)])
    late = AspectWeaver.Weaving.call_timing_profile() === :late_uncaptured
    @test first(missing.outcome) === :exn && last(missing.outcome) isa UndefVarError
    @test Tuple(missing.trace) === (late ? ("arg",) : ())
    captured = conf_run(quote
        function probe()
            local target
            getter = () -> target
            $call
        end
        probe()
    end, [Aspect(target, skip)])
    @test first(captured.outcome) === :exn && last(captured.outcome) isa UndefVarError
    @test isempty(captured.trace)

    # C30: binding succeeds before dispatch on the wrong arity.
    for (advice, proceeding) in ((skip, false), (go, true))
        got = conf_run(quote
            target() = 0
            $call
        end, [Aspect(target, advice)])
        @test Tuple(got.trace) === ("arg", "around")
        if proceeding
            @test first(got.outcome) === :exn && last(got.outcome) isa MethodError
        else
            @test got.outcome === (:val, 42)
        end
    end

    # C31: generated guards and repeated proceed add no source calls.
    calls = PC(:call_function)
    plus = @PointcutCallFunction(:+)
    name = @AdviceBefore(jp -> :(() -> push!(events, $(string(jp.name)))))
    twice = @AdviceAround(jp -> :(p -> (push!(events, "around"); p() + p())))
    guarded = calls & CFlow(plus) & RuntimeArgs(:Int, :Int)
    actual = conf_run(:(1+2), [Aspect(calls, name), Aspect(guarded, twice)])
    @test conf_matches(actual, (outcome = (:val, 6), trace = ["+", "around"]))

    # C32: the source spelling and operand order of > are observable.
    ordered = conf_run(
        :(left() > right()),
        [Aspect(PC(:call_function; pattern = :>), name)];
        init = quote
            left() = (push!(events, "left"); 3)
            right() = (push!(events, "right"); 2)
        end
    )
    @test ordered.outcome === (:val, true) &&
          Tuple(ordered.trace) === (">", "left", "right")
end

@testset "Model conformance: caller locals" begin
    function caller(framed; second = 20, last = :(nothing))
        callback = if framed
            @AdviceBeforeWithArgs(
                jp -> :((ctx...) -> (push!(events, "before"); global seed = 7; $last))
            )
        else
            @AdviceBefore(jp -> :(() -> (push!(events, "before"); global seed = 7; $last)))
        end
        conf_run(
            quote
                target(a, b, c) = (push!(events, "target"); a)
                function probe()
                    local x = 1
                    global readx = () -> x
                    target(
                        (push!(events, "arg"); x = seed),
                        (push!(events, "second"); $second),
                        (push!(events, "third"); 30)
                    )
                end
                probe()
            end,
            [Aspect(@PointcutCallFunction(:target), callback)];
            init = :(seed = 2),
            global_name = :(readx())
        )
    end
    # C33: unframed Before changes the global read by the first operand.
    actual = caller(false)
    @test conf_matches(
        actual,
        (
            outcome = (:val, 7),
            trace = ["before", "arg", "second", "third", "target"],
            global_value = 7
        )
    )
    # C34: framed operands finish before Before and retain the local write.
    actual = caller(true)
    @test conf_matches(
        actual,
        (
            outcome = (:val, 2),
            trace = ["arg", "second", "third", "before", "target"],
            global_value = 2
        )
    )
    # C35: a throwing operand retains the write and skips the suffix.
    actual = caller(true; second = :(throw("stop")))
    @test conf_matches(
        actual,
        (outcome = (:exn, "stop"), trace = ["arg", "second"], global_value = 2)
    )
    # C36: abrupt unframed Before skips the operands and preserves the initial local.
    actual = caller(false; last = :(throw("stop")))
    @test conf_matches(
        actual,
        (outcome = (:exn, "stop"), trace = ["before"], global_value = 1)
    )
    @test !conf_matches(
        actual,
        (outcome = (:exn, "stop"), trace = ["before"], global_value = true)
    )
end

@testset "Model conformance: unary and variadic source operators" begin
    around = @AdviceAround(jp -> :(p -> (push!(events, "around"); p())))
    exits = conf_exit(
        returning = :(x -> (push!(events, "returning"); push!(events, x))),
        throwing = :(e -> (push!(events, "throwing"); push!(events, typeof(e))))
    )
    # C37: unary Bool promotion and signed wraparound.
    unary = (
        (:-, (3,), -3),
        (:+, (3,), 3),
        (:-, (typemin(Int),), typemin(Int)),
        (:+, (true,), 1),
        (:-, (true,), -1),
        (:+, (false,), 0),
        (:-, (false,), 0)
    )
    # C38: the intermediate additions do not create source calls.
    sums = (
        (:+, (1, 2, 3), 6),
        (:+, (true, false, true, true), 3),
        (:+, (typemax(Int), true, 1), typemin(Int) + 1),
        (:+, (0, 1, 2, 3, 4, 5), 15)
    )
    # C39: all operands run before a dispatch failure.
    invalid = (
        (:+, (), MethodError),
        (:-, (), MethodError),
        (:-, (7, 2, 1), MethodError),
        (:+, ("x",), MethodError),
        (:-, (nothing,), MethodError),
        (:+, (1, "x", true, 4), MethodError),
        (:+, (1, 2, "x", 4), MethodError)
    )
    for (op, xs, expected) in (unary..., sums..., invalid...)
        operands = [:(
            begin
                push!(events, $i)
                $x
            end
        ) for (i, x) in enumerate(xs)]
        got = conf_run(
            Expr(:call, op, operands...),
            [Aspect(PC(:call_function; pattern = op), around & exits)]
        )
        failed = expected === MethodError
        tag, value = got.outcome
        outcome = (tag, tag === :exn ? typeof(value) : value)
        trace = Any[
            eachindex(xs)...,
            "around",
            failed ? "throwing" : "returning",
            expected,
            "after"
        ]
        @test conf_matches(
            (; outcome, got.trace),
            (outcome = (failed ? :exn : :val, expected), trace = trace)
        )
    end
end

@testset "Model conformance: lookup at each source site" begin
    # C40: two calls to the same name in one program, each with its own handler.
    around = @AdviceAround(jp -> :(p -> (push!(events, "around"); p())))
    actual = conf_run(
        quote
            function global_probe()
                target((push!(events, "global_arg"); 1))
            end
            function captured_probe()
                local target
                getter = () -> target
                target((push!(events, "local_arg"); 1))
            end
            try
                global_probe()
            catch err
                push!(events, typeof(err))
            end
            try
                captured_probe()
            catch err
                push!(events, typeof(err))
            end
            nothing
        end,
        [Aspect(@PointcutCallFunction(:target), around)]
    )
    late = AspectWeaver.Weaving.call_timing_profile() === :late_uncaptured
    trace =
        late ? ("global_arg", UndefVarError, UndefVarError) : (UndefVarError, UndefVarError)
    @test conf_matches(actual, (outcome = (:val, nothing), trace = trace))

    # c40_unframed: lookup and a throwing argument compete to fail first.
    failing = quote
        function global_probe()
            target((push!(events, "global_arg"); throw("stop")))
        end
        function captured_probe()
            local target
            getter = () -> target
            target((push!(events, "local_arg"); throw("stop")))
        end
        for probe in (global_probe, captured_probe)
            try
                probe()
            catch err
                push!(events, err isa UndefVarError ? typeof(err) : err)
            end
        end
        nothing
    end
    @test AspectWeaver.Weaving.call_timing_profile() in (:early, :late_uncaptured)
    plain = late ? ("global_arg", "stop", UndefVarError) : (UndefVarError, UndefVarError)
    before =
        late ? ("before", "global_arg", "stop", "before", UndefVarError) :
        ("before", UndefVarError, "before", UndefVarError)
    native =
        run_fixture((init = :(events = Any[]), body = failing, observe = :(Tuple(events))))
    @test !native.threw && isnothing(native.value) && native.observation == plain
    for (advice, expected) in ((around, plain), (conf_before("before"), before))
        result = conf_run(failing, [Aspect(@PointcutCallFunction(:target), advice)])
        @test conf_matches(result, (outcome = (:val, nothing), trace = expected))
    end
end

include(joinpath(@__DIR__, "..", "formal", "translation-validation", "checks.jl"))

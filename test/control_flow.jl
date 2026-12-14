@testset "Execution completion paths" begin
    bodies = [
        :(42),
        :(return 42),
        :(if true
            return 42
        end;
        0),
        :(for i = 1:3
            i == 2 && return 42
        end;
        0),
        :(
            try
                ;return 42;
            finally
                ;push!(events, :finally);
            end
        ),
        :(return nothing),
        quote
            inner() = (return 10)
            lambda = () -> (return 11)
            values = map([1]) do x
                return 12
            end
            inner() + lambda() + only(values) + 9
        end,
        :(
            try
                ;error("caught");
            catch
                ;return 42;
            end
        )
    ]
    afterrunning = @AdviceAfterReturning(jp -> :(value -> push!(events, (:running, value))))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    for body in bodies
        definition = Expr(:function, Expr(:call, :work), Expr(:block, body))
        fixture = (
            init = :(events=Any[]),
            body = Expr(:block, definition, :(work())),
            observe = :(copy(events))
        )
        original = run_fixture(fixture)
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutExecutionFunction(:work), afterrunning & after)]
            )
        )
        @test original.exception === nothing
        @test result.exception === nothing
        @test result.value === original.value
        @test result.observation ==
              [original.observation; [(:running, original.value), :after]]
    end
end

@testset "Return conversion before exit advice" begin
    for definition in (
        :(work(x)::Float64 = x),
        :(function work(x::T)::Float64 where T
            ;return x;
        end),
        :(function work(x)::Float64
            ;try
                return x
            finally
                push!(events, :finally)
            end;
        end),
        :(function work(x)::(push!(events, :type); Float64)
            ;push!(events, :body);
            x;
        end)
    )
        for value in (3, "bad")
            fixture = (
                init = :(events=Any[]),
                body = Expr(:block, definition, Expr(:call, :work, value)),
                observe = :(copy(events))
            )
            original = run_fixture(fixture)
            running =
                @AdviceAfterReturning(jp -> :(x -> push!(events, (:running, x, typeof(x)))))
            throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, :throwing)))
            after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
            result = run_fixture(
                fixture;
                transform = ex -> public_weave(
                    ex,
                    [Aspect(@PointcutExecutionFunction(:work), running & throwing & after)]
                )
            )
            @test result.exception_type === original.exception_type
            @test result.value === original.value
            tail =
                value isa Number ? [(:running, 3.0, Float64), :after] : [:throwing, :after]
            @test result.observation == [original.observation; tail]
        end
    end
end

@testset "Exception identity, origin and argument coverage" begin
    init = quote
        events = Any[]
        problem = ArgumentError("target failure")
        captured = Any[]
        function origin()
            push!(events, :origin)
            throw(problem)
        end
        target(x) = (push!(events, :target); x)
    end
    for withargs in (false, true)
        throwing =
            withargs ?
            @AdviceAfterThrowingWithArgs(
                :mutable,
                jp -> :((e, refs, info) -> begin
                    push!(events, :throwing)
                    push!(captured, (e, refs, info))
                end)
            ) :
            @AdviceAfterThrowing(jp -> :(e -> begin
                push!(events, :throwing)
                push!(captured, (e, nothing, nothing))
            end))
        after =
            withargs ?
            @AdviceAfterWithArgs(:mutable, jp -> :((refs, info) -> push!(events, :after))) :
            @AdviceAfter(jp -> :(() -> push!(events, :after)))
        running = @AdviceAfterReturning(jp -> :(value -> push!(events, :running)))
        fixture =
            (; init, body = Expr(:block, :(target(origin()))), observe = :(copy(events)))
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:target), throwing & after & running)];
                call_scope = withargs ? :complete : :fragment
            )
        )
        @test result.observation == [:origin, :throwing, :after]
        @test result.exception === Core.eval(result.scope, :problem)
        @test Core.eval(result.scope, :(only(captured)[1])) === result.exception
        @test Core.eval(result.scope, :(only(captured)[2:3])) === (nothing, nothing)
        @test any(frame -> frame.func == :origin, stacktrace(result.trace))
    end
    fixture = (; init, body = quote
        function work()
            origin()
        end
        work()
    end, observe = :(copy(events)))
    running = @AdviceAfterReturning(jp -> :(value -> push!(events, :running)))
    throwing =
        @AdviceAfterThrowing(jp -> :(e -> (push!(captured, e); push!(events, :throwing))))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    result = run_fixture(
        fixture;
        transform = ex -> public_weave(
            ex,
            [Aspect(@PointcutExecutionFunction(:work), running & throwing & after)]
        )
    )
    @test result.observation == [:origin, :throwing, :after]
    @test result.exception === Core.eval(result.scope, :problem)
    @test Core.eval(result.scope, :(only(captured))) === result.exception
    @test any(frame -> frame.func == :origin, stacktrace(result.trace))
end

@testset "Advice failure priority" begin
    for fail in
        (:none, :before, :around, :target, :running, :throwing, :after, :throwing_and_after)
        fixture = (
            init = quote
                events = Symbol[]
                problem = Dict(
                    k => ErrorException(string(k)) for
                    k in (:before, :around, :target, :running, :throwing, :after)
                )
                failat = $(QuoteNode(fail))
                step(k) = begin
                    push!(events, k)
                    if failat == k ||
                       (failat in (:throwing, :throwing_and_after) && k == :target) ||
                       (failat == :throwing_and_after && k in (:throwing, :after))
                        throw(problem[k])
                    end
                end
            end,
            body = quote
                function work()
                    step(:target)
                    42
                end
                work()
            end,
            observe = :(copy(events))
        )
        before = @AdviceBefore(jp -> :(() -> step(:before)))
        around = @AdviceRewrite((jp, ex) -> :(
            begin
                step(:around)
                $ex
            end
        ))
        running = @AdviceAfterReturning(jp -> :(x -> step(:running)))
        throwing = @AdviceAfterThrowing(jp -> :(e -> step(:throwing)))
        after = @AdviceAfter(jp -> :(() -> step(:after)))
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutExecutionFunction(:work),
                        before & around & running & throwing & after
                    )
                ]
            )
        )
        expected =
            fail == :before ? [:before, :throwing, :after] :
            fail == :around ? [:before, :around, :throwing, :after] :
            fail in (:target, :throwing, :throwing_and_after) ?
            [:before, :around, :target, :throwing, :after] :
            fail == :running ? [:before, :around, :target, :running, :throwing, :after] :
            [:before, :around, :target, :running, :after]
        @test result.observation == expected
        if fail == :none
            @test result.exception === nothing
            @test result.value == 42
        else
            key = fail == :throwing_and_after ? :after : fail
            @test result.exception ===
                  Core.eval(result.scope, :(problem[$(QuoteNode(key))]))
        end
    end
end

@testset "WithArgs completion info" begin
    for should_fail in (false, true)
        fixture = (
            init = quote
                events = Any[]
                problem = ErrorException("target")
                target(x; y = 1) = $(should_fail) ? throw(problem) : x+y
            end,
            body = Expr(:block, :(target(2; y = 3))),
            observe = :(copy(events))
        )
        running = @AdviceAfterReturningWithArgs(
            :mutable,
            jp -> :(
                (value, refs, info) ->
                    push!(events, (:running, value, info.args, info.kargs))
            )
        )
        throwing = @AdviceAfterThrowingWithArgs(
            :mutable,
            jp ->
                :((e, refs, info) -> push!(events, (:throwing, info.args, info.kargs)))
        )
        after = @AdviceAfterWithArgs(
            :mutable,
            jp -> :((refs, info) -> push!(events, (:after, info.args, info.kargs)))
        )
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:target), running & throwing & after)];
                call_scope = :complete
            )
        )
        expected =
            should_fail ? (:throwing, [2], Dict(:y=>3)) : (:running, 5, [2], Dict(:y=>3))
        @test result.observation == [expected, (:after, [2], Dict(:y=>3))]
        @test result.exception ===
              (should_fail ? Core.eval(result.scope, :problem) : nothing)
    end
end

@testset "Returns from AST advice are normal execution exits" begin
    returning = @AdviceAfterReturning(
        jp -> :(value -> push!(events, (:returned, value, typeof(value))))
    )
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, (:throwing, typeof(e)))))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    rewrites = [
        (ex, v) -> :(return $v),
        (ex, v) -> :(
            begin
                push!(events, :pre)
                x > 0 && return $v
                $ex
            end
        ),
        (ex, v) -> :(
            begin
                push!(events, (:lambda, (() -> return $v)()))
                $ex
            end
        ),
        (ex, v) -> :(
            try
                return $v
            finally
                push!(events, :finally)
            end
        )
    ]
    appended = (v -> :(
        begin
            push!(events, :added)
            x > 0 && return $v
        end
    ))
    cases = [
        [(:rewrite, f) for f in rewrites]
        [(:front, appended), (:back, appended)]
    ]
    for (kind, make) in cases,
        v in (2, 2.5, nothing),
        rettype in (nothing, :Float64, :Int),
        body in (:(1), :(return 1)),
        x in (1, -1)

        advice =
            kind === :rewrite ? @AdviceRewrite((jp, ex) -> make(ex, v)) :
            kind === :front ? @AdviceAppendFront(jp -> make(v)) :
            @AdviceAppendBack(jp -> make(v))
        original = :(original(x))
        # A `return` in the original body also skips the code added after it.
        native_body =
            kind === :rewrite ? make(original, v) :
            kind === :front ? Expr(:block, make(v), original) : Expr(:block, body, make(v))
        signature(name) =
            isnothing(rettype) ? :($name(x)) : Expr(:(::), :($name(x)), rettype)
        init = quote
            events = Any[]
            original(x) = $body
        end
        native = run_fixture((;
            init,
            body = Expr(
                :block,
                Expr(:function, signature(:work), Expr(:block, native_body)),
                :(work($x))
            ),
            observe = :(copy(events))
        ))
        fixture = (;
            init,
            body = Expr(
                :block,
                Expr(:function, signature(:work), Expr(:block, body)),
                :(work($x))
            ),
            observe = :(copy(events))
        )
        woven = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutExecutionFunction(:work),
                        advice & returning & throwing & after
                    )
                ]
            )
        )
        tail =
            isnothing(native.exception) ?
            [(:returned, native.value, typeof(native.value)), :after] :
            [(:throwing, native.exception_type), :after]
        @test woven.exception_type === native.exception_type
        @test woven.value === native.value
        @test woven.observation == [native.observation; tail]
    end
end

@testset "Returns from AST advice in nested execution layers" begin
    init = quote
        events = Any[]
        struct Wrapped
            v::Any
        end
        Base.convert(::Type{Wrapped}, v::Int) = (push!(events, :convert); Wrapped(v))
    end
    exits(name) =
        @AdviceAfterReturning(
            jp -> :(value -> push!(events, ($(QuoteNode(name)), value)))
        ) & @AdviceAfter(jp -> :(() -> push!(events, $(QuoteNode(Symbol(name, :_after))))))
    passing = @AdviceRewrite((jp, ex) -> :(
        begin
            push!(events, :outer_pre)
            r = $ex
            push!(events, (:outer_post, r))
            r
        end
    ))
    weave_work(definition, outer, inner) = run_fixture(
        (; init, body = Expr(:block, definition, :(work())), observe = :(copy(events)));
        transform = ex -> public_weave(
            ex,
            [
                Aspect(@PointcutExecutionFunction(:work), outer & exits(:outer)),
                Aspect(@PointcutExecutionFunction(:work), inner & exits(:inner))
            ]
        )
    )

    result =
        weave_work(:(work()::Float64 = 1), passing, @AdviceAppendFront(jp -> :(return 3)))
    @test result.exception === nothing
    @test result.value === 3.0
    @test result.observation == [
        :outer_pre,
        (:inner, 3.0),
        :inner_after,
        (:outer_post, 3.0),
        (:outer, 3.0),
        :outer_after
    ]

    result = weave_work(
        :(work()::Float64 = 1),
        @AdviceAppendFront(jp -> :(return 7)),
        @AdviceAppendFront(jp -> :(return 3))
    )
    @test result.exception === nothing
    @test result.value === 7.0
    @test result.observation == [(:outer, 7.0), :outer_after]

    # The value an advice returns is converted once, as a native return is.
    native = run_fixture((;
        init,
        body = :(
            begin
                work()::Wrapped = return 2
                work()
            end
        ),
        observe = :(copy(events))
    ))
    @test native.observation == [:convert]
    for (outer, inner) in (
        (passing, @AdviceRewrite((jp, ex) -> :(return 2))),
        (@AdviceRewrite((jp, ex) -> :(return 2)), passing)
    )
        result = weave_work(:(work()::Wrapped = 1), outer, inner)
        @test result.exception === nothing
        @test result.value isa Core.eval(result.scope, :Wrapped)
        @test count(==(:convert), result.observation) == 1
    end

    result = weave_work(
        :(work()::Int = 1),
        @AdviceAppendBack(jp -> :(return 2.5)),
        @AdviceRewrite((jp, ex) -> :(return nothing))
    )
    @test result.exception isa MethodError
    @test result.observation == [:inner_after, :outer_after]
end

@testset "AppendBack observes returns in quoted function interpolations" begin
    interpolation = Expr(:$, Expr(:return, 7))
    quoted_lambda = Expr(:quote, Expr(:->, Expr(:tuple), interpolation))
    quoted_function = Expr(:quote, Expr(:function, :(inner()), interpolation))
    nested = Expr(:quote, Expr(:quote, Expr(:$, Expr(:$, Expr(:return, 7)))))
    bodies = (
        (quoted_lambda, true),
        (quoted_function, true),
        (nested, true),
        (Expr(:quote, Expr(:->, Expr(:tuple), Expr(:return, 7))), false),
        (Expr(:quote, Expr(:quote, interpolation)), false),
        (QuoteNode(Expr(:return, 7)), false),
        (:(f = () -> return 7; f()), false),
        (:(f() = return 7; f()), false)
    )
    for (body, returns) in bodies
        @test AspectWeaver.Weaving.ast_returns(body) == returns
        fixture = (
            init = :(events = Symbol[]),
            body = Expr(:block, Expr(:function, :(work()), body), :(work())),
            observe = :(copy(events))
        )
        original = run_fixture(fixture)
        woven = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutExecutionFunction(:work),
                        @AdviceAppendBack(jp -> :(push!(events, :back); 99))
                    )
                ]
            )
        )
        @test original.exception === nothing
        @test woven.exception === nothing
        @test woven.value == (returns ? 7 : 99)
        @test woven.observation == (returns ? Symbol[] : [:back])
        @test woven.input_unchanged
    end
end

@testset "AppendBack after a return in the original execution body" begin
    returning = @AdviceAfterReturning(
        jp -> :(value -> push!(events, (:returned, value, typeof(value))))
    )
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, (:throwing, typeof(e)))))
    exits = returning & throwing & @AdviceAfter(jp -> :(() -> push!(events, :after)))
    bodies = [
        :(return 1),
        :(
            begin
                x > 0 && return 1
                3
            end
        ),
        :(
            if x > 0
                return 1
            else
                4
            end
        ),
        :(
            try
                x > 0 && return 1
                5
            finally
                push!(events, :finally)
            end
        ),
        :(1),
        :(
            begin
                g = () -> return 6
                g()
            end
        ),
        :(
            begin
                for i = 1:3
                    i == 2 && x > 0 && return i
                end
                7
            end
        ),
        :(@inbounds return 1),
        :(
            begin
                x > 0 && return 1
                @goto done
                8
                @label done
            end
        )
    ]
    # The added code returns only when `x > 0`; it then ends its own layer (G50).
    added(name, v) = :(
        begin
            push!(events, $(QuoteNode(name)))
            x > 0 && return $v
            9
        end
    )
    plain(name) = :(
        begin
            push!(events, $(QuoteNode(name)))
            10
        end
    )
    around = @AdviceAround(jp -> :(proceed -> begin
        push!(events, :around_pre)
        r = proceed()
        push!(events, (:around_post, r))
        r
    end))
    signature(name, rettype) =
        isnothing(rettype) ? :($name(x)) : Expr(:(::), :($name(x)), rettype)
    define(name, rettype, body...) =
        Expr(:function, signature(name, rettype), Expr(:block, body...))
    function compare(x, native_definitions, body, rettype, aspects)
        init = :(events = Any[])
        call = :(work($x))
        native = run_fixture((;
            init,
            body = Expr(:block, native_definitions..., call),
            observe = :(copy(events))
        ))
        woven = run_fixture(
            (;
                init,
                body = Expr(:block, define(:work, rettype, body), call),
                observe = :(copy(events))
            );
            transform = ex -> public_weave(ex, aspects)
        )
        tail =
            isnothing(native.exception) ?
            [(:returned, native.value, typeof(native.value)), :after] :
            [(:throwing, native.exception_type), :after]
        @test woven.exception_type === native.exception_type
        @test woven.value === native.value
        @test woven.observation == [native.observation; tail]
    end
    work = @PointcutExecutionFunction(:work)
    for body in bodies, rettype in (nothing, :Float64, :Int), x in (1, -1)
        for v in (2, 2.5)
            # One aspect: the added code follows the body in one native block.
            compare(
                x,
                [define(:work, rettype, body, added(:back, v))],
                body,
                rettype,
                [Aspect(work, @AdviceAppendBack(jp -> added(:back, v)) & exits)]
            )
        end
        # AppendFront and AppendBack of two aspects, in either precedence.
        native = [define(:work, rettype, plain(:front), body, plain(:back))]
        compare(
            x,
            native,
            body,
            rettype,
            [
                Aspect(work, @AdviceAppendFront(jp -> plain(:front)) & exits),
                Aspect(work, @AdviceAppendBack(jp -> plain(:back)))
            ]
        )
        compare(
            x,
            native,
            body,
            rettype,
            [
                Aspect(work, @AdviceAppendBack(jp -> plain(:back)) & exits),
                Aspect(work, @AdviceAppendFront(jp -> plain(:front)))
            ]
        )
        # Two AppendBack aspects: the inner one's code comes first.
        compare(
            x,
            [define(:work, rettype, body, plain(:inner), plain(:outer))],
            body,
            rettype,
            [
                Aspect(work, @AdviceAppendBack(jp -> plain(:outer)) & exits),
                Aspect(work, @AdviceAppendBack(jp -> plain(:inner)))
            ]
        )
        # Around execution rejects goto and label.
        body === last(bodies) && continue
        # Around proceeds into the body and its added code as a function call.
        around_code(name) =
            [plain(:around_pre), :(r = $name(x)), :(push!(events, (:around_post, r))), :r]
        compare(
            x,
            [
                define(:inner, rettype, body, plain(:back)),
                define(:work, rettype, around_code(:inner)...)
            ],
            body,
            rettype,
            [
                Aspect(work, around & exits),
                Aspect(work, @AdviceAppendBack(jp -> plain(:back)))
            ]
        )
        # Around ends normally, so an outer AppendBack follows it.
        compare(
            x,
            [
                define(:inner, rettype, body),
                define(:proceeding, rettype, around_code(:inner)...),
                define(:work, rettype, :(proceeding(x)), plain(:back))
            ],
            body,
            rettype,
            [
                Aspect(work, @AdviceAppendBack(jp -> plain(:back)) & exits),
                Aspect(work, around)
            ]
        )
    end
end

@testset "Rewrite code after the original execution body runs after its return" begin
    # In execution, the original expression a Rewrite generator receives evaluates
    # the body at its function boundary, like a proceed: a `return` in the body ends
    # only that expression, and the Rewrite code after it still runs. The native
    # model is therefore the body as a separate function, not the body inlined.
    returning = @AdviceAfterReturning(
        jp -> :(value -> push!(events, (:returned, value, typeof(value))))
    )
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, (:throwing, typeof(e)))))
    exits = returning & throwing & @AdviceAfter(jp -> :(() -> push!(events, :after)))
    bodies = [:(return 1), :(
        begin
            x > 0 && return 1
            3
        end
    ), :(
        try
            x > 0 && return 1
            5
        finally
            push!(events, :finally)
        end
    ), :(1)]
    rewrite = @AdviceRewrite((jp, ex) -> :(
        begin
            push!(events, :rw_pre)
            r = $ex
            push!(events, (:rw_post, r))
            r
        end
    ))
    back = :(
        begin
            push!(events, :back)
            10
        end
    )
    rewrite_code(name) =
        [:(push!(events, :rw_pre)), :(r = $name(x)), :(push!(events, (:rw_post, r))), :r]
    signature(name, rettype) =
        isnothing(rettype) ? :($name(x)) : Expr(:(::), :($name(x)), rettype)
    define(name, rettype, body...) =
        Expr(:function, signature(name, rettype), Expr(:block, body...))
    function compare(x, native_definitions, body, rettype, aspects)
        init = :(events = Any[])
        call = :(work($x))
        native = run_fixture((;
            init,
            body = Expr(:block, native_definitions..., call),
            observe = :(copy(events))
        ))
        woven = run_fixture(
            (;
                init,
                body = Expr(:block, define(:work, rettype, body), call),
                observe = :(copy(events))
            );
            transform = ex -> public_weave(ex, aspects)
        )
        tail =
            isnothing(native.exception) ?
            [(:returned, native.value, typeof(native.value)), :after] :
            [(:throwing, native.exception_type), :after]
        @test woven.exception_type === native.exception_type
        @test woven.value === native.value
        @test woven.observation == [native.observation; tail]
        return woven
    end
    work = @PointcutExecutionFunction(:work)
    for body in bodies, rettype in (nothing, :Float64), x in (1, -1)
        rewritten =
            [define(:inner, rettype, body), define(:work, rettype, rewrite_code(:inner)...)]
        woven = compare(x, rewritten, body, rettype, [Aspect(work, rewrite & exits)])
        # The Rewrite code after the body ran, even when the body returned.
        @test any(e -> e isa Tuple && first(e) === :rw_post, woven.observation)
        # The Rewrite layer ends normally, so an outer AppendBack follows it (G82).
        compare(
            x,
            [
                define(:inner, rettype, body),
                define(:rewritten, rettype, rewrite_code(:inner)...),
                define(:work, rettype, :(rewritten(x)), back)
            ],
            body,
            rettype,
            [Aspect(work, @AdviceAppendBack(jp -> back) & exits), Aspect(work, rewrite)]
        )
    end
end

@testset "Gotos across exit advice monitors" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, :throwing)))
    call = PC(:call_function; pattern = :identity)
    assignment = PC(:assignment; pattern = :x)
    fixture(body) = (init = :(events = Any[]), body = quote
        function work()
            $body
        end
        work()
    end, observe = :(copy(events)))
    # The monitor wraps the joinpoint in a finally or catch that a goto does not pass.
    outward = :(
        begin
            identity(begin
                push!(events, :operand)
                @goto done
                0
            end)
            @label done
            7
        end
    )
    inward = :(
        begin
            @goto inside
            x = (push!(events, :pre); begin
                @label inside
                push!(events, :operand)
                0
            end)
            x
        end
    )
    expanded = :(
        begin
            identity(begin
                push!(events, :operand)
                $(Expr(:symbolicgoto, :done))
                0
            end)
            $(Expr(:symboliclabel, :done))
            7
        end
    )
    qualified = :(
        begin
            identity(begin
                push!(events, :operand)
                Base.@goto done
                0
            end)
            Base.@label done
            7
        end
    )
    for (body, aspect) in (
        (outward, Aspect(call, before & after)),
        (outward, Aspect(call, after)),
        (expanded, Aspect(call, after)),
        (qualified, Aspect(call, after)),
        (inward, Aspect(assignment, after)),
        (inward, Aspect(assignment, throwing))
    )
        case = fixture(body)
        diagnostics = WeaveDiagnostic[]
        @test_throws ArgumentError weave(case.body, [aspect]; strict = true, diagnostics)
        @test any(d -> d.kind == :unsupported, diagnostics)
        empty!(diagnostics)
        # Without strict, the joinpoint keeps its native code and behaviour.
        result = compare_fixture(
            case;
            transform = ex -> weave(ex, [aspect]; strict = false, diagnostics)
        )
        @test result.original.exception === nothing
        @test any(d -> d.kind == :unsupported && occursin("@goto", d.message), diagnostics)
        @test all(d -> d.kind != :matched || d.applied_count == 0, diagnostics)
    end

    # Gotos that stay inside or outside the monitor, labels of nested functions and
    # quoted jumps keep their behaviour, as does a goto out of an AfterThrowing catch.
    kept = (
        (
            :(identity(begin
                @goto skip
                push!(events, :skipped)
                @label skip
                push!(events, :operand)
                0
            end)),
            Aspect(call, before & after),
            [:before, :operand, :after]
        ),
        (:(
                begin
                    @goto done
                    identity(push!(events, :skipped))
                    @label done
                    push!(events, :post)
                    identity(1)
                end
            ), Aspect(call, after), [:post, :after]),
        (
            :(identity(
                begin
                    inner() = (@goto done; push!(events, :skipped); @label done; 3)
                    push!(events, inner())
                    0
                end
            )),
            Aspect(call, after),
            [3, :after]
        ),
        (
            :(
                begin
                    @label done
                    identity(begin
                        quoted = :(@goto done)
                        push!(events, quoted.head)
                        0
                    end)
                end
            ),
            Aspect(call, after),
            [:macrocall, :after]
        ),
        (
            :(
                begin
                    x = (push!(events, :pre); begin
                        @goto out
                        0
                    end)
                    @label out
                    push!(events, :post)
                    5
                end
            ),
            Aspect(assignment, throwing),
            [:pre, :post]
        )
    )
    for (body, aspect, observed) in kept
        case = fixture(body)
        diagnostics = WeaveDiagnostic[]
        native = run_fixture(case)
        result = run_fixture(
            case;
            transform = ex -> weave(ex, [aspect]; strict = true, diagnostics)
        )
        @test native.exception === nothing
        @test result.exception === nothing
        @test result.value === native.value
        @test result.observation == observed
        @test !any(d -> d.kind == :unsupported, diagnostics)
    end
end

@testset "Short-circuit and chained comparison expressions are opt-in joinpoints" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    andand = PC(:short_circuit; op = Symbol("&&"))
    oror = PC(:short_circuit; op = Symbol("||"))
    anyop = PC(:short_circuit)
    chain = PC(:chained_comparison)
    # The factory, the XPath and the DSL.
    @test andand isa W.PointcutSelector && andand.parameter === Symbol("&&")
    @test anyop.parameter === nothing && chain.parameter === nothing
    @test isequal(PC(:short_circuit; op = nothing), anyop)
    for bad in (:+, :&, Symbol(".&&"), "&&", 1)
        @test_throws ArgumentError PC(:short_circuit; op = bad)
    end
    @test_throws ArgumentError PC(:short_circuit; pattern = :x)
    @test_throws ArgumentError PC(:chained_comparison; op = :<)
    @test_throws ArgumentError PC(:chained_comparison; pattern = :x)
    @test W.to_xpath(anyop) == "//shortcircuit"
    @test W.to_xpath(andand) == "//shortcircuit[@op='&&']"
    @test W.to_xpath(chain) == "//comparison"
    for pc in (andand, oror, anyop, chain)
        @test isequal(parse_pointcut(repr(pc)), pc)
    end
    @test repr(chain) == "PC(:chained_comparison; file=\"\", line=0)"
    for pc in (anyop, chain, anyop | PC(:call_function), PC(:call_function) & Within(chain))
        @test W.selects_operations(pc)
    end
    @test !W.selects_operations(PC(:call_function) | PC(:reference))

    code = quote
        f(x) = x
        g(x) = x
        function h(flag)
            flag && return :early
            f(1) < g(2) <= f(3)
        end
        a = f(true) && g(false)
        b = f(false) || g(1) < g(2) < g(3)
        c = (a || b) && f(true)
        d = f(1) .< g(2) .< f(3)
        e = f(true) .&& g(true)
        (a, b, c, d, e, h(true), h(false))
    end
    xml(st; operations = false) = W.structure_index(st; operations)
    positions(index, pc) = first.(W.selected_occurrences(index, pc))
    walk(st, pcs...) = begin
        plan = W.WalkPlan()
        all(pc -> W.plan_pointcut!(plan, pc), pcs) || return nothing
        W.structure_index(st; plan)
    end
    plain = xml(code)
    opted = xml(code; operations = true)
    # Without an operation kind, the index has no new element.
    @test isempty(E.findall("//shortcircuit | //comparison", plain.doc))
    @test length(E.findall("//shortcircuit", opted.doc)) == 5
    @test length(E.findall("//comparison", opted.doc)) == 2
    @test length(W.selected_occurrences(opted, andand)) == 3
    @test length(W.selected_occurrences(opted, oror)) == 2
    @test isempty(W.selected_occurrences(plain, anyop))
    # Selection by predicates agrees with the XML route.
    for pc in (andand, oror, anyop, chain, PC(:call_function) & Within(chain))
        @test positions(walk(code, pc), pc) == positions(opted, pc)
    end
    # Existing selections do not move, on either route.
    for pc in (
        PC(:call_function),
        PC(:call_function; pattern = :f),
        PC(:assignment),
        PC(:xpath; xpath = "//function/call"),
        PC(:xpath; xpath = "//assign/call")
    )
        expected = positions(plain, pc)
        @test positions(xml(code), pc) == expected
        pc isa W.PointcutXPath && continue
        @test positions(opted, pc) == expected
        @test positions(walk(code, pc), pc) == expected
        @test positions(walk(code, pc, anyop), pc) == expected
    end
    @test [
        n["_ajid"] for n in
        E.findall("//*[@_ajid][not(self::shortcircuit)][not(self::comparison)]", opted.doc)
    ] == [n["_ajid"] for n in E.findall("//*[@_ajid]", plain.doc)]

    function run(body, aspects; prelude = :(nothing))
        scope = Module(gensym(:Woven))
        Core.eval(scope, :(events = Any[]; rhs_runs = Ref(0); $prelude))
        Core.eval(scope, :(rhs() = (rhs_runs[] += 1; :rhs)))
        value = try
            Core.eval(scope, weave(body, aspects))
        catch err
            err isa ArgumentError && rethrow()
            err
        end
        (;
            value,
            events = Core.eval(scope, :events),
            rhs = Core.eval(scope, :(rhs_runs[])),
            scope
        )
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    returned = @AdviceAfterReturning(jp -> :(v -> push!(events, (:returned, v))))
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, (:throwing, typeof(e)))))
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    # One layer, so AfterReturning runs before After, as for a call.
    all_advice = [Aspect(anyop, before & returned & throwing & after)]
    # Operands are not evaluated before the joinpoint; the right side may not run.
    r = run(:(false && rhs()), all_advice)
    @test r.value === false && r.rhs == 0
    @test r.events == [:before, (:returned, false), :after]
    r = run(:(true || rhs()), all_advice)
    @test r.value === true && r.rhs == 0
    @test r.events == [:before, (:returned, true), :after]
    r = run(:(true && rhs()), all_advice)
    @test r.value === :rhs && r.rhs == 1
    # The value is not converted to Bool, and an assignment stays in its scope.
    r = run(:(true && (x = 7)), all_advice)
    @test r.value === 7 && Core.eval(r.scope, :x) === 7
    @test r.events == [:before, (:returned, 7), :after]
    r = run(:(true && 7), [Aspect(andand, returned)])
    @test r.value === 7 && r.events == [(:returned, 7)]
    r = run(:(
        let
            false || (y = 3)
            y
        end
    ), [Aspect(oror, returned)])
    @test r.value === 3 && r.events == [(:returned, 3)]
    # A non-Bool left side throws before the right side, as natively.
    r = run(:(1 && rhs()), all_advice)
    @test r.value isa TypeError && r.rhs == 0
    @test r.events == [:before, (:throwing, TypeError), :after]
    # The op keyword selects one operator.
    r = run(:(false || true), [Aspect(andand, before)])
    @test r.value === true && isempty(r.events)
    # A chained comparison keeps Julia's lowering: each operand once.
    counted = :(
        begin
            calls = Dict{Symbol, Int}()
            lo() = (calls[:lo] = get(calls, :lo, 0) + 1; 1)
            mid() = (calls[:mid] = get(calls, :mid, 0) + 1; 2)
            hi() = (calls[:hi] = get(calls, :hi, 0) + 1; 2)
        end
    )
    for (expr, native) in ((:(lo() < mid() <= hi()), true), (:(hi() < mid() < lo()), false))
        r = run(expr, [Aspect(chain, before & returned & after)]; prelude = counted)
        @test r.value === native
        @test r.events == [:before, (:returned, native), :after]
        calls = Core.eval(r.scope, :calls)
        @test get(calls, :mid, 0) == 1
        @test all(<=(1), values(calls))
    end
    # The woven chain is still one comparison expression.
    woven = weave(:(lo() < mid() <= hi()), [Aspect(chain, before)])
    found = Ref(0)
    count_comparisons(ex) =
        ex isa Expr && (
            Meta.isexpr(ex, :comparison) && (found[] += 1);
            foreach(count_comparisons, ex.args)
        )
    count_comparisons(woven)
    @test found[] == 1
    # A `return` in the operand returns from the enclosing function.
    returning = :(
        begin
            function early(flag)
                flag && return :early
                :late
            end
            (early(true), early(false))
        end
    )
    r = run(returning, [Aspect(anyop, before & returned & after)])
    @test r.value == (:early, :late)
    @test r.events == [:before, :after, :before, (:returned, false), :after]
    # The native program and the woven program agree on the whole example.
    native = Core.eval(Module(gensym(:Native)), code)
    for pcs in ((anyop,), (chain,), (anyop, chain), (andand, PC(:call_function)))
        scope = Module(gensym(:Woven))
        Core.eval(scope, :(events = Any[]))
        woven_value = Core.eval(scope, weave(code, [Aspect(pc, before) for pc in pcs]))
        @test isequal(woven_value, native)
    end
    # Only argument-free insertion advice applies.
    withargs = @AdviceBeforeWithArgs(:mutable, jp -> :((a...) -> nothing))
    around = @AdviceAround(jp -> :(proceed -> proceed()))
    rewrite = @AdviceRewrite((jp, ex) -> ex)
    for pc in (anyop, andand, chain, anyop | PC(:call_function)),
        advice in (withargs, around, rewrite)

        @test_throws ArgumentError Aspect(pc, advice)
    end
    for xpath in ("//shortcircuit", "//comparison")
        @test_throws ArgumentError weave(
            :(f() < g() < h() || false),
            [Aspect(anyop | chain, before), Aspect(PC(:xpath; xpath), withargs)]
        )
    end
    @test_throws ArgumentError weave(
        :(true && false),
        [Aspect(anyop & RuntimeIf(_ -> true), before)]
    )
    diagnostics = WeaveDiagnostic[]
    weave(
        :(true && false),
        [Aspect(anyop, before), Aspect(PC(:xpath; xpath = "//shortcircuit"), withargs)];
        strict = false,
        diagnostics
    )
    @test any(d -> d.kind == :unsupported, diagnostics)
    # An XPath alone does not build the opt-in index.
    @test isempty(select_joinpoints(code, PC(:xpath; xpath = "//shortcircuit")).occurrences)

    # Inspection, explanation and preview build the same opt-in index.
    context = prepare_inspection_context(code)
    ids(result) = [o.id for o in result.occurrences]
    calls = ids(select_joinpoints(context, PC(:call_function)))
    selected = select_joinpoints(context, anyop)
    @test length(selected.occurrences) == 5
    @test all(o -> o.kind == :shortcircuit, selected.occurrences)
    @test all(o -> o.id > maximum(calls), selected.occurrences)
    @test ids(select_joinpoints(context, PC(:call_function))) == calls
    @test length(select_joinpoints(code, chain).occurrences) == 2
    @test all(o -> o.kind == :comparison, select_joinpoints(code, chain).occurrences)
    support = inspect_support(code, [PC(:call_function), andand])
    @test ids(support.selections[1].result) == calls
    @test length(support.selections[2].result.occurrences) == 3
    explained = explain_selection(context, andand)
    @test explained.selected_count == 3
    op_checks = [
        c for o in explained.occurrences if !isnothing(o.explanation.checks) for
        c in o.explanation.checks if c.check == "op"
    ]
    @test count(c -> c.status == "passed", op_checks) == 3
    @test count(c -> c.status == "failed", op_checks) == 2
    preview = preview_weave(context, [Aspect(andand, before)])
    direct = preview_weave(code, [Aspect(andand, before)])
    @test [ids(s) for s in preview.selections] == [ids(s) for s in direct.selections]
    @test length(only(preview.selections).occurrences) == 3
    scope = Module(gensym(:Preview))
    Core.eval(scope, :(events = Any[]))
    @test isequal(Core.eval(scope, preview.after), native)
    @test length(Core.eval(scope, :events)) == 4
end

@testset "AfterCompletion reports a layer's final state once" begin
    call = PC(:call_function; pattern = :f)
    execution = PC(:execution_function; pattern = :f)
    record(tag) = @AdviceAfterCompletion(
        jp -> :(event -> (push!(events, ($(QuoteNode(tag)), event)); :discarded))
    )
    function run_woven(body, aspects)
        scope = Module(gensym(:Completion))
        output = weave(body, aspects; call_scope = :complete)
        value = exception = nothing
        try
            value = Core.eval(scope, output)
        catch err
            exception = err
        end
        (; value, exception, events = Core.eval(scope, :events), scope)
    end
    problem(r, k) = Core.eval(r.scope, :(problems[$(QuoteNode(k))]))
    preamble = quote
        events = Any[]
        problems = Dict(
            :E => ErrorException("E"),
            :F => ErrorException("F"),
            :G => ErrorException("G"),
            :H => ErrorException("H")
        )
    end
    returned(e, value, phase = :layer) =
        e isa Returned && isequal(e.value, value) && e.phase == phase
    threw(e, exception, phase = :layer) =
        e isa Threw && e.exception === exception && e.phase == phase
    transferred(e, phase = :layer) = e isa Transferred && e.phase == phase

    @testset "Public names and composition" begin
        @test Symbol("@AdviceAfterCompletion") in names(AspectWeaver)
        @test Symbol("@ADAfterCompletion") in names(AspectWeaver)
        for name in (:CompletionEvent, :Returned, :Threw, :Transferred)
            @test name in names(AspectWeaver)
        end
        @test Returned <: CompletionEvent && Threw <: CompletionEvent
        @test Transferred <: CompletionEvent
        advice = @ADAfterCompletion(jp -> :(e -> nothing))
        @test advice.after_completion isa AspectWeaver.Weaving.AdviceNoArg
        @test isnothing(advice.after)
        @test_throws ArgumentError advice & advice
        combined = advice & @AdviceAfter(jp -> :(() -> nothing))
        @test !isnothing(combined.after) && !isnothing(combined.after_completion)
    end

    @testset "Execution returns, including a return in the body" begin
        body = quote
            $preamble
            function f(x)
                x > 0 && return 1
                2
            end
            (f(1), f(-1))
        end
        r = run_woven(body, [Aspect(execution, record(:c))])
        @test r.exception === nothing
        @test r.value == (1, 2)
        @test length(r.events) == 2
        @test returned(r.events[1][2], 1) && returned(r.events[2][2], 2)
    end

    @testset "The exception the layer finally sends, once" begin
        for (pc, extra) in (
            (execution, nothing),
            (call, nothing),
            (call, @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(events, :before))))
        )
            body = quote
                $preamble
                f() = throw(problems[:E])
                g() = f()
                g()
            end
            advice =
                @AdviceAfterThrowing(
                    jp -> :(e -> (push!(events, (:throwing, e)); throw(problems[:F])))
                ) &
                @AdviceAfter(jp -> :(() -> (push!(events, :after); throw(problems[:G])))) &
                record(:c)
            isnothing(extra) || (advice = advice & extra)
            r = run_woven(body, [Aspect(pc, advice)])
            @test r.exception === problem(r, :G)
            events = filter(e -> e !== :before, r.events)
            @test length(events) == 3
            @test events[1] == (:throwing, problem(r, :E))
            @test events[2] == :after
            @test threw(events[3][2], problem(r, :G))
        end
    end

    @testset "A failing callback reaches the outer layer only" begin
        for pc in (execution, call), fails in (false, true)
            body = quote
                $preamble
                f() = $(fails ? :(throw(problems[:E])) : 7)
                g() = f()
                g()
            end
            inner = Aspect(
                pc,
                @AdviceAfterThrowing(jp -> :(e -> push!(events, (:inner_throwing, e)))) & @AdviceAfterCompletion(
                    jp -> :(e -> (push!(events, (:inner, e)); throw(problems[:H])))
                )
            )
            outer = Aspect(
                pc,
                @AdviceAfterThrowing(jp -> :(e -> push!(events, (:outer_throwing, e)))) & record(:outer)
            )
            r = run_woven(body, [outer, inner])
            @test r.exception === problem(r, :H)
            tags = first.(r.events)
            expected = [:inner, :outer_throwing, :outer]
            fails && pushfirst!(expected, :inner_throwing)
            @test tags == expected
            inner_event = r.events[findfirst(==(:inner), tags)][2]
            @test fails ? threw(inner_event, problem(r, :E)) : returned(inner_event, 7)
            @test r.events[end-1][2] === problem(r, :H)
            @test threw(r.events[end][2], problem(r, :H))
        end
    end

    @testset "Control transfers and failures in an argument" begin
        for (extra, phase, befores) in (
            (nothing, :layer, 0),
            (
                @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(events, :before))),
                :setup,
                2
            ),
            (@AdviceAround(jp -> :(proceed -> proceed())), :setup, 0)
        )
            body = quote
                $preamble
                f(x) = x
                early() = f(return 5)
                function loop()
                    out = Int[]
                    for i = 1:3
                        push!(out, f(i == 2 ? continue : i))
                    end
                    out
                end
                failing() = f(throw(problems[:E]))
                function caught()
                    try
                        failing()
                    catch err
                        err
                    end
                end
                Any[early(), loop(), caught()]
            end
            advice = isnothing(extra) ? record(:c) : record(:c) & extra
            r = run_woven(body, [Aspect(call, advice)])
            @test r.exception === nothing
            @test r.value[1:2] == [5, [1, 3]]
            @test r.value[3] === problem(r, :E)
            events = [e[2] for e in r.events if e isa Tuple]
            @test length(events) == 5
            @test transferred(events[1], phase)
            @test returned(events[2], 1)
            @test transferred(events[3], phase)
            @test returned(events[4], 3)
            @test threw(events[5], problem(r, :E), phase)
            # Before of a layer that was not entered does not run.
            @test count(==(:before), r.events) == befores
        end
    end

    @testset "Around proceed counts" begin
        for pc in (call, execution), proceeds in (0, 1, 2)
            body = quote
                $preamble
                f(x) = x + 1
                g() = f(3)
                g()
            end
            around = @AdviceAround(jp -> :(proceed -> begin
                r = 0
                for _ = 1:($proceeds)
                    r = proceed()
                end
                r
            end))
            outer = Aspect(pc, around & record(:outer))
            inner = Aspect(pc, record(:inner))
            r = run_woven(body, [outer, inner])
            @test r.exception === nothing
            @test r.value == (proceeds == 0 ? 0 : 4)
            @test count(e -> e[1] == :inner, r.events) == proceeds
            @test count(e -> e[1] == :outer, r.events) == 1
            @test all(e -> returned(e[2], 4), filter(e -> e[1] == :inner, r.events))
            @test returned(r.events[end][2], proceeds == 0 ? 0 : 4)
        end
    end

    @testset "Guards" begin
        for pc in (call, execution)
            body = quote
                $preamble
                no(info) = false
                boom(info) = throw(problems[:G])
                f(x) = x
                g() = f(3)
                g()
            end
            r = run_woven(body, [Aspect(pc & RuntimeIf(:no), record(:c))])
            @test r.exception === nothing
            @test r.value == 3
            @test isempty(r.events)
            outer = Aspect(pc, record(:outer))
            inner = Aspect(pc & RuntimeIf(:boom), record(:inner))
            r = run_woven(body, [outer, inner])
            @test r.exception === problem(r, :G)
            @test length(r.events) == 1
            @test r.events[1][1] == :outer
            @test threw(r.events[1][2], problem(r, :G))
        end
    end

    @testset "Existing exit advice keeps its order and results" begin
        body = quote
            $preamble
            f(x) = x * 2
            g() = f(4)
            g()
        end
        advice =
            @AdviceBefore(jp -> :(() -> push!(events, :before))) &
            @AdviceAfterReturning(jp -> :(v -> (push!(events, (:returning, v)); 0))) &
            @AdviceAfter(jp -> :(() -> push!(events, :after))) & record(:c)
        for pc in (call, execution)
            r = run_woven(body, [Aspect(pc, advice)])
            @test r.value == 8
            @test r.events[1:3] == [:before, (:returning, 8), :after]
            @test returned(r.events[4][2], 8)
        end
    end

    @testset "Only ordinary call and execution joinpoints" begin
        completion = record(:c)
        for (pc, body) in (
            (PC(:assignment; pattern = :x), :(x = 1)),
            (PC(:reference; pattern = :x), :(x[1])),
            (PC(:short_circuit), :(a && b)),
            (call, :(f.(xs))),
            (PC(:for), :(
                for i = 1:2
                    i
                end
            ))
        )
            @test_throws ArgumentError weave(body, [Aspect(pc, completion)])
            diagnostics = WeaveDiagnostic[]
            output = weave(body, [Aspect(pc, completion)]; strict = false, diagnostics)
            @test any(d -> d.kind == :unsupported, diagnostics)
            @test output == weave(body, Aspect[])
        end
        generated = quote
            @generated function f(x)
                :(x)
            end
        end
        @test_throws ArgumentError weave(generated, [Aspect(execution, completion)])
        withargs = AspectWeaver.Advices(
            after_completion = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((e, refs, info) -> nothing)
            )
        )
        @test_throws ArgumentError weave(:(f(1)), [Aspect(call, withargs)])
    end

    @testset "Gotos across the completion monitor are rejected" begin
        body = quote
            function work()
                f(begin
                    @goto done
                    0
                end)
                @label done
                7
            end
        end
        @test_throws ArgumentError weave(body, [Aspect(call, record(:c))])
    end
end

@testset "Generator iterator jumps stay in the enclosing label frame" begin
    source = quote
        function work()
            identity((x for x in begin
                @goto done
                1:2
            end))
            @label done
            7
        end
        work()
    end
    @test Core.eval(Module(), source) == 7
    for advice in (
        @AdviceAfter(_ -> :(() -> nothing)),
        @AdviceAfterCompletion(_ -> :(event -> nothing))
    )
        aspects = [Aspect(PC(:call_function; pattern = :identity), advice)]
        @test_throws ArgumentError weave(source, aspects; call_scope = :complete)
        diagnostics = WeaveDiagnostic[]
        woven = weave(source, aspects; strict = false, diagnostics, call_scope = :complete)
        @test any(d -> d.kind == :unsupported, diagnostics)
        @test Core.eval(Module(), woven) == 7
    end
end

@testset "Generator body and filter labels have their own frames" begin
    for generator in (
        :((
            begin
                @goto same
                @label same
                x
            end for x = 1:2
        )),
        :((x for x = 1:2 if begin
            @goto same
            @label same
            true
        end)),
        :((
            begin
                @goto same
                @label same
                y
            end for x = 1:2 for y = x:x
        ))
    )
        source = quote
            function run()
                values = collect(identity($generator))
                @label same
                values
            end
            run()
        end
        @test Core.eval(Module(), source) == [1, 2]
        for advice in (
            @AdviceAfter(_ -> :(() -> nothing)),
            @AdviceAfterCompletion(_ -> :(event -> nothing))
        )
            aspects = [Aspect(PC(:call_function; pattern = :identity), advice)]
            @test Core.eval(Module(), weave(source, aspects; call_scope = :complete)) ==
                  [1, 2]
        end
    end
end

@testset "AppendBack preserves terminal assignment evaluation" begin
    for lhs in (:(pick().value), :(pick()[1]))
        setup = lhs.head === :. ? quote
            mutable struct Cell
                value::Int
            end
            cell = Cell(0)
        end : :(cell = [0])
        for fail_lhs in (false, true), early in (false, true)
            source = quote
                events = Symbol[]
                $setup
                pick() = (push!(events, :object); $fail_lhs && error("object"); cell)
                rhs() = (push!(events, :rhs); 7)
                function work(flag)
                    flag && return 0
                    $lhs = rhs()
                end
                try
                    result = work($early)
                    (result, copy(events))
                catch err
                    (sprint(showerror, err), copy(events))
                end
            end
            native = Core.eval(Module(), source)
            advice = Aspect(
                PC(:execution_function; pattern = :work),
                @AdviceAppendBack(_ -> :(push!(events, :back); 7))
            )
            woven = Core.eval(Module(), weave(source, [advice]))
            expected = copy(native[2])
            !fail_lhs && !early && push!(expected, :back)
            @test woven == (native[1], expected)
        end
    end
end

@testset "AppendBack retains the assignment target and RHS failures" begin
    for fail_rhs in (false, true), nested in (false, true)
        assignment = :(pick().value = rhs())
        terminal = nested ? Expr(:block, assignment) : assignment
        source = quote
            mutable struct Cell
                value::Int
            end
            first = Cell(0)
            second = Cell(0)
            active = Ref(first)
            events = Symbol[]
            pick() = (push!(events, :object); active[])
            rhs() =
                (push!(events, :rhs); active[] = second; $fail_rhs && error("rhs"); 7)
            function work(flag)
                flag && return 0
                $terminal
            end
            try
                work(false)
            catch
            end
            (first.value, second.value, events)
        end
        native = Core.eval(Module(), source)
        advice = Aspect(
            PC(:execution_function; pattern = :work),
            @AdviceAppendBack(_ -> :(push!(events, :back)))
        )
        woven = Core.eval(Module(), weave(source, [advice]))
        expected = copy(native[3])
        fail_rhs || push!(expected, :back)
        @test woven == (native[1], native[2], expected)
    end
end

@testset "Top-level exit Advice keeps generated state local" begin
    pc = PC(:call_function; pattern = :target)
    for advice in (
        @AdviceAfterReturning(jp -> :(v -> callback(v))),
        @AdviceAfterCompletion(jp -> :(event -> callback(event)))
    )
        owner = Module(gensym(:TopLevelReentry))
        Core.eval(owner, quote
            count = Ref(0)
            nested = Ref(false)
            output = Ref{Any}()
            values = Int[]
            target() = (count[] += 1)
            function callback(value)
                if !nested[]
                    nested[] = true
                    push!(values, Core.eval(@__MODULE__, output[]))
                end
            end
        end)
        woven = weave(:(target()), [Aspect(pc, advice)]; call_scope = :complete)
        Base.invokelatest(getfield, owner, :output)[] = woven
        before = Set(names(owner; all = true))
        @test Core.eval(owner, woven) == 1
        @test Base.invokelatest(getfield, owner, :values) == [2]
        added = setdiff(Set(names(owner; all = true)), before)
        @test all(added) do name
            binding = getfield(owner, name)
            binding isa DataType && binding <: Function
        end
    end
    for advice in (
        @AdviceAfterReturning(jp -> :(v -> nothing)),
        @AdviceAfterCompletion(jp -> :(event -> nothing))
    )
        owner = Module(gensym(:TopLevelLifetime))
        Core.eval(owner, quote
            references = WeakRef[]
            assigned = 0
            function target(n)
                value = zeros(UInt8, n)
                push!(references, WeakRef(value))
                value
            end
        end)
        for _ = 1:3
            source = quote
                target(begin
                    assigned = 4096
                end)
                nothing
            end
            @test Core.eval(
                owner,
                weave(source, [Aspect(pc, advice)]; call_scope = :complete)
            ) === nothing
        end
        GC.gc(true)
        GC.gc(true)
        @test Base.invokelatest(getfield, owner, :assigned) == 4096
        refs = Base.invokelatest(getfield, owner, :references)
        @test length(refs) == 3
        @test all(ref -> ref.value === nothing, refs)
    end
end

@testset "AppendBack converts the final typed value" begin
    pc = @PointcutExecutionFunction(:work)
    function outcome(body, rettype, aspects; init = :(events = Any[]), call = :(work()))
        run_fixture(
            (;
                init,
                body = Expr(
                    :block,
                    Expr(:function, Expr(:(::), :(work()), rettype), body),
                    call
                ),
                observe = :(copy(events))
            );
            transform = isempty(aspects) ? identity : ex -> public_weave(ex, aspects)
        )
    end
    back(value) = @AdviceAppendBack(jp -> :(
        begin
            push!(events, :back)
            $value
        end
    ))
    for dead in (false, true),
        value in (2, 2.5),
        rettype in (:Int, :(
            begin
                push!(events, :type)
                Int
            end
        ), :(
            begin
                push!(events, :type)
                @isdefined(t) ? Int : Float64
            end
        ))

        body = Expr(:block, :(local t = 0), :(push!(events, :body)), :(1.5))
        dead && pushfirst!(body.args, :(false && return 0))
        native_body = Expr(:block, body, :(push!(events, :back)), value)
        native = outcome(native_body, rettype, Aspect[])
        woven = outcome(body, rettype, [Aspect(pc, back(value))])
        @test woven.exception_type === native.exception_type
        @test woven.value === native.value
        @test woven.observation == native.observation
        @test woven.input_unchanged
    end
    for value in (1, 1.5)
        body = :(
            begin
                push!(events, :body)
                return $value
            end
        )
        native = outcome(Expr(:block, body, :(push!(events, :back)), 2), :Int, Aspect[])
        woven = outcome(body, :Int, [Aspect(pc, back(2))])
        @test woven.exception_type === native.exception_type
        @test woven.value === native.value
        @test woven.observation == [:body]
    end

    wrapped_init = quote
        events = Any[]
        struct Wrapped
            value::Int
        end
        Base.convert(::Type{Wrapped}, x::Int) = (push!(events, :converted); Wrapped(x))
    end
    for dead in (false, true)
        body = dead ? :(
            begin
                false && return Wrapped(0)
                1
            end
        ) : :(1)
        result = outcome(
            body,
            :Wrapped,
            [Aspect(pc, back(:(Wrapped(2))))];
            init = wrapped_init,
            call = :(work().value)
        )
        @test result.exception_type === nothing
        @test result.value == 2
        @test result.observation == [:back]
    end

    returning =
        @AdviceAfterReturning(jp -> :(v -> push!(events, (:returned, v, typeof(v)))))
    for body in (:(1.0), :(1.5))
        inner = outcome(body, :Int, [Aspect(pc, back(2)), Aspect(pc, returning)])
        @test inner.exception_type === nothing
        @test inner.value == 2
        @test inner.observation == Any[(:returned, body, Float64), :back]
        outer = outcome(body, :Int, [Aspect(pc, returning), Aspect(pc, back(2))])
        @test outer.exception_type === nothing
        @test outer.value == 2
        @test outer.observation == [:back, (:returned, 2, Int)]
    end
    front = @AdviceAppendFront(jp -> :(
        begin
            push!(events, :front)
            return 3
        end
    ))
    early = outcome(:(1.5), :Int, [Aspect(pc, back(2)), Aspect(pc, front)])
    @test early.exception_type === nothing
    @test early.value == 2
    @test early.observation == [:front, :back]
    bad_front = @AdviceAppendFront(jp -> :(return 1.5))
    failed_front = outcome(:(1.5), :Int, [Aspect(pc, back(2)), Aspect(pc, bad_front)])
    @test failed_front.exception_type === InexactError
    @test isempty(failed_front.observation)

    around = @AdviceAround(jp -> :(proceed -> proceed()))
    rewrite = @AdviceRewrite((jp, ex) -> ex)
    for boundary in (around, rewrite)
        inner = outcome(:(1.5), :Int, [Aspect(pc, back(2)), Aspect(pc, boundary)])
        @test inner.exception_type === InexactError
        @test isempty(inner.observation)
        outer = outcome(:(1.5), :Int, [Aspect(pc, boundary), Aspect(pc, back(2))])
        @test outer.exception_type === nothing
        @test outer.value == 2
        @test outer.observation == [:back]
    end
    for enabled in (false, true)
        result = outcome(
            :(1.0),
            :Int,
            [Aspect(pc & RuntimeIf(:enabled_pred), back(2))];
            init = :(
                begin
                    events = Any[]
                    enabled_pred(args...) = $enabled
                end
            )
        )
        @test result.exception_type === nothing
        @test result.value == (enabled ? 2 : 1)
        @test result.observation == (enabled ? [:back] : Symbol[])
    end
end

@testset "Default values and the body keep their own goto labels" begin
    same_label = quote
        events = Any[]
        function work(x = begin
            @goto same
            @label same
            1
        end)
            @goto same
            @label same
            x
        end
        (work(), work(7))
    end
    pc = PC(:execution_function; pattern = :work)
    native = Core.eval(Module(gensym(:SameLabelNative)), deepcopy(same_label))
    @test native == (1, 7)
    for (advice, expected) in (
        (@AdviceAfter(jp -> :(() -> push!(events, :after))), [:after, :after]),
        (@AdviceAfterCompletion(jp -> :(e -> push!(events, :done))), [:done, :done])
    )
        for strict in (true, false)
            diagnostics = WeaveDiagnostic[]
            scope = Module(gensym(:SameLabel))
            woven = weave(deepcopy(same_label), [Aspect(pc, advice)]; strict, diagnostics)
            @test Core.eval(scope, woven) == native
            @test Core.eval(scope, :events) == expected
            @test !any(d -> d.kind == :unsupported, diagnostics)
        end
    end
    # Positional defaults share a wrapper method's labels, keyword defaults are
    # evaluated apart from the body, and a nested function keeps its own labels.
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    for (source, calls) in (
        (quote
            events = Any[]
            function work(a = (@goto next; 0), b = (@label next; 2))
                @goto next
                @label next
                (a, b)
            end
            (work(), work(1), work(1, 3))
        end, 3),
        (quote
            events = Any[]
            function work(; k = (@goto same; @label same; 1))
                @goto same
                @label same
                k
            end
            (work(), work(; k = 3))
        end, 2),
        (quote
            events = Any[]
            function work(x = 1)
                helper(y = (@goto same; @label same; 2)) = y
                @goto same
                @label same
                (x, helper())
            end
            (work(), work(4))
        end, 2)
    )
        native = Core.eval(Module(gensym(:DefaultsNative)), deepcopy(source))
        scope = Module(gensym(:DefaultsWoven))
        woven = weave(deepcopy(source), [Aspect(pc, after)]; strict = true)
        @test Core.eval(scope, woven) == native
        @test Core.eval(scope, :events) == fill(:after, calls)
    end
    # A goto that really crosses the monitor stays rejected.
    crossing = quote
        function work()
            identity(begin
                @goto done
                0
            end)
            @label done
            1
        end
    end
    @test_throws ArgumentError weave(
        crossing,
        [Aspect(PC(:call_function; pattern = :identity), after)];
        strict = true
    )
    W = AspectWeaver.Weaving
    pairs = W.goto_label_pairs(same_label)
    @test length(pairs) == 2
    # Each goto reaches the label in its own frame: the signature or the body.
    for (goto, label, _) in pairs
        @test (goto[2] == 2) == (label[2] == 2)
    end
end

@testset "Generated gotos across exit advice monitors" begin
    source = quote
        events = Any[]
        target() = (push!(events, :target); 1)
        function work()
            target()
            @label done
            7
        end
        work()
    end
    pc = PC(:call_function; pattern = :target)
    after = @AdviceAfter(jp -> :(() -> push!(events, :after)))
    completion = @AdviceAfterCompletion(jp -> :(e -> push!(events, :completed)))
    throwing = @AdviceAfterThrowing(jp -> :(e -> push!(events, :throwing)))
    leaves = (
        @AdviceAppendFront(jp -> :(@goto done)),
        @AdviceAppendBack(jp -> :(@goto done)),
        @AdviceRewrite((jp, ex) -> :(@goto done; $ex))
    )
    for leave in leaves, monitor in (after, completion)
        @test_throws ArgumentError weave(
            source,
            [Aspect(pc, leave & monitor)];
            strict = true
        )
        # The hit is left out with a diagnostic, so its After does not silently vanish.
        diagnostics = WeaveDiagnostic[]
        out = weave(source, [Aspect(pc, leave & monitor)]; strict = false, diagnostics)
        scope = Module(gensym(:GotoSkipped))
        @test Core.eval(scope, out) == 7
        @test Core.eval(scope, :events) == [:target]
        @test any(d -> d.kind == :unsupported && occursin("@goto", d.message), diagnostics)
        # A monitor of another Aspect is crossed as well; it stays woven.
        separate = [Aspect(pc, monitor), Aspect(pc, leave)]
        @test_throws ArgumentError weave(source, separate; strict = true)
        empty!(diagnostics)
        out = weave(source, separate; strict = false, diagnostics)
        scope = Module(gensym(:GotoSeparate))
        @test Core.eval(scope, out) == 7
        @test Core.eval(scope, :events) ==
              [:target, monitor === after ? :after : :completed]
        @test any(d -> d.kind == :unsupported, diagnostics)
    end
    # A goto out of an AfterThrowing catch leaves it as native code does.
    out = weave(source, [Aspect(pc, first(leaves) & throwing)]; strict = true)
    scope = Module(gensym(:GotoThrowing))
    @test Core.eval(scope, out) == 7
    @test isempty(Core.eval(scope, :events))
    # Gotos that stay inside the code, a nested function's labels and quoted jumps are kept.
    for code in (
        :(
            begin
                @goto skip
                push!(events, :skipped)
                @label skip
            end
        ),
        :(
            begin
                function inner()
                    @goto done
                    @label done
                    0
                end
                inner()
            end
        ),
        Expr(:quote, :(@goto done))
    )
        out = weave(
            source,
            [Aspect(pc, @AdviceAppendFront(jp -> deepcopy(code)) & after)];
            strict = true
        )
        scope = Module(gensym(:GotoKept))
        @test Core.eval(scope, out) == 7
        @test Core.eval(scope, :events) == [:target, :after]
    end
    # A label inside the joinpoint stays inside its monitor.
    inner = quote
        events = Any[]
        function work()
            x = begin
                push!(events, :pre)
                @label within
                1
            end
            x
        end
        work()
    end
    assignment = PC(:assignment; pattern = :x)
    front = @AdviceAppendFront(jp -> :(@goto within))
    out = weave(inner, [Aspect(assignment, front & after)]; strict = true)
    scope = Module(gensym(:GotoInside))
    @test Core.eval(scope, out) == 1
    @test Core.eval(scope, :events) == [:after]
end

@testset "Terminal labels survive value capture" begin
    pc = PC(:execution_function; pattern = :work)
    back = @AdviceAppendBack(jp -> :(push!(events, :back); 9))
    quiet = @AdviceBefore(jp -> :(() -> nothing))
    run_work(aspects, flag) =
        let scope = Module(gensym(:TerminalLabel))
            Core.eval(scope, quote
                events = Any[]
            end)
            Core.eval(scope, weave(terminal_source[], aspects))
            (value = Core.eval(scope, :(work($flag))), events = Core.eval(scope, :events))
        end
    terminal_source = Ref{Any}(nothing)
    labels = (:(@label done), Expr(:symboliclabel, :done), :(Base.@label done))
    for label in labels
        for body in (
            :(
                if flag
                    $label
                else
                    7
                end
            ),
            :(
                if !flag
                    7
                else
                    $label
                end
            ),
            :(
                if false
                    1
                elseif flag
                    $label
                else
                    7
                end
            ),
            :(
                let v = 1
                    if flag
                        $label
                    else
                        7
                    end
                end
            ),
            :(flag && $label),
            :(flag ? 7 : false || $label),
            :(
                begin
                    flag ? 7 : nothing
                    $label
                end
            ),
            :(
                begin
                    if flag
                        $label
                    else
                        7
                    end
                end
            )
        )
            terminal_source[] = quote
                function work(flag)
                    false && return 0
                    $body
                end
            end
            native = Module(gensym(:TerminalNative))
            Core.eval(native, deepcopy(terminal_source[]))
            for flag in (true, false)
                native_value = Core.eval(native, :(work($flag)))
                result = run_work([Aspect(pc, back)], flag)
                @test result.value === 9
                @test result.events == [:back]
                @test run_work([Aspect(pc, quiet)], flag).value === native_value
            end
        end
    end
    # The explicit return path still skips the added code.
    terminal_source[] = quote
        function work(flag)
            flag && return 0
            if !flag
                @label done
            end
        end
    end
    @test run_work([Aspect(pc, back)], true).value === 0
    @test run_work([Aspect(pc, back)], true).events == Symbol[]
    @test run_work([Aspect(pc, back)], false).value === 9

    # AfterReturning on a short-circuit receives the value Julia computes natively.
    returning = @AdviceAfterReturning(jp -> :(value -> push!(events, value)))
    for (op, source) in (
        (:&&, quote
            work(flag) = flag && (@label done)
        end),
        (:||, quote
            work(flag) = flag || (@label done)
        end)
    )
        native = Module(gensym(:CircuitNative))
        Core.eval(native, deepcopy(source))
        for flag in (true, false)
            scope = Module(gensym(:CircuitWoven))
            Core.eval(scope, :(events = Any[]))
            Core.eval(
                scope,
                weave(deepcopy(source), [Aspect(PC(:short_circuit), returning)])
            )
            expected = Core.eval(native, :(work($flag)))
            @test Core.eval(scope, :(work($flag))) === expected
            @test Core.eval(scope, :events) == [expected]
        end
    end
    # A guarded AppendBack stores the value in the same way.
    guarded = quote
        enabled(info) = true
        function work(flag)
            false && return 0
            if flag
                @label done
            else
                7
            end
        end
    end
    scope = Module(gensym(:GuardedTerminal))
    Core.eval(
        scope,
        weave(
            deepcopy(guarded),
            [Aspect(pc & RuntimeIf(:enabled), @AdviceAppendBack(jp -> Expr(:block, 5)))];
            call_scope = :complete
        )
    )
    @test Core.eval(scope, :(work(true))) === 5
    @test Core.eval(scope, :(work(false))) === 5
    # Quoted code and nested functions keep their labels.
    W = AspectWeaver.Weaving
    for code in (:(() -> (@label done)), :(function nested()
        @label done
    end), Expr(:quote, :(@label done)))
        @test W.generated_value_tail(code) === code
    end
end

@testset "A skipped layer does not fix the return conversion of AppendBack" begin
    pc = PC(:execution_function; pattern = :work)
    back = @AdviceAppendBack(jp -> :(
        begin
            2
        end
    ))
    rewrite = @AdviceRewrite((jp, ex) -> ex)
    around = @AdviceAround(jp -> :(proceed -> proceed()))
    inner_back = @AdviceAppendBack(jp -> :(
        begin
            3
        end
    ))
    fixture(extra = :()) = quote
        calls = Any[]
        struct Value
            payload::Float64
        end
        Base.convert(::Type{Int}, value::Value) = (push!(calls, :convert); 11)
        disabled(info) = false
        enabled(info) = true
        function work()::Int
            $extra
            Value(1.5)
        end
        (result = try
            work()
        catch err
            typeof(err)
        end, calls = copy(calls))
    end
    run_case(aspects; extra = :()) = Core.eval(
        Module(gensym(:SkippedLayer)),
        weave(fixture(extra), aspects; call_scope = :complete)
    )
    # A skipped inner layer leaves the conversion to the AppendBack that replaces the value.
    for inner in (rewrite, around, inner_back)
        out = run_case([Aspect(pc, back), Aspect(pc & RuntimeIf(:disabled), inner)])
        @test out == (result = 2, calls = Any[])
    end
    # A true Rewrite or Around still reads the converted value.
    for inner in (rewrite, around)
        out = run_case([Aspect(pc, back), Aspect(pc & RuntimeIf(:enabled), inner)])
        @test out == (result = 2, calls = Any[:convert])
    end
    # A lone guarded AppendBack converts only when it does not run.
    @test run_case([Aspect(pc & RuntimeIf(:enabled), back)]) == (result = 2, calls = Any[])
    @test run_case([Aspect(pc & RuntimeIf(:disabled), back)]) ==
          (result = 11, calls = Any[:convert])
    # A body `return` is converted and the AppendBack does not run.
    returned = run_case(
        [Aspect(pc, back), Aspect(pc & RuntimeIf(:disabled), rewrite)];
        extra = :(true && return Value(2.5))
    )
    @test returned == (result = 11, calls = Any[:convert])
    # A failing conversion is what a native return would raise.
    failing = quote
        disabled(info) = false
        function work()::Int
            1.5
        end
        work()
    end
    @test_throws InexactError Core.eval(
        Module(gensym(:FailingConvert)),
        weave(failing, [Aspect(pc & RuntimeIf(:disabled), back)]; call_scope = :complete)
    )
end

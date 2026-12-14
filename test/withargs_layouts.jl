@testset "Default typed WithArgs call and execution layouts" begin
    for execution in (false, true), fail in (false, true)
        fixture = (
            init = quote
                events = Any[]
                problem = ErrorException("target")
            end,
            body = quote
                function target(x; k = 3)
                    $(fail) && throw(problem)
                    x+k
                end
                target(2; k = 3)
            end,
            observe = :(copy(events))
        )
        before =
            execution ?
            @AdviceBeforeWithArgs(jp -> :(info -> push!(events, (:before, info)))) :
            @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(events, (:before, info))))
        running =
            execution ?
            @AdviceAfterReturningWithArgs(
                jp -> :((v, info) -> push!(events, (:running, info)))
            ) :
            @AdviceAfterReturningWithArgs(
                jp -> :((v, refs, info) -> push!(events, (:running, info)))
            )
        throwing =
            execution ?
            @AdviceAfterThrowingWithArgs(
                jp -> :((e, info) -> (e === problem || error("identity");
                push!(events, (:throwing, info))))
            ) :
            @AdviceAfterThrowingWithArgs(
                jp -> :((e, refs, info) -> (e === problem || error("identity");
                push!(events, (:throwing, info))))
            )
        after =
            execution ?
            @AdviceAfterWithArgs(jp -> :(info -> push!(events, (:after, info)))) :
            @AdviceAfterWithArgs(jp -> :((refs, info) -> push!(events, (:after, info))))
        pc =
            execution ? @PointcutExecutionFunction(:target) : @PointcutCallFunction(:target)
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(pc, before & running & throwing & after)];
                call_scope = execution ? :fragment : :complete
            )
        )
        @test result.exception === (fail ? Core.eval(result.scope, :problem) : nothing)
        @test first.(result.observation) == [:before, fail ? :throwing : :running, :after]
        for (_, info) in result.observation
            @test info.args === (2,)
            @test info.kargs === (k = 3,)
        end
        fail || @test result.value == 5
    end
    @test_throws ArgumentError AspectWeaver.Weaving.AdviceWithArgs(identity, :unknown)
    typed = @AdviceBeforeWithArgs :typed (jp -> :((args...) -> nothing))
    @test public_weave(Expr(:block, :(x[1])), [Aspect(@PointcutXPath("//ref"), typed)]) isa
          Expr
end

@testset "Typed native argument evaluation and mixed advice" begin
    init = quote
        events = Any[]
        mark(k, x) = (push!(events, k); x)
        f(args...; kwargs...) = (push!(events, :target); (args, (; kwargs...)))
        functions = [f, f]
        matrix = fill(f, 2, 2)
        positions = (1, 2)
        keys = (k = 3,)
        factory() = (push!(events, :callee); f)
    end
    noop = @AdviceBeforeWithArgs :typed (jp -> :((refs, info) -> nothing))
    for (body, pc) in (
        (:(f(positions...; keys..., k = 4)), @PointcutCallFunction(:f)),
        (:(f(; keys...)), @PointcutCallFunction(:f)),
        (:(f(positions...; k = 4, keys...)), @PointcutCallFunction(:f)),
        (
            :(factory()(mark(:arg, 1); k = mark(:kw, 2))),
            @PointcutXPath("//call[not(@name)]")
        ),
        (:(matrix[(1,)..., end](mark(:arg, 1))), @PointcutCallFunction(:matrix)),
        (:(functions[begin](mark(:arg, 1); keys...)), @PointcutCallFunction(:functions)),
        (:(map([1, 2]) do x
            ;x+1;
        end), @PointcutCallFunction(:map)),
        (:(identity(mark(:arg, 1)::String)), @PointcutCallFunction(:identity))
    )
        compare_fixture(
            (; init, body = Expr(:block, body), observe = :(copy(events)));
            transform = ex -> public_weave(ex, [Aspect(pc, noop)]; call_scope = :complete)
        )
    end
    typed = @AdviceBeforeWithArgs :typed (
        jp -> :((refs, info) -> push!(events, (:typed, refs, info)))
    )
    mutable = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :((refs, info) -> begin
            info.args[1] = 99
            info.kargs[:k] = 99
            push!(refs, (type = :index, value = 99))
            push!(events, (:mutable, refs, info))
        end)
    )
    after = @AdviceAfterWithArgs :typed (
        jp -> :((refs, info) -> push!(events, (:after, refs, info)))
    )
    result = run_fixture(
        (; init, body = Expr(:block, :(functions[1](2; k = 3))), observe = :(copy(events)));
        transform = ex -> public_weave(
            ex,
            [
                Aspect(@PointcutCallFunction(:functions), mutable),
                Aspect(@PointcutCallFunction(:functions), typed & after)
            ];
            call_scope = :complete
        )
    )
    @test result.exception === nothing
    @test result.value == ((2,), (k = 3,))
    observed = [e for e in result.observation if e isa Tuple]
    @test first.(observed) == [:mutable, :typed, :after]
    @test observed[2][2] == ((type = :index, value = 1), (type = :index, value = 99))
    # Exit advice captures its layer's information on entry, after the higher
    # layer's mutable Before has run.
    @test observed[3][2] == observed[2][2]
    @test observed[2][3] === (args = (2,), kargs = (k = 3,))
    @test observed[3][3] === observed[2][3]
end

@testset "WithArgs split monitor failures and caller transfers" begin
    for layout in (:mutable, :typed),
        fail in (:argument, :before, :target, :running, :throwing, :after, :both)

        fixture = (
            init = quote
                events = Any[]
                problems = Dict(
                    k=>ErrorException(string(k)) for
                    k in (:argument, :before, :target, :running, :throwing, :after)
                )
                failat = $(QuoteNode(fail))
                step(k) = begin
                    push!(events, k)
                    if failat == k ||
                       (failat in (:throwing, :both) && k==:target) ||
                       (failat==:both && k in (:throwing, :after))
                        throw(problems[k])
                    end
                end
                target(x) = (step(:target); x)
            end,
            body = Expr(:block, :(target((step(:argument); 2)))),
            observe = :(copy(events))
        )
        make(field, g) =
            AspectWeaver.Advices(; field=>AspectWeaver.Weaving.AdviceWithArgs(g, layout))
        before = make(:before, jp -> :((refs, info)->step(:before)))
        running = make(:after_returning, jp -> :((v, refs, info)->step(:running)))
        throwing = make(
            :after_throwing,
            jp -> :((e, refs, info)->begin
                push!(events, (:captured, refs, info))
                step(:throwing)
            end)
        )
        after = make(:after, jp -> :((refs, info)->begin
            push!(events, (:final, refs, info))
            step(:after)
        end))
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutCallFunction(:target),
                        before & running & throwing & after
                    )
                ];
                call_scope = :complete
            )
        )
        key = fail==:both ? :after : fail
        @test result.exception === Core.eval(result.scope, :(problems[$(QuoteNode(key))]))
        captured = [e for e in result.observation if e isa Tuple]
        @test first.(captured) == (fail==:after ? [:final] : [:captured, :final])
        for e in captured
            if fail==:argument
                @test e[2:3] === (nothing, nothing)
            else
                @test e[3].args == (layout==:mutable ? [2] : (2,))
            end
        end
        @test count(==(:throwing), result.observation)==(fail==:after ? 0 : 1)
        @test count(==(:after), result.observation)==1
    end
    for layout in (:mutable, :typed), transfer in (:return, :break)
        expression = transfer==:return ? :(return 7) : :(break)
        fixture = (
            init = :(events=Any[]),
            body = quote
                function caller()
                    x = 1
                    for i = 1:2
                        identity((x = 2; $expression))
                    end
                    x
                end
                caller()
            end,
            observe = :(copy(events))
        )
        after = AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((refs, info)->push!(events, (refs, info))),
                layout
            )
        )
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:identity), after)];
                call_scope = :complete
            )
        )
        @test result.exception === nothing
        @test result.value == (transfer==:return ? 7 : 2)
        @test result.observation == [(nothing, nothing)]
    end
end

@testset "Reentrant WithArgs frames and shallow typed values" begin
    for layout in (:mutable, :typed)
        fixture = (
            init = :(events=Any[]),
            body = quote
                target(x) = x==0 ? 1 : target(x-1)+1
                target(2)
            end,
            observe = :(copy(events))
        )
        before = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((refs, info)->begin
                    info.args[1]==2 && target(1)
                    nothing
                end),
                layout
            )
        )
        after = AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((refs, info)->push!(events, info.args[1])),
                layout
            )
        )
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:target), before & after)];
                call_scope = :complete
            )
        )
        @test result.exception === nothing
        @test result.value==3
        # The generated callback's target(1) call is not selected by this weave;
        # its recursive target(0) call is an original, selected AST position.
        @test result.observation==[0, 0, 1, 2]
    end
    fixture = (
        init = quote
            value=[1]
            target(x) = x===value && only(x)==2
        end,
        body = Expr(:block, :(target(value))),
        observe = :(copy(value))
    )
    before = @AdviceBeforeWithArgs :typed (jp -> :((refs, info)->(info.args[1][1]=2)))
    result=run_fixture(
        fixture;
        transform = ex->public_weave(
            ex,
            [Aspect(@PointcutCallFunction(:target), before)];
            call_scope = :complete
        )
    )
    @test result.exception===nothing
    @test result.value===true
    @test result.observation==[2]
end

@testset "Metadata failure retains unresolved completion info" begin
    fixture = (
        init = quote
            events = Any[]
            problem = ErrorException("metadata")
            struct Bomb end
            # Override the constructor being tested directly; element stores cannot
            # fail because the Vector element type covers every argument.
            import AspectWeaver
            AspectWeaver.Weaving.mutable_call_args(::Tuple{Bomb}) = throw(problem)
            target(x) = 7
        end,
        body = Expr(:block, :(target(Bomb()))),
        observe = :(copy(events))
    )
    throwing = @AdviceAfterThrowingWithArgs(
        :mutable,
        jp -> :((e, refs, info)->push!(events, (:throwing, e, refs, info)))
    )
    after = @AdviceAfterWithArgs(
        :mutable,
        jp -> :((refs, info)->push!(events, (:after, refs, info)))
    )
    result = run_fixture(
        fixture;
        transform = ex -> public_weave(
            ex,
            [Aspect(@PointcutCallFunction(:target), throwing & after)];
            call_scope = :complete
        )
    )
    @test result.exception === Core.eval(result.scope, :problem)
    @test result.observation[1][3:4] === (nothing, nothing)
    @test result.observation[2] === (:after, nothing, nothing)
end

@testset "Mutable keyword dictionaries preserve types and ownership" begin
    build = AspectWeaver.Weaving.mutable_call_kargs
    for n in (0, 1, 2, 3, 8, 16, 17, 32)
        names = ntuple(i -> Symbol(:key, i), n)
        for values in (ntuple(identity, n), ntuple(i -> isodd(i) ? [i] : string(i), n))
            source = NamedTuple{names}(values)
            kwargs = pairs(source)
            expected = Dict(kwargs)
            first = build(kwargs)
            second = build(kwargs)
            # Calls without keywords share one empty read-only dictionary per type.
            @test typeof(first) === (
                n == 0 ? Base.ImmutableDict{eltype(expected).parameters...} :
                typeof(expected)
            )
            @test first == expected
            @test (first === second) == (n == 0)
            if n > 0
                @test first[names[1]] === values[1]
                delete!(first, names[1])
                @test second == expected
                @test source[names[1]] === values[1]
            end
        end
    end
    source = Dict(:x => 1, :y => 2)
    @test build(source) == source
    @test build(source) !== source
end

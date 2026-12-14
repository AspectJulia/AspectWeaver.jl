# Focused cross-feature contracts: each layout keeps its own public containers.
@testset "Extended WithArgs computed call, splat and keyword order" begin
    for layout in (:mutable, :typed), fail in (false, true)
        init = quote
            events = Any[]
            saved = Any[]
            value = [7]
            problem = ErrorException("iterator")
            struct Positions
                fail::Bool
            end
            Base.IteratorSize(::Type{Positions}) = Base.SizeUnknown()
            Base.iterate(p::Positions) =
                (push!(events, :iterate); p.fail && throw(problem); (value, 1))
            Base.iterate(::Positions, ::Int) = (push!(events, :done); nothing)
            target(x; k = 3) = (push!(events, :body); (x === value, x[1]+k))
            factory() = (push!(events, :callee); target)
            keyword() = (push!(events, :keyword); 5)
        end
        # Both completed and partially evaluated calls must retain native order.
        fixture = (;
            init,
            body = Expr(:block, :(factory()(Positions($fail)...; k = keyword()))),
            observe = :(copy(events))
        )
        noop = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((refs, info)->nothing),
                layout
            )
        )
        compared = compare_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [Aspect(@PointcutXPath("//call[not(@name)]"), noop)];
                call_scope = :complete
            )
        )
        @test compared.transformed.input_unchanged
        @test compared.transformed.exception_type === (fail ? ErrorException : nothing)
        fail || @test compared.transformed.value == (true, 12)
        before = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((refs, info)->begin
                    push!(events, :before)
                    push!(saved, (:before, refs, info))
                    info.args[1][1] = 11
                    if $(layout == :mutable)
                        info.args[1] = [99]
                        info.kargs[:k] = 99
                    end
                end),
                layout
            )
        )
        after = AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((refs, info)->begin
                    push!(events, :after)
                    push!(saved, (:after, refs, info))
                end),
                layout
            )
        )
        throwing = AspectWeaver.Advices(
            after_throwing = AspectWeaver.Weaving.AdviceWithArgs(
                jp -> :((e, refs, info)->begin
                        e === problem || error("exception identity")
                        push!(events, :throwing)
                        push!(saved, (:throwing, refs, info))
                    end),
                layout
            )
        )
        result = run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [Aspect(@PointcutXPath("//call[not(@name)]"), before & throwing & after)];
                call_scope = :complete
            )
        )
        @test result.input_unchanged
        saved = Core.eval(result.scope, :saved)
        if fail
            @test result.exception === Core.eval(result.scope, :problem)
            @test first.(saved) == [:throwing, :after]
            @test all(e -> e[2:3] === (nothing, nothing), saved)
            @test result.observation[(end-1):end] == [:throwing, :after]
        else
            @test result.exception === nothing
            @test result.value == (true, 16) # shallow mutation reaches original; replacement metadata does not.
            @test first.(saved) == [:before, :after]
            @test result.observation[(end-2):end] == [:before, :body, :after]
            b, a = saved[1][3], saved[2][3]
            @test a.args[1] === Core.eval(result.scope, :value)
            @test a.kargs[:k] == 5
            if layout == :mutable
                @test b.args isa Vector && b.kargs isa Dict
                @test b.args !== a.args && b.kargs !== a.kargs
                @test b.args[1] == [99] && b.kargs[:k] == 99
                b.args[1][1] = 101 # saved metadata remains usable after the call.
                @test a.args[1] == [11]
            else
                @test b.args isa Tuple && b.kargs isa NamedTuple
                @test b === a
                b.args[1][1] = 101
                @test a.args[1] == [101]
            end
        end
    end
end

@testset "Extended WithArgs default keywords, exceptions and escaping frames" begin
    for layout in (:mutable, :typed), fail in (false, true)
        fixture = (
            init = quote
                frames = Any[]
                problem = ErrorException("body")
                value = [1]
            end,
            body = quote
                function target(x; k = 4)
                    $(fail) && throw(problem)
                    x[1]+k
                end
                target(value)
            end,
            observe = :(copy(frames))
        )
        before = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:(info->push!(frames, (:before, info))),
                layout
            )
        )
        running = AspectWeaver.Advices(
            after_returning = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((v, info)->push!(frames, (:running, info))),
                layout
            )
        )
        throwing = AspectWeaver.Advices(
            after_throwing = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((e, info)->begin
                    e === problem || error("exception identity")
                    push!(frames, (:throwing, info))
                    $(layout == :mutable) && (info.kargs[:k]=88)
                end),
                layout
            )
        )
        after = AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:(info->push!(frames, (:after, info))),
                layout
            )
        )
        result = run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(
                        @PointcutExecutionFunction(:target),
                        before & running & throwing & after
                    )
                ]
            )
        )
        @test result.input_unchanged
        @test result.exception === (fail ? Core.eval(result.scope, :problem) : nothing)
        fail || @test result.value == 5
        frames = result.observation
        @test first.(frames) == [:before, fail ? :throwing : :running, :after]
        @test all(f->f[2].args[1] === Core.eval(result.scope, :value), frames)
        @test frames[1][2].kargs[:k] == 4
        if layout == :mutable
            @test all(f->f[2].args isa Vector && f[2].kargs isa Dict, frames)
            if fail
                @test frames[2][2].args === frames[3][2].args
                @test frames[2][2].kargs === frames[3][2].kargs
                @test frames[3][2].kargs[:k] == 88
            else
                @test frames[2][2].args !== frames[3][2].args
                @test frames[3][2].kargs[:k] == 4
            end
        else
            @test all(f->f[2].args isa Tuple && f[2].kargs isa NamedTuple, frames)
            @test all(f->f[2] === frames[1][2], frames)
        end
        frames[1][2].args[1][1] = 27
        @test all(f->f[2].args[1][1] == 27, frames)
    end
end

@testset "Extended WithArgs reentry frames and caller local scope" begin
    for layout in (:mutable, :typed)
        fixture = (
            init = quote
                frames = Any[]
            end,
            body = quote
                target(x; k = 1) = x == 0 ? k : target(x-1; k = k+1)+x
                function caller()
                    x = 10
                    # Julia treats bare (x=2) as keyword syntax in this call;
                    # use a block to exercise positional caller-local assignment.
                    answer = target(begin
                        x=2
                    end; k = 3)
                    (answer, x, (() -> x)())
                end
                caller()
            end,
            observe = :(copy(frames))
        )
        before = AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((refs, info)->begin
                    push!(frames, (:before, info))
                    info.args[1] == 2 && target(0; k = 9)
                end),
                layout
            )
        )
        after = AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((refs, info)->push!(frames, (:after, info))),
                layout
            )
        )
        result = run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [Aspect(@PointcutCallFunction(:target), before & after)];
                call_scope = :complete
            )
        )
        @test result.exception === nothing
        @test result.value == (8, 2, 2)
        @test result.input_unchanged
        frames = result.observation
        @test first.(frames) == [:before, :before, :before, :after, :after, :after]
        @test [f[2].args[1] for f in frames] == [2, 1, 0, 0, 1, 2]
        @test [f[2].kargs[:k] for f in frames] == [3, 4, 5, 5, 4, 3]
        if layout == :mutable
            @test length(unique(objectid(f[2].args) for f in frames)) == 6
            frames[1][2].args[1] = 99
            @test frames[end][2].args[1] == 2
        else
            @test frames[1][2] === frames[end][2]
            @test frames[2][2] === frames[end-1][2]
        end
    end
end

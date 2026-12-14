@testset "Assignment mutable containers match the legacy contract" begin
    for update in (false, true), fail in (false, true)
        fixture=(
            init = quote
                events=Any[]
                a=[2]
                problem=ErrorException("setter")
            end,
            body = Expr(:block, update ? :(a[1] += 3) : :(a[1] = 3)),
            observe = :((copy(a), copy(events)))
        )
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((args...)->begin
                    push!(events, (:before, args[1], args[2:end]))
                    push!(args[1], (type = :index, value = 99))
                end),
                :mutable
            )
        )
        around=@AdviceRewrite((jp, ex)->:(
            begin
                $(fail) && throw(problem)
                $ex
            end
        ))
        running=AspectWeaver.Advices(
            after_returning = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((v, args...)->push!(events, (:running, args[1], args[2:end]))),
                :mutable
            )
        )
        throwing=AspectWeaver.Advices(
            after_throwing = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((e, args...)->begin
                    e===problem || error("identity")
                    push!(events, (:throwing, args[1], args[2:end]))
                    push!(args[1], (type = :index, value = 77))
                end),
                :mutable
            )
        )
        after=AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((args...)->push!(events, (:after, args[1], args[2:end]))),
                :mutable
            )
        )
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(@PointcutAssignmentArray(:a), before),
                    Aspect(
                        @PointcutAssignmentArray(:a),
                        before & around & running & throwing & after
                    )
                ]
            )
        )
        @test result.exception===(fail ? Core.eval(result.scope, :problem) : nothing)
        fail || @test result.value==(update ? 5 : 3)
        seen=result.observation[2]
        @test first.(seen)==(
            fail ? [:before, :before, :throwing, :after] :
            [:before, :before, :running, :after]
        )
        @test seen[1][2] !== seen[2][2]
        @test seen[1][2] !== seen[end][2]
        @test seen[2][2] !== seen[end][2]
        @test (seen[3][2] === seen[4][2]) == fail
        @test seen[end][2]==(
            fail ? [(type = :index, value = 1), (type = :index, value = 77)] :
            [(type = :index, value = 1)]
        )
        @test all(e->e[3]==(update ? (3, :+) : (3,)), seen)
    end
end

@testset "Execution layouts retain formal varargs and return conversion" begin
    for layout in (:mutable, :typed), bad in (false, true)
        fixture=(
            init = :(events=Any[]),
            body = quote
                work(x, xs...; k = 3, kwargs...)::Float64 =
                    $(bad) ? "bad" : x+sum(xs)+k+sum(values(kwargs))
                work(2, 4, 5; k = 3, z = 6)
            end,
            observe = :(copy(events))
        )
        before=AspectWeaver.Advices(
            before = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:(info->push!(events, (:before, info))),
                layout
            )
        )
        running=AspectWeaver.Advices(
            after_returning = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((value, info)->push!(events, (:running, value, info))),
                layout
            )
        )
        throwing=AspectWeaver.Advices(
            after_throwing = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:((e, info)->push!(events, (:throwing, e, info))),
                layout
            )
        )
        after=AspectWeaver.Advices(
            after = AspectWeaver.Weaving.AdviceWithArgs(
                jp->:(info->push!(events, (:after, info))),
                layout
            )
        )
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(
                        @PointcutExecutionFunction(:work),
                        before & running & throwing & after
                    )
                ]
            )
        )
        original=run_fixture(fixture)
        @test result.exception_type===original.exception_type
        @test result.value===original.value
        @test first.(result.observation)==[:before, bad ? :throwing : :running, :after]
        for event in result.observation
            info=last(event)
            @test info.args==(layout==:typed ? (2, (4, 5)) : Any[2, (4, 5)])
            @test layout==:typed ? info.kargs.k==3 : info.kargs[:k]==3
            extra=layout==:typed ? info.kargs.kwargs : info.kargs[:kwargs]
            @test (; extra...)===(z = 6,)
        end
        bad || @test result.observation[2][2]===20.0
    end
    fixture=(init = :(events=Any[]), body = quote
        work() = 7
        work()
    end, observe = :(copy(events)))
    typed=@AdviceBeforeWithArgs :typed (jp->:(info->push!(events, info)))
    result=run_fixture(
        fixture;
        transform = ex->public_weave(
            ex,
            [Aspect(@PointcutExecutionFunction(:work), typed)]
        )
    )
    @test result.exception===nothing
    @test result.observation==[(args = (), kargs = NamedTuple())]
end

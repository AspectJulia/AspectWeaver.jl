@testset "WithArgs and NoArg generators run once per advice occurrence" begin
    for layout in (:mutable, :typed),
        failure in (false, true),
        (throwing_args, after_args) in
        ((false, false), (true, false), (false, true), (true, true))

        generated=Symbol[]
        function insertion(kind, label, withargs)
            generator=jp -> begin
                push!(generated, label)
                token=length(generated)
                refs=withargs ? :(args[end-1]) : nothing
                info=withargs ? :(args[end]) : nothing
                :((args...)->push!(events, ($(QuoteNode(label)), $token, $refs, $info)))
            end
            advice=withargs ? (AspectWeaver.Weaving.AdviceWithArgs(generator, layout)) :
                   AspectWeaver.Weaving.AdviceNoArg(generator)
            AspectWeaver.Advices(; kind=>advice)
        end
        around=@AdviceRewrite(
            (jp, ex)->begin
                push!(generated, :around)
                token=length(generated)
                :(
                    begin
                        push!(events, (:around, $token, nothing, nothing))
                        $ex
                    end
                )
            end
        )
        before_a=insertion(:before, :before_a, true)
        before_b=insertion(:before, :before_b, true)
        running=insertion(:after_returning, :running, false)
        throwing=insertion(:after_throwing, :throwing, throwing_args)
        # Register the same advice value twice. These are two occurrences and
        # must each invoke the generator, even though their values are equal.
        after=insertion(:after, :after, after_args)
        fixture=(
            init = quote
                events=Any[]
                problem=ErrorException("argument")
                argument() = $(failure) ? throw(problem) : 2
                target(x) = (push!(events, (:target, 0, nothing, nothing)); x)
            end,
            body = Expr(:block, :(target(argument()))),
            observe = :(copy(events))
        )
        pc=@PointcutCallFunction(:target)
        result=run_fixture(
            fixture;
            transform = ex->public_weave(
                ex,
                [
                    Aspect(pc, before_a & around & running & throwing & after),
                    Aspect(pc, before_b & after)
                ];
                call_scope = :complete
            )
        )
        # Generators run from the highest layer; a Rewrite needs its inner layers first.
        @test generated==[
            :before_a,
            :running,
            :throwing,
            :after,
            :before_b,
            :after,
            :around
        ]
        @test result.exception===(failure ? Core.eval(result.scope, :problem) : nothing)
        @test first.(result.observation)==(
            failure ? [:after, :throwing, :after] :
            [:before_a, :around, :before_b, :target, :after, :running, :after]
        )
        @test getindex.(result.observation, 2)==(
            failure ? [6, 3, 4] : [1, 7, 5, 0, 6, 2, 4]
        )
        for event in result.observation
            hasinfo=event[1] in (:before_a, :before_b) ||
                    (event[1]==:throwing && throwing_args) ||
                    (event[1]==:after && after_args)
            if hasinfo && !failure
                @test event[4].args==(layout==:mutable ? [2] : (2,))
            else
                @test event[3:4]===(nothing, nothing)
            end
        end
    end
end

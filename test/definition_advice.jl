exit_advice(label) =
    @AdviceAfterThrowing(jp -> :(e -> push!(events, ($(QuoteNode(label)), :throwing)))) &
    @AdviceAfter(jp -> :(() -> push!(events, ($(QuoteNode(label)), :after))))

@testset "Assignment exit advice keeps native scope and values" begin
    pc = @PointcutAssignment(:x)
    # Each body is compared against the unwoven program: value, exception type and
    # input immutability. Advice observations are checked separately below.
    for body in (
        :(x = 1),
        :(const x = 1),
        :(global x = 2),
        :((x, y) = (1, 2)),
        :(z = (x = 5)),
        :(
            begin
                function f()
                    x::Int = 1.0
                    x
                end
                f()
            end
        ),
        :(
            begin
                function g()
                    local x = 3
                    x
                end
                g()
            end
        ),
        :(
            begin
                function h()
                    x = 0
                    for i = 1:3
                        x = x+i
                    end
                    x
                end
                h()
            end
        ),
        :(x = error("rhs"))
    )
        compare_fixture(
            (init = :(events = Any[]), body, observe = :(nothing));
            transform = ex -> public_weave(ex, [Aspect(pc, exit_advice(:x))])
        )
    end
    # const and global assignments are not PointcutAssignment occurrences.
    for (body, expected) in (
        (:(x = 1), [(:x, :after)]),
        (:((x, y) = (1, 2)), [(:x, :after)]),
        (:(z = (x = 5)), [(:x, :after)]),
        (:(const x = 1), Any[]),
        (:(x = error("rhs")), [(:x, :throwing), (:x, :after)])
    )
        result = run_fixture(
            (init = :(events = Any[]), body, observe = :(copy(events)));
            transform = ex -> public_weave(ex, [Aspect(pc, exit_advice(:x))])
        )
        @test result.observation == expected
    end
    # Typed information reaches exit advice; composition no longer rejects it.
    info = @AdviceAfterWithArgs(jp -> :((info...) -> push!(events, (:after, info[end]))))
    composite = run_fixture(
        (init = :(events = Any[]), body = :(x = 4), observe = :(copy(events)));
        transform = ex ->
            public_weave(ex, [Aspect(pc | @PointcutCallFunction(:f), info)])
    )
    @test composite.exception === nothing
    @test only(composite.observation)[1] == :after
end

@testset "Struct definitions accept Before and exit advice" begin
    pc = @PointcutStruct(:Point)
    advice =
        @AdviceBefore(jp -> :(() -> push!(events, :before))) &
        @AdviceAfterReturning(jp -> :(v -> push!(events, (:returning, v)))) &
        exit_advice(:point)
    result = run_fixture(
        (init = :(events = Any[]), body = :(
                begin
                    struct Point
                        x::Int
                    end
                    Point(1).x
                end
            ), observe = :(copy(events)));
        transform = ex ->
            public_weave(Expr(:toplevel, ex.args...), [Aspect(pc, advice)])
    )
    @test result.exception === nothing
    @test result.value == 1
    @test result.observation == [:before, (:returning, nothing), (:point, :after)]
    @test_throws ArgumentError Aspect(pc, @AdviceBeforeWithArgs(jp -> :(info -> nothing)))
end

@testset "Struct AfterReturning keeps the value of appended code" begin
    pc = @PointcutStruct(:Box)
    appended = @AdviceAppendBack(_ -> :(
        begin
            push!(events, :append)
            42
        end
    ))
    returning = @AdviceAfterReturning(_ -> :(v -> (push!(events, (:returning, v)); 99)))
    weave_box(aspects) = run_fixture(
        (init = :(events = Any[]), body = :(struct Box end), observe = :(copy(events)));
        transform = ex -> public_weave(Expr(:toplevel, ex), aspects)
    )
    # The hand-written block: the definition, then the appended code once.
    native = run_fixture((
        init = :(events = Any[]),
        body = Expr(:toplevel, :(struct Box end), :(push!(events, :append)), 42),
        observe = :(copy(events))
    ))
    @test native.value === 42
    inner_first = [:append, (:returning, nothing)]
    for (aspects, expected) in (
        ([Aspect(pc, appended)], [:append]),
        ([Aspect(pc, appended & returning)], inner_first),
        # The first Aspect is the outer layer.
        ([Aspect(pc, returning), Aspect(pc, appended)], inner_first),
        ([Aspect(pc, appended), Aspect(pc, returning)], [(:returning, nothing), :append])
    )
        result = weave_box(aspects)
        @test result.exception === nothing
        # The callback's own return value (99) does not replace the result.
        @test result.value === native.value
        @test result.observation == expected
        @test isdefined(result.scope, :Box) && isstructtype(getfield(result.scope, :Box))
    end
    # A failing callback keeps this layer's AfterThrowing then After order, and the
    # appended code still ran once before it.
    failing = @AdviceAfterReturning(_ -> :(v -> error("returning")))
    result = weave_box([Aspect(pc, appended & failing & exit_advice(:box))])
    @test result.exception isa ErrorException
    @test result.exception.msg == "returning"
    @test result.observation == [:append, (:box, :throwing), (:box, :after)]
    result = weave_box([Aspect(pc, exit_advice(:outer)), Aspect(pc, appended & failing)])
    @test result.exception isa ErrorException
    @test result.observation == [:append, (:outer, :throwing), (:outer, :after)]
    # Exit advice of the same layer around a successful callback.
    result = weave_box([Aspect(pc, appended & returning & exit_advice(:box))])
    @test result.exception === nothing
    @test result.value === 42
    @test result.observation == [:append, (:returning, nothing), (:box, :after)]
    # Rewrite code follows the same rule: its value is the value of the whole.
    rewrite = @AdviceRewrite((jp, ex) -> :(
        begin
            $ex
            push!(events, :rewrite)
            7
        end
    ))
    for aspects in
        ([Aspect(pc, rewrite & returning)], [Aspect(pc, returning), Aspect(pc, rewrite)])
        result = weave_box(aspects)
        @test result.exception === nothing
        @test result.value === 7
        @test result.observation == [:rewrite, (:returning, nothing)]
    end
    # Without appended code the value stays the definition value.
    result = weave_box([Aspect(pc, returning)])
    @test result.value === nothing
    @test result.observation == [(:returning, nothing)]
end

@testset "Module definitions accept only Before" begin
    pc = @PointcutModule(:Defined)
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    result = run_fixture(
        (
            init = :(events = Any[]),
            body = Expr(:toplevel, :(module Defined
            value = 7
            end), :(Defined.value)),
            observe = :(copy(events))
        );
        transform = ex -> public_weave(ex, [Aspect(pc, before)])
    )
    @test result.exception === nothing
    @test result.value == 7
    @test result.observation == [:before]
    for advice in (
        @AdviceAfterReturning(jp -> :(v -> nothing)),
        @AdviceAfterThrowing(jp -> :(e -> nothing)),
        @AdviceAfter(jp -> :(() -> nothing))
    )
        err = try
            Aspect(pc, advice)
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("only Before", sprint(showerror, err))
    end
end

@testset "Assignment and reference Around stay rejected with a reason" begin
    advice = @AdviceAround(jp -> :(p -> p()))
    for (body, pc) in
        ((:(x = 1), @PointcutAssignment(:x)), (:(y = a[1]), @PointcutReferenceArray(:a)))
        err = try
            weave(body, [Aspect(pc, advice)])
            nothing
        catch caught
            caught
        end
        @test err isa ArgumentError
        @test occursin("box captured locals", sprint(showerror, err))
    end
end

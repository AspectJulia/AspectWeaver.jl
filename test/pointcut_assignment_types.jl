@testset "Assignment annotation syntax is not runtime type inference" begin
    count(ex, pc) = length(
        AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(ex),
            pc
        )
    )
    for pc in (
        @PointcutAssignment(:x, Int),
        @PCAssign(:x, :Int),
        Pointcut(:assignment; pattern = :x, type = :Int),
        AspectWeaver.Weaving.PointcutAssignment(:x; type = :Int)
    )
        @test pc.type == :Int
        @test count(:(x::Int = 1), pc) == 1
        @test count(:(x = 1), pc) == 0
        @test count(:(x::Int64 = 1), pc) == 0
        @test count(:(x::Base.Int = 1), pc) == 0
        @test count(:(y::Int = 1), pc) == 0
        rebuilt = parse_pointcut(repr(pc))
        @test rebuilt.type == pc.type
        @test AspectWeaver.to_xpath(rebuilt) == AspectWeaver.to_xpath(pc)
    end
    legacy = AspectWeaver.Weaving.PointcutAssignment(:x, "legacy.jl", 17)
    @test legacy.file == "legacy.jl" && legacy.line == 17 && legacy.type === nothing
    @test count(:(x::Int = 1), legacy) == 1
    for invalid in (Int, "Int", 1, true, () -> Int)
        @test_throws ArgumentError Pointcut(:assignment; type = invalid)
        @test_throws ArgumentError AspectWeaver.Weaving.PointcutAssignment(
            :x;
            type = invalid
        )
    end
    tuple_assignment = :((x::Int, y::String) = (1, "s"))
    @test count(tuple_assignment, @PCAssign(:x, Int)) == 1
    @test count(tuple_assignment, @PCAssign(:y, Int)) == 0
    @test count(tuple_assignment, @PCAssign(:y, String)) == 1
    nested = :(((x, y::String), z::Int) = ((1, "s"), 2))
    @test count(nested, @PCAssign(:y, String)) == 1
    @test count(nested, @PCAssign(:y, Int)) == 0
    @test count(:((x::Vector{Int}, y) = ([1], 2)), @PCAssign(:x, Vector{Int})) == 1
    @test count(:(x::Vector{Int} = [1]), @PCAssign(:x, :(Vector{Int}))) == 1
    annotation = Expr(:curly, :Vector, LineNumberNode(1, :ignored), :Int)
    @test count(
        :(x::Vector{Int} = [1]),
        Pointcut(:assignment; pattern = :x, type = annotation)
    ) == 1
    type_events = Symbol[]
    captured = @PCAssign(:x, (push!(type_events, :evaluated); Int))
    @test isempty(type_events)
    @test captured.type isa Expr
    @test isempty(type_events) # constructing/serializing/selecting never evaluates annotation syntax
    # The block keeps its source line, which has no faithful text form.
    @test_throws ArgumentError parse_pointcut(repr(captured))
    curly = @PCAssign(:x, Vector{push!(type_events, :evaluated)})
    @test parse_pointcut(repr(curly)).type == curly.type
    count(:(x = 1), captured)
    @test isempty(type_events)
    before = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    fixture = (
        init = quote
            events=Symbol[]
        end,
        body = quote
            function typed_work()
                x::Int = 2.0
                (x, copy(events))
            end
            typed_work()
        end,
        observe = :(copy(events))
    )
    result = run_fixture(
        fixture;
        transform = ex->public_weave(ex, [Aspect(@PCAssign(:x, Int), before)])
    )
    @test result.exception === nothing
    @test result.value == (2, [:advice])
    @test result.value[1] isa Int
    failed = run_fixture(
        (
            init = fixture.init,
            body = quote
                function typed_failure()
                    x::Int = 2.5
                end
                typed_failure()
            end,
            observe = :(copy(events))
        );
        transform = ex->public_weave(ex, [Aspect(@PCAssign(:x, Int), before)])
    )
    @test failed.exception isa InexactError
    @test failed.observation == [:advice]
end

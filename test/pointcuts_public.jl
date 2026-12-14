@testset "Basic pointcuts through public API" begin
    before = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    fixture(body) = (
        init = quote
            events = Symbol[]
            f(args...; kwargs...) = (push!(events, :call); sum(args))
            foobar(args...) = f(args...)
        end,
        body = Expr(:block, body),
        observe = :(copy(events))
    )

    for pc in (@PointcutCallFunction(:f), @PCCallFunc(:f))
        result = run_fixture(
            fixture(:(f(3)));
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test result.exception === nothing
        @test result.value == 3
        @test result.observation == [:advice, :call]
    end
    for (pc, expression, expected) in (
        (@PointcutCallFunction(:f, 1), :(f(3)), true),
        (@PointcutCallFunction(:f, 2), :(f(3)), false),
        (@PointcutCallFunction(:f, 1), :(f(3; label = 4)), true),
        (@PointcutCallFunction(:f, 1), :(f((3,)...)), false),
        (@PointcutCallFunction(:f), :(foobar(3)), false),
        (@PointcutCallFunction("foo"), :(foobar(3)), true)
    )
        result = run_fixture(
            fixture(expression);
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test result.exception === nothing
        @test result.value == 3
        @test result.observation == (expected ? [:advice, :call] : [:call])
    end
    @test_throws ArgumentError @PointcutCallFunction(:f, -1)
    @test @PointcutAssignment(:x, Int).type == :Int
    for pc in (@PointcutAssignment(:x), @PCAssign(:x))
        @test !isempty(string(pc))
        @test sprint(show, pc) == string(pc)
        @test AspectWeaver.Weaving.debug_marker(pc) ==
              Expr(:meta, :aop, AspectWeaver.Weaving.debug_marker_text(pc))
        result = run_fixture(
            fixture(:(x = 7));
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test result.exception === nothing
        @test result.value == 7
        @test result.observation == [:advice]
    end
    for (pc, expected) in
        ((@PointcutAssignment(:x), false), (@PointcutAssignment("x"), true))
        result = run_fixture(
            fixture(:(xx = 7));
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test result.exception === nothing
        @test result.observation == (expected ? [:advice] : [])
    end
    for pc in (
        @PointcutAssignmentArray(:a),
        @PCAssignArr(:a),
        @PointcutAssignmentStruct(:a),
        @PCAssignStruct(:a)
    )
        @test !isempty(sprint(show, pc))
        @test AspectWeaver.Weaving.debug_marker(pc) ==
              Expr(:meta, :aop, AspectWeaver.Weaving.debug_marker_text(pc))
    end
    # The display is the syntax that parse_pointcut reads, including the captured source location.
    for (pc, kind) in (
        (@PointcutAssignmentArray(:a), "assignment_array"),
        (@PointcutAssignmentStruct(:a), "assignment_struct")
    )
        @test sprint(show, pc) == repr(pc)
        @test startswith(sprint(show, pc), "PC(:$kind; pattern=:a, file=")
    end
end

@testset "Object flag combinations" begin
    has_location(ex, pc) =
        ex == AspectWeaver.Weaving.debug_marker(pc) ||
        ex isa Expr && any(arg -> has_location(arg, pc), ex.args)
    for notbare in (true, false), actual_notbare in (true, false)
        advice = @AdviceNothing()
        pc = @PointcutModule(:M, notbare)
        output = public_weave(
            Expr(:module, actual_notbare, :M, Expr(:block)),
            [Aspect(pc, advice)]
        )
        @test has_location(output, pc) == (notbare == actual_notbare)
    end
    for mutable in (true, false), actual_mutable in (true, false)
        advice = @AdviceNothing()
        pc = @PointcutStruct(:S, mutable)
        output = public_weave(
            Expr(:block, Expr(:struct, actual_mutable, :S, Expr(:block))),
            [Aspect(pc, advice)]
        )
        @test has_location(output, pc) == (mutable == actual_mutable)
    end
    @test AspectWeaver.AspectWeaver.Weaving.to_xpath(@PCModule(:M)) ==
          AspectWeaver.AspectWeaver.Weaving.to_xpath(@PointcutModule(:M))
    @test AspectWeaver.AspectWeaver.Weaving.to_xpath(@PCStruct(:S)) ==
          AspectWeaver.AspectWeaver.Weaving.to_xpath(@PointcutStruct(:S))
end

@testset "Pointcut names are XPath literals" begin
    # Quotes in names must not break or alter the XPath.
    for name in ("a'b", "a\"b", "a'b\"c")
        s = Symbol(name)
        ast = Expr(
            :block,
            Expr(:(=), s, 1),
            Expr(:(=), Expr(:ref, s, 1), 2),
            Expr(:call, s, 1),
            Expr(:module, true, s, Expr(:block))
        )
        index = AspectWeaver.Weaving.structure_index(ast)
        count(pc) = length(
            AspectWeaver.Weaving.selected_occurrences(
                index,
                AspectWeaver.AspectWeaver.Weaving.to_xpath(pc)
            )
        )
        for pattern in (s, name)
            @test count(@PointcutCallFunction(pattern)) == 1
            @test count(@PointcutAssignment(pattern)) == 2
            @test count(@PointcutAssignmentArray(pattern)) == 1
            @test count(@PointcutModule(pattern)) == 1
        end
        # Substring and exact conditions still distinguish other names.
        @test count(@PointcutCallFunction(name * "x")) == 0
        @test count(@PointcutCallFunction(Symbol(name[1:(end-1)]))) == 0
        @test count(@PointcutCallFunction(name[2:end])) == 1
    end
    pointcut_sources = filter(
        endswith(".jl"),
        readdir(joinpath(pkgdir(AspectWeaver), "src", "weaving", "pointcut"); join = true)
    )
    @test !isempty(pointcut_sources)
    @test !any(
        f -> occursin(r"@name='\$|@name=\"\$|contains\(@name, '\$", read(f, String)),
        pointcut_sources
    )
end

@testset "Names outside the XML character range are rejected by the index route" begin
    name = Symbol("a\x01b")
    pc = PC(:call_function; pattern = name)
    @test_throws ArgumentError AspectWeaver.Weaving.to_xpath(pc)
    program = Expr(:block, :($name(x) = x), :($name(1)))
    @test_throws ArgumentError select_joinpoints(program, pc)
    @test_throws ArgumentError preview_weave(program, [Aspect(pc, @AdviceNothing())])
    @test_throws ArgumentError weave(program, [Aspect(pc, @AdviceNothing())])
    @test_throws ArgumentError AspectWeaver.Weaving.to_xpath(
        PC(:call_function; pattern = String([0xff]))
    )
    @test_throws ArgumentError AspectWeaver.Weaving.to_xpath(
        PC(:call_function) & NamePrefix("a\ufffe")
    )
    # Ordinary names, with the characters XML allows, are unaffected.
    @test AspectWeaver.Weaving.to_xpath(
        PC(:call_function; pattern = Symbol("tab\tname"))
    ) isa String
end

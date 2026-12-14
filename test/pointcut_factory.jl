@testset "Pointcut factory covers concrete selectors" begin
    @test PC === Pointcut === AspectWeaver.Pointcut
    cases = (
        (:assignment, (pattern = :x,), @PointcutAssignment(:x)),
        (:assignment_array, (pattern = :a,), @PointcutAssignmentArray(:a)),
        (:assignment_struct, (pattern = :obj,), @PointcutAssignmentStruct(:obj)),
        (:call_function, (pattern = :f, argc = 1), @PointcutCallFunction(:f, 1)),
        (
            :execution_function,
            (pattern = :f, args = [AAny(:x)]),
            @PointcutExecutionFunction(:f, [AAny(:x)])
        ),
        (:execution_do_block, (args = [AAny],), @PointcutExecutionDoBlock([AAny])),
        (:execution_arrow, (args = [],), @PointcutExecutionArrow([])),
        (
            :execution_anonymous_function,
            (args = nothing,),
            @PointcutExecutionAnonymousFunction()
        ),
        (:module, (pattern = :M,), @PointcutModule(:M)),
        (:struct, (pattern = :S,), @PointcutStruct(:S)),
        (:reference, (pattern = :a,), @PointcutReference(:a)),
        (:reference_array, (pattern = :a,), @PointcutReferenceArray(:a)),
        (:reference_struct, (pattern = :obj,), @PointcutReferenceStruct(:obj)),
        (:update_assignment, (pattern = :a, op = :+), @PointcutUpdateAssignment(:a, :+)),
        (:for, (iterc = 2,), @PointcutFor(2)),
        (:generator, (iterc = 1,), @PointcutGenerator(1))
    )
    for (kind, parameters, dedicated) in cases
        pc = Pointcut(kind; parameters..., file = "factory.jl", line = 41)
        @test typeof(pc) === typeof(dedicated)
        @test AspectWeaver.to_xpath(pc) == AspectWeaver.to_xpath(dedicated)
        @test pc.file == "factory.jl"
        @test pc.line == 41
        @test !isempty(sprint(show, pc))
        @test occursin("factory.jl:41", AspectWeaver.Weaving.debug_marker_text(pc))
        defaults = PC(kind; parameters...)
        @test defaults.file == ""
        @test defaults.line == 0
        @test_throws ArgumentError Pointcut(kind; parameters..., unknown = true)
    end
    # The keyword is a valid Julia argument name on both supported runtimes.
    @test Core.eval(@__MODULE__, Meta.parse("Pointcut(:struct; pattern=:S, mutable=true)")).flag
    @test !Pointcut(:struct; pattern = :S).flag
    @test Pointcut(:module; pattern = :M).flag
    @test !Pointcut(:module; pattern = :M, notbare = false).flag
    @test AspectWeaver.to_xpath(Pointcut(:assignment; pattern = :x, type = nothing)) ==
          "//assign[@name='x']"
    @test AspectWeaver.to_xpath(
        Pointcut(:execution_function; pattern = :f, args = [KAAny(:z), KAAny(:a)])
    ) == AspectWeaver.to_xpath(@PointcutExecutionFunction(:f, [KAAny(:a), KAAny(:z)]))
    for kind in (
        :execution_function,
        :execution_do_block,
        :execution_arrow,
        :execution_anonymous_function
    )
        parameters = kind == :execution_function ? (pattern = :f,) : NamedTuple()
        for invalid in (1, :name, [:x], [1], [() -> :invalid])
            @test_throws ArgumentError Pointcut(kind; parameters..., args = invalid)
        end
    end
    xpath = Pointcut(:xpath; xpath = "//call", file = "x.jl", line = 3)
    @test xpath isa AspectWeaver.Weaving.PointcutXPath
    @test (xpath.xpath, xpath.file, xpath.line) == ("//call", "x.jl", 3)
    for make in (
        () -> Pointcut(:xpath),
        () -> Pointcut(:xpath; xpath = :call),
        () -> Pointcut(:xpath; xpath = "//call", pattern = :f),
        () -> Pointcut(:unknown),
        () -> Pointcut(:call_function; pattern = r"f"),
        () -> Pointcut(:assignment; pattern = :x, type = Int),
        () -> Pointcut(:call_function; pattern = :f, args = []),
        () -> Pointcut(:execution_arrow; pattern = :f),
        () -> Pointcut(:module; pattern = :M, mutable = true),
        () -> Pointcut(:struct; pattern = :S, notbare = true),
        () -> Pointcut(:reference; pattern = :a, op = :+),
        () -> Pointcut(:for; pattern = :i),
        () -> Pointcut(:reference; pattern = :a, file = :file)
    )
        @test_throws ArgumentError make()
    end
    for invalid in (-1, true, 1.5, "1")
        @test_throws ArgumentError Pointcut(:call_function; pattern = :f, argc = invalid)
        @test_throws ArgumentError Pointcut(:reference; pattern = :a, line = invalid)
    end
    for invalid in (0, -1, true, 1.5, "1")
        @test_throws ArgumentError Pointcut(:for; iterc = invalid)
        @test_throws ArgumentError @PointcutGenerator(invalid)
    end
    for invalid in (1, nothing, Symbol("true"))
        @test_throws ArgumentError Pointcut(:struct; pattern = :S, mutable = invalid)
        @test_throws ArgumentError Pointcut(:module; pattern = :M, notbare = invalid)
    end
    for invalid in (:foo, Symbol("+="), "+", 1)
        @test_throws ArgumentError Pointcut(:update_assignment; pattern = :x, op = invalid)
        @test_throws ArgumentError @PointcutUpdateAssignment(:x, invalid)
    end
    for head in AspectWeaver.Weaving.UPDATE_ASSIGNMENT_HEADS
        op = Symbol(chop(string(head)))
        pc = Pointcut(:update_assignment; pattern = :x, op = op)
        input = Expr(head, :x, 1)
        index = AspectWeaver.Weaving.structure_index(input)
        @test (op, only(AspectWeaver.Weaving.EzXML.findall("//assign", index.doc))["op"]) ==
              (op, string(op))
        hits = AspectWeaver.Weaving.selected_occurrences(index, AspectWeaver.to_xpath(pc))
        @test (op, length(hits)) == (op, 1)
    end
end

@testset "Dedicated selector XPath" begin
    @test AspectWeaver.to_xpath(@PointcutFor()) == "//for[not(@comprehension)]"
    @test AspectWeaver.to_xpath(@PointcutGenerator()) == "//for[@comprehension]"
    @test AspectWeaver.to_xpath(@PointcutUpdateAssignment(:x)) == "//assign[@name='x'][@op]"
end

@testset "Reference base names and nested occurrences" begin
    count(input, pc) = length(
        AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(input),
            AspectWeaver.to_xpath(pc)
        )
    )
    @test count(:(a[i][j]), Pointcut(:reference; pattern = :a)) == 2
    @test count(:(a[i][j]), @PointcutReferenceArray(:a)) == 1
    @test count(:(a[b[k]]), @PointcutReference("")) == 2
    @test count(:(a[b[k]]), @PointcutReference(:b)) == 1
    @test count(:(obj.field), @PointcutReferenceStruct(:obj)) == 1
    @test count(:(obj.field), @PointcutReferenceStruct(:field)) == 0
    @test count(:(a[i].field), @PointcutReferenceStruct(:a)) == 0
    @test count(:(a[i].field), @PointcutReferenceArray(:a)) == 1
    @test count(:(obj.field[i]), @PointcutReferenceStruct(:obj)) == 2
    @test count(:(foobar[1]), @PointcutReference(:foo)) == 0
    @test count(:(foobar[1]), @PointcutReference("foo")) == 1
    # A computed base has no name: only pattern-less and empty-string selectors match.
    for ex in (:(f().field), :(f()[1]), :((x + y).re), :((a, a)[1]))
        @test count(ex, @PointcutReference(nothing)) == 1
        @test count(ex, @PointcutReference("")) == 1
        @test count(ex, @PointcutReference(:a)) == 0
        @test count(ex, @PointcutReference(:f)) == 0
        @test count(ex, Pointcut(:reference; pattern = NamePrefix(""))) == 0
    end
    @test count(:(f()[1]), @PointcutReferenceArray(nothing)) == 1
    @test count(:(f().a.b), @PointcutReferenceStruct(nothing)) == 2
    @test count(:(f().a = 1), @PointcutAssignmentStruct(nothing)) == 1
    @test count(:(f()[1] += 1), @PointcutUpdateAssignment(nothing, :+)) == 1
    @test count(:(f().a), @PointcutXPath("//ref[@ref='%.a']/call[@name='f']")) == 1
    for ex in (:(Vector{UInt8}[1, 2]), :(T{X}.x), :(_[1]))
        @test count(ex, @PointcutReference(nothing)) == 0
    end
    for name in ("a'b", "a\"b", "a'b\"c"), pattern in (Symbol(name), name)
        s = Symbol(name)
        @test count(Expr(:ref, s, 1), Pointcut(:reference; pattern = pattern)) == 1
        @test count(Expr(:ref, s, 1), Pointcut(:reference_array; pattern = pattern)) == 1
        @test count(
            Expr(:., s, QuoteNode(:field)),
            Pointcut(:reference_struct; pattern = pattern)
        ) == 1
        @test count(Expr(:(+=), s, 1), Pointcut(:update_assignment; pattern = pattern)) == 1
    end
    input = quote
        for i = 1:2, j = 1:3
            i+j
        end
        [i for i = 1:2]
        (i+j for i = 1:2 for j = 1:3)
    end
    @test count(input, @PointcutFor(2)) == 1
    @test count(input, @PointcutFor(1)) == 0
    @test count(input, @PointcutGenerator()) == 3 # two nested clauses are two generator nodes
    @test count(input, @PointcutGenerator(1)) == 3
end

@testset "Dedicated and generic selectors preserve supported weave behavior" begin
    for layout in (:mutable, :typed)
        init = quote
            events=Any[]
            a=[7]
            idx() = (push!(events, :idx); 1)
            rhs() = (push!(events, :rhs); 3)
        end
        for (dedicated, generic, xpath, expression, update, expectedvalue) in (
            (
                @PointcutReferenceArray(:a),
                Pointcut(:reference_array; pattern = :a),
                "//ref[@name='a'][@ref='%[]']",
                :(a[idx()]),
                false,
                7
            ),
            (
                @PointcutUpdateAssignment(:a, :+),
                Pointcut(:update_assignment; pattern = :a, op = :+),
                "//assign[@name='a'][@op='+']",
                :(a[idx()] += rhs()),
                true,
                10
            ),
            (
                @PointcutUpdateAssignment(:a, :&),
                Pointcut(:update_assignment; pattern = :a, op = :&),
                "//assign[@name='a'][@op='&']",
                :(a[idx()] &= rhs()),
                true,
                3
            )
        )
            generator =
                update ? jp -> :((refs, value, op)->push!(events, (:advice, value, op))) :
                jp -> :(refs->push!(events, :advice))
            advice = AspectWeaver.Advices(
                before = AspectWeaver.Weaving.AdviceWithArgs(generator, layout)
            )
            fixture = (;
                init,
                body = Expr(:block, expression),
                observe = :((copy(a), copy(events)))
            )
            results = map((dedicated, generic, @PointcutXPath(xpath))) do pc
                run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, advice)]))
            end
            @test all(
                r ->
                    r.exception === nothing &&
                    r.input_unchanged &&
                    r.value == expectedvalue,
                results
            )
            @test all(
                r ->
                    r.value == first(results).value &&
                    r.observation == first(results).observation,
                results
            )
            @test first(results).observation == (
                update ?
                ([expectedvalue], Any[:idx, :rhs, (:advice, 3, generic.parameter)]) :
                ([7], Any[:idx, :advice])
            )
        end
    end
    for (dedicated, generic, xpath, body, expected) in (
        (
            @PointcutFor(),
            Pointcut(:for),
            "//for[not(@comprehension)]",
            quote
                function work()
                    total=0
                    for i = 1:4
                        i==2 && continue
                        i==4 && break
                        total+=i
                    end
                    total
                end
                work()
            end,
            4
        ),
        (
            @PointcutFor(),
            Pointcut(:for),
            "//for[not(@comprehension)]",
            :(
                for i = 1:0
                    ;error("empty");
                end
            ),
            nothing
        ),
        (
            @PointcutGenerator(),
            Pointcut(:generator),
            "//for[@comprehension]",
            :((g=((push!(events, :body); i*2) for i = 1:2);
            push!(events, :created);
            collect(g))),
            [2, 4]
        )
    )
        before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
        around = @AdviceRewrite((jp, ex) -> ex)
        fixture =
            (init = :(events=Any[]), body = Expr(:block, body), observe = :(copy(events)))
        results = map((dedicated, generic, @PointcutXPath(xpath))) do pc
            run_fixture(
                fixture;
                transform = ex -> public_weave(ex, [Aspect(pc, before & around)])
            )
        end
        @test all(r -> r.exception === nothing && r.value == expected, results)
        @test all(r -> r.observation == first(results).observation, results)
        @test count(==(:before), first(results).observation) == 1
        expected isa Vector &&
            @test first(results).observation == [:before, :created, :body, :body]
    end
    typed = @AdviceBeforeWithArgs(:typed, jp -> :(_ -> nothing))
    @test_throws ArgumentError weave(:(
        for i = 1:2
            ;i;
        end
    ), [Aspect(Pointcut(:for), typed)])
end

@testset "Factory struct selector supports Introduction" begin
    selector = PC(:struct; pattern = :FactoryWidget)
    @test selector isa AspectWeaver.Weaving.PointcutObject
    intro = Introduction(selector, _ -> :(factory_payload(x::FactoryWidget) = x.value))
    input = quote
        struct FactoryWidget
            value::Int
        end
        factory_payload(FactoryWidget(9))
    end
    @test Core.eval(
        Module(gensym(:FactoryIntroduction)),
        weave(input; introductions = [intro])
    ) == 9
end

@testset "Update operator validation retains its finite boundary" begin
    W = AspectWeaver.Weaving
    for text in ("+", "-", "*", "/", "//", "\\", "^", "%", "|", "&", "⊻", "<<", ">>", ">>>")
        op = Symbol(text)
        pc = W.PointcutSelector(:update_assignment, :x, op)
        @test pc.parameter === op
        @test W.to_xpath(pc) == "//assign[@name='x'][@op][@op='$(text)']"
    end
    @test W.PointcutSelector(:update_assignment, nothing).parameter === nothing
    for parameter in (:unknown, Symbol("+="), "+", 1, true)
        @test_throws ArgumentError W.PointcutSelector(:update_assignment, :x, parameter)
    end
    @test_throws ArgumentError W.PointcutSelector(:reference, :x, :+)
end

@testset "Macro call and macro definition pointcuts" begin
    W = AspectWeaver.Weaving
    call = PC(:macro_call; pattern = Symbol("@trace"), file = "m.jl", line = 3)
    definition = PC(:macro_definition; pattern = :trace)
    @test call isa W.PointcutSelector && call.kind == :macro_call
    @test definition isa W.PointcutSelector && definition.kind == :macro_definition
    @test (call.file, call.line, definition.file, definition.line) == ("m.jl", 3, "", 0)
    @test W.to_xpath(call) == "//macrocall[@name='@trace']"
    @test W.to_xpath(definition) == "//macro[@name='trace']"
    @test W.to_xpath(PC(:macro_call)) == "//macrocall[true()]"
    @test W.to_xpath(PC(:macro_definition; pattern = "tr")) ==
          "//macro[contains(@name, 'tr')]"
    for kind in (:macro_call, :macro_definition)
        @test PC(kind) == W.PointcutSelector(kind, nothing)
        @test isnothing(PC(kind).parameter)
        for make in (
            () -> PC(kind; op = :+),
            () -> PC(kind; iterc = 1),
            () -> PC(kind; pattern = 1),
            () -> PC(kind; pattern = r"t"),
            () -> W.PointcutSelector(kind, :x, :+),
            () -> W.PointcutSelector(kind, :x, 1)
        )
            @test_throws ArgumentError make()
        end
    end
    # The kind's families keep Around composition provably outside call/execution.
    @test W.pointcut_families(call) == Set((:macrocall,))
    @test W.pointcut_families(definition) == Set((:macro,))

    code = quote
        macro trace(ex)
            esc(ex)
        end
        module Helpers
        macro trace(ex)
            esc(ex)
        end
        end
        f(x) = x + 1
        @trace f(1)
        Helpers.@trace f(2)
        @trace(map(x -> f(x), [3]))
        @trace([4]) do x
            f(x)
        end
        @. f([5])
        f(6)
    end
    ids(pc; options...) =
        [o.id for o in select_joinpoints(code, pc; options...).occurrences]
    xpath(pc) = PC(:xpath; xpath = W.to_xpath(pc))
    calls = PC(:call_function; pattern = :f)
    escs = PC(:call_function; pattern = :esc)
    cases = (
        (call, 3),
        # A qualified name is written as Julia prints it, and is not stripped.
        (PC(:macro_call; pattern = Symbol("Helpers.var\"@trace\"")), 1),
        (PC(:macro_call; pattern = Symbol("Helpers.@trace")), 0),
        (PC(:macro_call; pattern = "@trace"), 4),
        (PC(:macro_call; pattern = :trace), 0),
        (PC(:macro_call; pattern = Symbol("@__dot__")), 1),
        (PC(:macro_call), 5),
        (definition, 2),
        (PC(:macro_definition; pattern = Symbol("@trace")), 0),
        (PC(:macro_definition), 2),
        (calls & Within(call), 3),
        (calls & Within(PC(:macro_call; pattern = "@trace")), 4),
        (escs & Within(definition), 2),
        (Except(calls, calls & Within(PC(:macro_call))), 1),
        (call | definition, 5),
        (call & Within(PC(:module; pattern = :Helpers)), 0)
    )
    for (pc, count) in cases
        selected = ids(pc)
        @test (repr(pc), length(selected)) == (repr(pc), count)
        # Both kinds select only through the XML index, as their XPath does.
        aspects = [Aspect(pc, @AdviceNothing())]
        @test isnothing(W.walk_plan(aspects))
        @test selected == ids(xpath(pc))
        @test parse_pointcut(repr(pc)) == pc
        @test repr(parse_pointcut(repr(pc))) == repr(pc)
    end
    # The preprocessed `@.` is not left to select.
    @test isempty(
        ids(PC(:macro_call; pattern = Symbol("@__dot__")); expand_dot_macro = true)
    )
    @test length(ids(PC(:macro_call); expand_dot_macro = true)) == 4
    # Existing kinds keep the walk route.
    @test !isnothing(W.walk_plan([Aspect(PC(:reference; pattern = :x), @AdviceNothing())]))
    @test !isnothing(W.walk_plan([Aspect(calls & Within(calls), @AdviceNothing())]))

    @test repr(call) == "PC(:macro_call; pattern=Symbol(\"@trace\"), file=\"m.jl\", line=3)"
    @test repr(definition) == "PC(:macro_definition; pattern=:trace, file=\"\", line=0)"
    @test parse_pointcut("PC(:macro_call; pattern=Symbol(\"Helpers.@trace\"))") ==
          PC(:macro_call; pattern = Symbol("Helpers.@trace"))

    # Advice applies as it does to the same XPath.
    program = quote
        macro other(ex)
            esc(ex)
        end
        @trace 1 + 1
        @trace([2]) do x
            x
        end
        copy(hits)
    end
    function run(output)
        scope = Module(gensym(:MacroPointcut))
        Core.eval(scope, :(hits = Symbol[]))
        Core.eval(scope, :(macro trace(ex...)
            esc(Expr(:block, ex...))
        end))
        Core.eval(scope, output)
    end
    outcome(pc, advice) =
        try
            (:ok, run(weave(program, [Aspect(pc, advice)])))
        catch err
            err isa LoadError && (err = err.error)
            (
                :error,
                typeof(err),
                replace(sprint(showerror, err), r"MacroPointcut#\d+" => "")
            )
        end
    before = @AdviceBefore(jp -> :(() -> push!(hits, :before)))
    after = @AdviceAfter(jp -> :(() -> push!(hits, :after)))
    around = @AdviceAround(jp -> :(proceed -> (push!(hits, :around); proceed())))
    with_args = @AdviceBeforeWithArgs(jp -> :(info -> push!(hits, :args)))
    @test outcome(call, before) == (:ok, [:before, :before])
    @test outcome(PC(:macro_definition; pattern = :other), before) == (:ok, [:before])
    @test outcome(call, after) == (:ok, [:after, :after])
    # Around and WithArgs keep the existing rejection of macro call joinpoints.
    @test outcome(call, around)[1:2] == (:error, ArgumentError)
    @test outcome(call, with_args)[1:2] == (:error, ArgumentError)
    for pc in (
            call,
            PC(:macro_definition; pattern = :other),
            PC(:call_function; pattern = :+) & Within(call)
        ),
        advice in (before, after, around, with_args)

        @test outcome(pc, advice) == outcome(xpath(pc), advice)
    end
    # The explanation reproduces the selection of both kinds.
    context = prepare_inspection_context(code)
    for pc in (call, definition, PC(:macro_call))
        explanation = explain_selection(context, pc)
        @test explanation.selected_count == length(ids(pc))
        @test all(o -> o.explained, explanation.occurrences)
    end
end

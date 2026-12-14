# Focused regressions for parser macro bindings and snapshot inspection.
struct InspectionProbePointcut <: AspectWeaver.Pointcut
    exception::Exception
end
AspectWeaver.to_xpath(pc::InspectionProbePointcut) = throw(pc.exception)

@testset "GlobalRef macro heads preserve documentation and bindings" begin
    AJ = AspectWeaver
    input = Meta.parseall(
        "\"retained documentation\"\nf(x) = identity(x)";
        filename = "documented.jl"
    )
    saved = deepcopy(input)
    pc = PC(:execution_function)
    @test length(select_joinpoints(input, pc).occurrences) == 1
    aspect = Aspect(pc, @AdviceBefore(_ -> :(() -> nothing)))
    output = weave(input, [aspect])
    scope = Module(gensym(:Documented))
    Core.eval(scope, output)
    @test Core.eval(scope, :(f(7))) == 7
    documentation = Core.eval(
        scope,
        Expr(:macrocall, GlobalRef(Core, Symbol("@doc")), LineNumberNode(1), :f)
    )
    @test occursin("retained documentation", string(documentation))
    @test input == saved

    foreign_a = Module(gensym(:MacroA))
    foreign_b = Module(gensym(:MacroB))
    Core.eval(foreign_a, :(macro mark(x)
        ;Expr(:call, :+, esc(x), 10);
    end))
    Core.eval(foreign_b, :(macro mark(x)
        ;Expr(:call, :+, esc(x), 20);
    end))
    line = LineNumberNode(1, :foreign)
    macrocall(owner) =
        Expr(:macrocall, GlobalRef(owner, Symbol("@mark")), line, :(identity(1)))
    input = Expr(:block, macrocall(foreign_a), macrocall(foreign_b))
    saved = deepcopy(input)
    selected = select_joinpoints(input, @PointcutXPath("//macrocall"))
    @test length(selected.occurrences) == 2
    @test selected.occurrences[1].path != selected.occurrences[2].path
    output = weave(
        input,
        [
            Aspect(
                PC(:call_function; pattern = :identity),
                @AdviceBefore(_ -> :(() -> nothing))
            )
        ]
    )
    @test Core.eval(Module(gensym(:ForeignEval)), Expr(:tuple, output.args...)) == (11, 21)
    @test input == saved
    @test AJ.extract(macrocall(foreign_a)).name === GlobalRef(foreign_a, Symbol("@mark"))

    ordinary = Meta.parseall("@mark identity(1)\nA.@mark identity(2)")
    @test length(select_joinpoints(ordinary, @PointcutXPath("//macrocall")).occurrences) ==
          2
    qualified_scope = Module(gensym(:QualifiedForeign))
    Core.eval(qualified_scope, :(const A = $foreign_a))
    Core.eval(qualified_scope, :(const B = $foreign_b))
    qualified = Meta.parseall("A.@mark identity(1)\nB.@mark identity(1)")
    qualified_output = weave(qualified, [aspect])
    @test Core.eval(qualified_scope, Expr(:tuple, qualified_output.args...)) == (11, 21)
    Core.eval(qualified_scope, :(macro mark(x)
        ;Expr(:call, :+, esc(x), 30);
    end))
    @test Core.eval(qualified_scope, weave(:(@mark identity(1)), [aspect])) == 31
    quoted =
        Expr(:block, Expr(:quote, macrocall(foreign_a)), Expr(:inert, macrocall(foreign_b)))
    @test isempty(select_joinpoints(quoted, @PointcutXPath("//macrocall")).occurrences)
end

@testset "Partial support retains stages and independent selector results" begin
    good = PC(:call_function; pattern = :identity)
    bad = @PointcutXPath("//*[")
    input = :(identity(1))
    report = inspect_support(input, [good, bad, good])
    @test report.preparation.status == report.indexing.status == :success
    @test getproperty.(getproperty.(report.selections, :stage), :status) ==
          [:success, :error, :success]
    @test length(report.selections[1].result.occurrences) ==
          length(report.selections[3].result.occurrences) ==
          1
    @test report.selections[2].result === nothing
    failure = report.selections[2].stage.failure
    @test failure.stage == :selection && failure.selector_index == 2
    @test failure.exception_type == AspectWeaver.Weaving.EzXML.XMLError &&
          !isempty(failure.message)
    @test failure.location === nothing
    @test isempty(report.diagnostics)
    @test_throws ArgumentError inspect_support(input, [good, 1])
    @test isempty(inspect_support(input, AspectWeaver.Pointcut[]).selections)

    missing = Expr(:call, :include, "missing-support-input-file.jl")
    failed = inspect_support(missing, [good, bad])
    @test failed.preparation.status == :error && failed.indexing.status == :not_run
    @test failed.preparation.failure.stage == :preparation
    @test failed.prepared_input === nothing
    @test all(s -> s.stage.status == :not_run && s.result === nothing, failed.selections)
    @test length(failed.selections) == 2

    malformed = Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(identity(1)))
    tolerant = inspect_support(malformed, [good])
    @test tolerant.indexing.status == :success
    @test only(tolerant.diagnostics).kind == :unsupported
    @test length(only(tolerant.selections).result.occurrences) == 1
    strict = inspect_support(malformed, [good, bad]; strict = true)
    @test strict.preparation.status == :success && strict.indexing.status == :error
    @test strict.prepared_input isa Expr
    @test strict.indexing.failure.location isa JoinPointLocation
    @test length(strict.selections) == 2
    @test all(s -> s.stage.status == :not_run && s.result === nothing, strict.selections)
    unexpected =
        inspect_support(Expr(:macrocall, 1, LineNumberNode(1), :(identity(1))), [good])
    @test unexpected.indexing.status == :error
    @test unexpected.indexing.failure.exception_type == MethodError
    @test isempty(unexpected.diagnostics)
    @test unexpected.prepared_input isa Expr
    @test only(unexpected.selections).result === nothing
    earlier_issue = Expr(
        :block,
        malformed.args[1],
        Expr(:macrocall, 1, LineNumberNode(2), :(identity(1)))
    )
    unrelated = inspect_support(earlier_issue, [good]; strict = false)
    @test unrelated.indexing.status == :error
    @test only(unrelated.diagnostics).kind == :unsupported
    @test unrelated.indexing.failure.location === nothing
    errorpc = InspectionProbePointcut(ErrorException("independent unexpected failure"))
    result = inspect_support(input, [errorpc, good])
    @test result.selections[1].stage.failure.exception_type == ErrorException
    @test occursin(
        "independent unexpected failure",
        result.selections[1].stage.failure.message
    )
    @test result.selections[2].stage.status == :success
    for exception in (InterruptException(), OutOfMemoryError(), StackOverflowError())
        @test_throws typeof(exception) inspect_support(
            input,
            [InspectionProbePointcut(exception)]
        )
    end
    # Neither support inspection nor selection evaluates the program body.
    @test inspect_support(:(error("body must not run")), [good]).indexing.status == :success
end

@testset "Prepared inspection snapshot isolation and real reuse" begin
    AJ = AspectWeaver
    pc = PC(:call_function; pattern = :identity)
    shared = :(identity(1))
    input = Expr(:block, shared, shared)
    saved = deepcopy(input)
    context = prepare_inspection_context(input)
    document = getfield(context, :_index).doc
    result = select_joinpoints(context, pc)
    @test getproperty.(result.occurrences, :path) ==
          getproperty.(select_joinpoints(input, pc).occurrences, :path)
    @test length(result.occurrences) == 2
    @test length(getfield(context, :_queries)) == 1
    @test result.selection_input.args[1] == result.selection_input.args[2]
    empty!(result.selection_input.args)
    empty!(result.occurrences[1].location.attributes)
    empty!(context.selection_input.args)
    empty!(context.rawinput.args)
    empty!(context.diagnostics)
    @test length(select_joinpoints(context, pc).occurrences) == 2
    @test getfield(context, :_index).doc === document
    @test length(getfield(context, :_queries)) == 1
    @test input == saved
    @test_throws ArgumentError context._index
    @test_throws MethodError select_joinpoints(context, pc; strict = false)
    @test_throws MethodError preview_weave(context; dir = pwd())
    @test_throws MethodError preview_weave(context; strict = false)
    @test_throws ArgumentError preview_weave(context; config = AspConfig(strict = false))
    snapshot = inspect_aspects(Aspect[]; config = AspConfig(strict = false))
    @test_throws ArgumentError preview_weave(context, snapshot)

    aspects = [Aspect(pc, @AdviceNothing())]
    ordinary = preview_weave(input, aspects; sym_prefix = :stable)
    cached = preview_weave(context, aspects; sym_prefix = :stable)
    @test cached.after == ordinary.after
    @test cached.selection_input == ordinary.selection_input
    @test cached.summary == ordinary.summary
    @test getproperty.(cached.selections, :aspect_index) ==
          getproperty.(ordinary.selections, :aspect_index)
    for ast in (cached.rawinput, cached.before, cached.selection_input, cached.after)
        empty!(ast.args)
    end
    empty!(cached.diagnostics)
    empty!(cached.selections)
    @test preview_weave(context, aspects; sym_prefix = :stable).after == ordinary.after
    @test preview_weave(context, inspect_aspects(aspects; sym_prefix = :stable)).after ==
          ordinary.after

    # A raw Module literal is kept, not copied, as the ordinary API keeps it.
    owner = Module(gensym(:SnapshotModule))
    raw_module = Expr(:call, :identity, owner)
    @test length(select_joinpoints(raw_module, pc).occurrences) == 1
    @test preview_weave(raw_module, aspects).summary.selected_count == 1
    raw_context = prepare_inspection_context(raw_module)
    @test raw_context.rawinput.args[2] === owner
    @test raw_context.rawinput !== raw_module
    @test inspect_support(raw_module, [pc]).preparation.status == :success
    embedded = Expr(:block, Expr(:call, GlobalRef(Base, :identity), 1), :(identity(2)))
    embedded_context = prepare_inspection_context(embedded)
    @test embedded_context.rawinput.args[1].args[1].mod === Base
    @test embedded_context.selection_input.args[1].args[1] === embedded.args[1].args[1]
    count = Ref(0)
    mutator = Aspect(pc, @AdviceBefore(jp -> begin
        count[] += 1
        empty!(jp.original_full_expr.args)
        :(() -> nothing)
    end))
    # A generator mutating its private syntax must not alter future selections.
    preview_weave(context, [mutator])
    @test count[] == 2
    @test length(select_joinpoints(context, pc).occurrences) == 2
    @test preview_weave(context, aspects; sym_prefix = :stable).after == ordinary.after

    malformed = Expr(:block, Expr(:function, :unsupported, Expr(:block)), :(identity(1)))
    tolerant = prepare_inspection_context(malformed; strict = false)
    diagnostic = only(tolerant.diagnostics)
    empty!(diagnostic.locations)
    empty!(only(select_joinpoints(tolerant, pc).diagnostics).locations)
    preview = preview_weave(tolerant, aspects)
    @test getproperty.(preview.diagnostics, :kind) == [:unsupported, :matched]
    @test preview.summary.selected_count == preview.summary.applied_count == 1
    @test preview.summary.issue_count == 1
    issue = only(filter(record -> record.kind == :unsupported, preview.diagnostics))
    @test length(issue.locations) == 1
    empty!(issue.locations)
    @test length(only(tolerant.diagnostics).locations) == 1

    mktempdir() do directory
        path = joinpath(directory, "included.jl")
        write(path, "identity(1)")
        source = :(include("included.jl"))
        context = prepare_inspection_context(source; dir = directory)
        @test context.rawinput == source
        write(path, "identity(1); identity(2)")
        empty!(source.args)
        @test context.rawinput == :(include("included.jl"))
        @test length(select_joinpoints(context, pc).occurrences) == 1
        @test length(
            select_joinpoints(:(include("included.jl")), pc; dir = directory).occurrences
        ) == 2
        @test preview_weave(context, aspects).summary.selected_count == 1
    end
end

@testset "Snapshot introductions preserve order and fresh selection" begin
    events = Symbol[]
    first = Introduction(
        PC(:struct; pattern = :SnapshotWidget),
        _ -> begin
            push!(events, :first)
            :(payload(x::SnapshotWidget) = identity(x.value))
        end
    )
    second = Introduction(
        PC(:struct; pattern = :SnapshotWidget),
        _ -> begin
            push!(events, :second)
            :(other(x::SnapshotWidget) = identity(x.value + 1))
        end
    )
    aspect = Aspect(
        PC(:call_function; pattern = :identity),
        @AdviceBefore(_ -> begin
            push!(events, :advice)
            :(() -> nothing)
        end)
    )
    context = prepare_inspection_context(:(struct SnapshotWidget
        ;value::Int;
    end))
    for i = 1:2
        empty!(events)
        preview = preview_weave(context, [aspect]; introductions = [first, second])
        @test events == [:first, :second, :advice, :advice]
        @test preview.summary.selected_count == preview.summary.applied_count == 2
        @test length(only(preview.selections).occurrences) == 2
        @test occursin("payload", string(preview.selection_input))
        @test !occursin("payload", string(context.selection_input))
        scope = Module(gensym(:SnapshotIntroduced))
        Core.eval(scope, preview.after)
        @test Core.eval(scope, :(payload(SnapshotWidget(3)))) == 3
        @test Core.eval(scope, :(other(SnapshotWidget(3)))) == 4
    end
end

@testset "Macro joinpoints preserve expansion and runtime semantics" begin
    owner = Module(gensym(:MacroOwner))
    Core.eval(owner, quote
        const expansions = Ref(0)
        macro mark(value)
            expansions[] += 1
            Expr(:call, :+, esc(value), 10)
        end
    end)
    expansions = Core.eval(owner, :expansions)
    heads = (
        Symbol("@mark"),
        Expr(:., :Macros, QuoteNode(Symbol("@mark"))),
        GlobalRef(owner, Symbol("@mark"))
    )
    pc = @PointcutXPath("//macrocall")
    config = AspConfig(preserve_linenumbernodes = true)
    for head in heads
        input = Expr(
            :macrocall,
            head,
            LineNumberNode(7, :macro_fixture),
            :(
                begin
                    push!(events, :operand)
                    2
                end
            )
        )
        saved = deepcopy(input)
        expected = Ref(saved)
        generated = Ref(0)
        inspect = jp -> begin
            generated[] += 1
            @test jp isa AspectWeaver.JoinPointDefault
            @test jp.original_full_expr == expected[]
            :(() -> push!(events, :before))
        end
        advice =
            @AdviceBefore(inspect) &
            @AdviceAfterReturning(_ -> :(value -> push!(events, (:returned, value)))) &
            @AdviceAfterThrowing(_ -> :(err -> push!(events, :thrown))) &
            @AdviceAfter(_ -> :(() -> push!(events, :after)))
        expansions[] = 0
        output = weave(input, [Aspect(pc, advice)]; config)
        @test expansions[] == 0
        @test generated[] == 1
        scope = Module(gensym(:MacroScope))
        Core.eval(scope, quote
            const Macros = $owner
            using .Macros: @mark
            const events = Any[]
        end)
        @test Core.eval(scope, output) == 12
        @test Core.eval(scope, :(copy(events))) ==
              [:before, :operand, (:returned, 12), :after]
        @test expansions[] == 1
        @test input == saved

        failure = deepcopy(input)
        failure.args[end] = :(error("macro operand failure"))
        events = Core.eval(scope, :events)
        empty!(events)
        expected[] = deepcopy(failure)
        output = weave(failure, [Aspect(pc, advice)]; config)
        exception = try
            Core.eval(scope, output)
            nothing
        catch err
            err
        end
        @test exception isa ErrorException
        @test sprint(showerror, exception) == "macro operand failure"
        @test events == [:before, :thrown, :after]

        expansions[] = 0
        rewritten = weave(input, [Aspect(pc, @AdviceRewrite((jp, original) -> quote
            99
        end))]; config)
        @test Core.eval(scope, rewritten) == 99
        @test expansions[] == 0
        @test_throws ArgumentError weave(
            input,
            [Aspect(pc, @AdviceAround(_ -> :(p -> p())))]
        )
        @test_throws ArgumentError weave(
            input,
            [Aspect(pc, @AdviceBeforeWithArgs(_ -> :(info -> nothing)))]
        )
        @test input == saved
    end
end

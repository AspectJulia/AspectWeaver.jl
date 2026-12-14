@testset "Finite pointcut conditions and all-name factory" begin
    # Explicit matrix for every canonical factory family (including syntax/loop families).
    families = (
        :assignment,
        :assignment_array,
        :assignment_struct,
        :call_function,
        :execution_function,
        :execution_do_block,
        :execution_arrow,
        :execution_anonymous_function,
        :module,
        :struct,
        :reference,
        :reference_array,
        :reference_struct,
        :update_assignment,
        :for,
        :generator
    )
    for kind in families
        pc = PC(kind)
        @test pc isa Pointcut
        @test !isempty(AspectWeaver.to_xpath(pc))
        @test pc.file == "" && pc.line == 0
        @test_throws ArgumentError PC(kind; unknown = true)
    end
    @test PC(:module).flag
    @test !PC(:struct).flag
    hits(ex, pc) = AspectWeaver.Weaving.selected_occurrences(
        AspectWeaver.Weaving.structure_index(ex),
        pc
    )
    calls = PC(:call_function)
    input = quote
        load_item(1)
        unload_item(2)
        (get_callable())(3)
        function named(x)
            x
        end
        f = x -> x
    end
    @test length(hits(input, calls)) == 4
    @test length(hits(input, calls & NamePrefix("load_"))) == 1
    @test length(hits(input, calls & NamePrefix(""))) == 3 # nameless computed call excluded
    @test length(hits(input, PC(:execution_function))) == 1
    @test length(hits(input, PC(:execution_arrow))) == 1
    @test AspectWeaver.to_xpath(
        PC(:call_function; pattern = NamePrefix("load_"), argc = 1)
    ) == AspectWeaver.to_xpath(PC(:call_function; argc = 1) & NamePrefix("load_"))
    @test length(hits(:(load_item(1)), PC(:call_function; pattern = :load))) == 0
    @test length(hits(:(load_item(1)), PC(:call_function; pattern = "load"))) == 1
    @test calls & calls isa IntersectionPointcut
    @test_throws MethodError NamePrefix("x") & calls
    @test !(NamePrefix("x") isa Pointcut)
    pc = calls & NamePrefix("load_") & Tagged(:tracked) & Within(PC(:module))
    @test pc.base === calls
    @test length(pc.conditions) == 3
    @test pc.conditions isa Tuple
    @test !ismutable(pc)
    @test_throws Exception setfield!(pc, :base, PC(:struct))
    @test_throws ArgumentError FilteredPointcut(pc, (Tagged(:tracked),))
    @test_throws ArgumentError FilteredPointcut(calls, (:invalid,))
    for path in ((), (:App, "Storage"), (Symbol(""),), [:App], :App)
        @test_throws ArgumentError ModulePath(path)
        @test_throws ArgumentError WithinModule(path)
    end
    for tag in (Symbol(""), Symbol("two tags"), Symbol("a\tb"), Symbol("a\nb"))
        @test_throws ArgumentError Tagged(tag)
    end
    @test_throws ArgumentError calls & ModulePath((:App,))
end

@testset "Within evaluates every scope at the input document" begin
    AJ = AspectWeaver
    source = quote
        module App
        @attr tracked function work()
            load_one(1)
            function nested()
                load_two(2)
            end
            nested()
        end
        load_outer(3)
        end
        module Other
        load_other(4)
        end
    end
    prepared = AJ.Weaving.pre_weave(pwd(), true)(source)
    index = AJ.Weaving.structure_index(prepared)
    calls = PC(:call_function) & NamePrefix("load_")
    relative = @PointcutXPath("./joinpoint/module[@name='App']")
    absolute = @PointcutXPath("/joinpoint/module[@name='App']")
    union_scope = @PointcutXPath(
        "(./joinpoint/module[@name='App'] | ./joinpoint/module[@name='Other'])"
    )
    positions(pc) = first.(AJ.Weaving.selected_occurrences(index, pc))
    @test length(positions(calls & Within(relative))) == 3
    @test positions(calls & Within(relative)) == positions(calls & Within(absolute))
    @test length(positions(calls & Within(union_scope))) == 4
    @test isempty(positions(relative & Within(relative)))
    @test length(positions(PC(:execution_function) & Within(relative))) == 2
    filtered_scope =
        @PointcutXPath("./joinpoint/module/function[@name='work']") & Tagged(:tracked) &
        Within(relative)
    @test length(positions(calls & Within(filtered_scope))) == 2
    xpath_calls = @PointcutXPath(".//call") & NamePrefix("load_") & Within(relative)
    @test positions(xpath_calls) == positions(calls & Within(relative))
    finite = calls & Within(PC(:module; pattern = :App))
    @test positions(finite) ==
          first.(AJ.Weaving.selected_occurrences(index, AJ.to_xpath(finite)))
    for pc in (
        calls & Within(relative),
        calls & Within(absolute),
        calls & Within(union_scope),
        calls & Within(filtered_scope),
        PC(:for) & Within(calls & Within(relative))
    )
        error = try
            AJ.to_xpath(pc)
            nothing
        catch err
            err
        end
        @test error isa ArgumentError
        @test occursin("weave supports", sprint(showerror, error))
    end
    # A relative ./joinpoint/... scope evaluated in each ancestor's context selects nothing.
    old_xpath = "(//call[starts-with(@name,'load_')])[ancestor::*[count(. | (./joinpoint/module[@name='App'])) = count((./joinpoint/module[@name='App']))]]"
    @test isempty(AJ.Weaving.selected_occurrences(index, old_xpath))
    queries = Dict{Any, Vector{AJ.Weaving.EzXML.Node}}()
    pc = calls & Within(relative)
    nodes = AJ.Weaving.selected_nodes!(index, pc, queries)
    count_queries = length(queries)
    @test AJ.Weaving.selected_nodes!(index, pc, queries) === nodes
    @test length(queries) == count_queries
    @test length(AJ.Weaving.selected_occurrences(index, pc, queries)) == 3
    @test isempty(
        AJ.Weaving.selected_occurrences(AJ.Weaving.structure_index(:(module Other
        ;load_one(1);
        end)), pc)
    )

    # Two sibling XML calls can have the same AST position, but neither encloses the other.
    aliasindex = AJ.Weaving.structure_index(:(1 |> identity))
    pipe = @PointcutXPath("./joinpoint/call[@name='|>']")
    identitycall = PC(:call_function; pattern = :identity)
    @test first.(AJ.Weaving.selected_occurrences(aliasindex, pipe)) ==
          first.(AJ.Weaving.selected_occurrences(aliasindex, identitycall))
    @test only(AJ.Weaving.selected_nodes!(aliasindex, pipe, Dict()))["_ajid"] !=
          only(AJ.Weaving.selected_nodes!(aliasindex, identitycall, Dict()))["_ajid"]
    @test isempty(AJ.Weaving.selected_occurrences(aliasindex, identitycall & Within(pipe)))
    @test isempty(AJ.Weaving.selected_occurrences(aliasindex, pipe & Within(identitycall)))
end

@testset "Within rejects non-joinpoint scopes consistently" begin
    AJ = AspectWeaver
    index = AJ.Weaving.structure_index(:(module App
    ;identity(1);
    end))
    module_node = only(AJ.Weaving.EzXML.findall("//module", index.doc))
    AJ.Weaving.EzXML.link!(module_node, AJ.Weaving.EzXML.TextNode("payload"))
    for xpath in ("//module/@name", "//module/text()", "./joinpoint", "/")
        scope = AJ.Weaving.PointcutXPath(xpath, "scope.jl", 12)
        @test_throws ArgumentError AJ.Weaving.selected_occurrences(index, xpath)
        for base in (PC(:call_function), PC(:call_function; pattern = :no_candidate))
            @test_throws ArgumentError AJ.Weaving.selected_occurrences(
                index,
                base & Within(scope)
            )
        end
    end
    @test_throws ArgumentError weave(
        :(module App
        ;identity(1);
        end),
        [
            Aspect(
                PC(:call_function) & Within(@PointcutXPath("//module/@name")),
                @AdviceNothing()
            )
        ]
    )
end

@testset "Relative Within scopes weave and introduce through the shared boundary" begin
    relative = @PointcutXPath("./joinpoint/module[@name='App']")
    selector = PC(:call_function; pattern = :load_item) & Within(relative)
    seen = Any[]
    before = @AdviceBefore(jp -> begin
        push!(seen, jp.pointcut)
        :(() -> push!(events, :hit))
    end)
    input = quote
        module App
        events=Symbol[]
        load_item(x) = x
        work() = load_item(1)
        work()
        end
        copy(App.events)
    end
    for _ = 1:2
        saved = deepcopy(input)
        records = WeaveDiagnostic[]
        output = weave(input, [Aspect(selector, before)]; diagnostics = records)
        @test Core.eval(Module(gensym(:RelativeWithin)), output) == [:hit]
        @test only(records).selected_count == only(records).applied_count == 1
        @test input == saved
    end
    @test length(seen) == 2
    @test all(x -> x === selector, seen)
    transform = AspectWeaver.Weaving.weaver([Aspect(selector, @AdviceNothing())])
    app = :(module App
    ;load_item(1);
    end)
    other = :(module Other
    ;load_item(1);
    end)
    @test transform(app) != app
    @test transform(other) == other
    @test transform(app) != app

    original = quote
        module App
        @attr tracked struct Widget
            value::Int
        end
        end
        module Other
        @attr tracked struct Widget
            value::Int
        end
        end
        App.payload(App.Widget(7))
    end
    for scope in (relative, @PointcutXPath("/joinpoint/module[@name='App']"))
        pc = PC(:struct; pattern = :Widget) & Tagged(:tracked) & Within(scope)
        intro = Introduction(pc, _ -> :(payload(x::Widget) = x.value))
        output = weave(original; introductions = [intro])
        target = Module(gensym(:RelativeIntroduction))
        @test Core.eval(target, output) == 7
        @test !isdefined(Base.invokelatest(getfield, target, :Other), :payload)
    end
    bad = Introduction(PC(:struct) & Within(@PointcutXPath("//module/@name")), _ -> Expr[])
    @test_throws ArgumentError weave(original; introductions = [bad])
end

@testset "Literal names, tag tokens and root-relative module paths" begin
    hits(ex, pc) = AspectWeaver.Weaving.selected_occurrences(
        AspectWeaver.Weaving.structure_index(ex),
        pc
    )
    for prefix in ("load_", "読込_", "a'b\"c")
        name = Symbol(prefix * "item")
        input =
            Expr(:block, Expr(:call, name, 1), Expr(:call, Symbol("x" * string(name)), 2))
        @test length(hits(input, PC(:call_function) & NamePrefix(prefix))) == 1
    end
    @test length(hits(:(Base.load_item(1)), PC(:call_function) & NamePrefix("Base"))) == 1
    @test length(hits(:(object.field), PC(:reference) & NamePrefix("object"))) == 1
    tagged = :(@attr tracked @attr second @attr tracked load_item(1))
    prepared = AspectWeaver.Weaving.pre_weave(pwd(), true)(tagged)
    @test length(hits(prepared, PC(:call_function) & Tagged(:tracked) & Tagged(:second))) ==
          1
    @test isempty(hits(prepared, PC(:call_function) & Tagged(:track)))
    odd = Symbol("a'b\"c")
    withodd = AspectWeaver.Weaving.appendmeta(odd, :(load_item(1)))
    @test length(hits(withodd, PC(:call_function) & Tagged(odd))) == 1
    source = quote
        module App
        module Storage
        load_a(1)
        module Nested
        load_b(2)
        end
        end
        module Other
        module Storage
        load_c(3)
        end
        end
        baremodule Bare
        load_d(4)
        end
        end
        module Storage
        load_e(5)
        end
        module Again
        module App
        module Storage
        load_f(6)
        end
        end
        end
    end
    storage = PC(:module) & ModulePath((:App, :Storage))
    @test length(hits(source, storage)) == 1
    @test length(hits(source, PC(:call_function) & Within(storage))) == 2
    @test first.(hits(source, PC(:call_function) & WithinModule((:App, :Storage)))) ==
          first.(hits(source, PC(:call_function) & Within(storage)))
    @test length(hits(source, PC(:module) & ModulePath((:Storage,)))) == 1
    @test isempty(hits(:(module Storage end), storage))
    @test isempty(hits(source, PC(:module) & ModulePath((:App, :Bare))))
    @test length(hits(source, PC(:module; notbare = false) & ModulePath((:App, :Bare)))) ==
          1
    # Root supplied as a module is itself the first path element.
    root = :(module App
    ;module Storage
    load_a(1)
    end;
    end)
    @test length(hits(root, storage)) == 1
    @test isempty(hits(root, PC(:module) & ModulePath((:Main, :App, :Storage))))
end

@testset "Within uses strict existing lexical ancestors" begin
    input = quote
        function work(x)
            load_a(x)
            function nested(y)
                load_b(y)
            end
            nested(x)
        end
        short(x) = load_short(x)
        loopwork() =
            for i = 1:2
                load_loop(i)
            end
        anonymous = function (x)
            load_anon(x)
        end
        other(x) = load_other(x)
    end
    index = AspectWeaver.Weaving.structure_index(input)
    positions(pc) = first.(AspectWeaver.Weaving.selected_occurrences(index, pc))
    calls = PC(:call_function) & NamePrefix("load_")
    work = PC(:execution_function; pattern = :work)
    @test length(positions(calls & Within(work))) == 2
    @test isempty(positions(work & Within(work)))
    @test length(positions(PC(:execution_function) & Within(work))) == 1
    @test length(positions(calls & Within(PC(:execution_function; pattern = :short)))) == 1
    @test length(positions(calls & Within(PC(:execution_function; pattern = :loopwork)))) ==
          1
    @test length(
        positions(PC(:for) & Within(PC(:execution_function; pattern = :loopwork)))
    ) == 1
    @test length(positions(calls & Within(PC(:execution_anonymous_function)))) == 1
    @test positions(calls & Within(work)) == AspectWeaver.Weaving.findpath(
        input,
        "//function[@name='work']//call[starts-with(@name,'load_')]"
    )
    @test positions(PC(:execution_function)) ==
          AspectWeaver.Weaving.findpath(input, "//function[@name]")
    # Preserve the existing boundary for synthetic ASTs with no body block.
    direct = Expr(:(=), Expr(:call, :work), Expr(:call, :load_direct))
    directindex = AspectWeaver.Weaving.structure_index(direct)
    @test length(
        AspectWeaver.Weaving.selected_occurrences(directindex, "//function[@name='work']")
    ) == 1
    @test isempty(AspectWeaver.Weaving.selected_occurrences(directindex, "//call"))
    @test isempty(
        AspectWeaver.Weaving.selected_occurrences(
            directindex,
            AspectWeaver.to_xpath(work & Within(work))
        )
    )
end

@testset "Conditions weave original occurrences and preserve metadata" begin
    calls = PC(:call_function)
    storage = PC(:module) & ModulePath((:App, :Storage))
    pc = calls & NamePrefix("load_") & Tagged(:tracked) & Within(storage)
    code = quote
        module App
        module Storage
        load_item(x) = x
        @attr tracked load_item(1)
        load_item(2)
        end
        end
    end
    diagnostics = WeaveDiagnostic[]
    weave(code, [Aspect(pc, @AdviceNothing())]; diagnostics = diagnostics)
    @test only(diagnostics).selected_count == 1
    @test only(diagnostics).applied_count == 1
    @test only(only(diagnostics).locations).attributes == [:tracked]
    # Actual calls, execution scopes and source registration use the public path.
    fixture = (
        init = quote
            events=Symbol[]
            load_item(x) = x
        end,
        body = quote
            function work()
                @attr tracked load_item(1)
                load_item(2)
                function nested()
                    @attr tracked load_item(3)
                end
                nested()
            end
            @attr tracked load_item(4)
            work()
        end,
        observe = :(copy(events))
    )
    selector =
        PC(
            :call_function;
            pattern = NamePrefix("load_"),
            file = "condition.jl",
            line = 71
        ) & Tagged(:tracked) & Within(PC(:execution_function; pattern = :work))
    seen = Any[]
    before = @AdviceBefore(jp -> begin
        push!(seen, jp.pointcut)
        :(() -> push!(events, :hit))
    end)
    result =
        run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(selector, before)]))
    @test result.exception === nothing
    @test result.observation == [:hit, :hit]
    @test result.value == 3
    @test result.input_unchanged
    @test length(seen) == 2 && all(x -> x === selector, seen)
    @test selector.file == "condition.jl" && selector.line == 71
    @test occursin("condition.jl:71", AspectWeaver.Weaving.debug_marker_text(selector))
    # One input-local cache; distinct condition values must not share hit sets.
    transform = AspectWeaver.Weaving.weaver([
        Aspect(PC(:call_function) & NamePrefix("load_"), @AdviceNothing()),
        Aspect(PC(:call_function) & NamePrefix("save_"), @AdviceNothing())
    ])
    for source in (:(load_item(1)), :(save_item(2)), :(other(3)), :(load_item(4)))
        saved = deepcopy(source)
        woven = transform(source)
        @test isequal(source, saved)
        @test (woven == source) == startswith(string(source), "other")
    end
end

@testset "Filtered validation, introductions and direct emit guards" begin
    before = @AdviceBefore(jp -> :(() -> nothing))
    # Filters keep the base pointcut's advice restrictions.
    @test Aspect(PC(:module) & NamePrefix("A"), before) isa Aspect
    @test_throws ArgumentError Aspect(
        PC(:module) & NamePrefix("A"),
        @AdviceAfter(jp -> :(() -> nothing))
    )
    @test_throws ArgumentError Aspect(
        PC(:struct) & NamePrefix("x"),
        @AdviceBeforeWithArgs(jp -> :(info -> nothing))
    )
    @test_throws ArgumentError Introduction(
        PC(:call_function) & NamePrefix("x"),
        _ -> :(f(x) = x)
    )
    @test_throws ArgumentError Introduction(PC(:module) & NamePrefix("A"), _ -> :(f(x) = x))
    selected =
        PC(:struct) & NamePrefix("Widget") & Tagged(:tracked) &
        WithinModule((:App, :Storage))
    intro = Introduction(selected, _ -> :(payload(x::Widget) = x.value))
    code = quote
        module App
        module Storage
        @attr tracked struct Widget
            value::Int
        end
        struct WidgetOther
            value::Int
        end
        end
        module Other
        @attr tracked struct Widget
            value::Int
        end
        end
        end
        App.Storage.payload(App.Storage.Widget(9))
    end
    output = weave(code; introductions = [intro])
    scope = Module(gensym(:FilteredIntroduction))
    @test Core.eval(scope, output) == 9
    @test !isdefined(getfield(getfield(scope, :App), :Other), :payload)
    @test !hasmethod(
        getfield(getfield(getfield(scope, :App), :Storage), :payload),
        Tuple{getfield(getfield(getfield(scope, :App), :Storage), :WidgetOther)}
    )
    pc = PC(:for) & Within(PC(:execution_function; pattern = :work))
    advice = @AdviceAround(jp -> :(p -> p()))
    body = :(function work()
        ;for i = 1:2
            i
        end;
    end)
    records = WeaveDiagnostic[]
    @test_throws ArgumentError weave(body, [Aspect(pc, advice)]; diagnostics = records)
    @test any(d -> d.kind == :unsupported, records)
    @test_throws ArgumentError AspectWeaver.Weaving.emit(
        AspectWeaver.Weaving.weaver([Aspect(pc, advice)])(body)
    )
end

@testset "Concrete argument canonicalization preserves order and freshness" begin
    W = AspectWeaver.Weaving
    annotation = Expr(:curly, :Vector, :Int)
    first_kw = W.ArgumentSpec(:kw, :same, annotation, false, false, annotation)
    second_kw = W.ArgumentSpec(:kw, :same, nothing, true, true, nothing)
    normal = W.AAny(:x)
    ignored = W.ArgumentSpec(:ignored, :skip, nothing, false, false, nothing)
    args = [W.KAAny(:z), first_kw, normal, ignored, W.KAAny(:a), second_kw]
    saved = copy(args)
    result = W.canonical_arguments(args)
    @test result == [normal, args[5], first_kw, second_kw, args[1]]
    @test args == saved
    @test result !== args
    @test result !== W.canonical_arguments(args)
    @test result[3].type === annotation
    @test result[3].expression === annotation
    @test result[3] === first_kw && result[4] === second_kw
    push!(result, normal)
    @test args == saved
    for input in (W.ArgumentSpec[], [normal], [first_kw], [ignored], [first_kw, second_kw])
        output = W.canonical_arguments(input)
        @test output == vcat(
            filter(a -> a.kind == :normal, input),
            sort(filter(a -> a.kind == :kw, input); by = a -> string(a.symbol))
        )
        @test output !== input
        @test output !== W.canonical_arguments(input)
    end
    # Broad containers and views retain the generic method and output behavior.
    for input in (Any[args...], view(args, :))
        @test W.canonical_arguments(input) == W.canonical_arguments(saved)
    end
    unnamed = W.ArgumentSpec(:kw, nothing, nothing, false, false, nothing)
    @test getfield.(W.canonical_arguments([W.KAAny(:z), unnamed, W.KAAny(:a)]), :symbol) ==
          [:a, nothing, :z]
    calls = Symbol[]
    makers = [
        () -> (push!(calls, :z); W.KAAny(:z)),
        () -> (push!(calls, :x); normal),
        () -> (push!(calls, :a); W.KAAny(:a))
    ]
    processed = W.preprocess_argumenttype(makers)
    @test calls == [:z, :x, :a]
    @test getfield.(processed, :symbol) == [:x, :a, :z]
    pc = W.PointcutExecutionFunction(:work, makers)
    @test calls == [:z, :x, :a, :z, :x, :a]
    @test pc.args == processed
    @test pc.args !== processed
    @test W.signature_attributes(processed) ==
          W.signature_attributes(W.canonical_arguments(processed))
    @test W.to_xpath(pc) == W.to_xpath(W.PointcutExecutionFunction(:work, processed))
    # A typed vector is read without intermediate copies and gives the generic result.
    typed = W.ArgumentSpec[W.KAAny(:z), normal, first_kw, W.KAAny(:a), second_kw]
    typed_saved = copy(typed)
    typed_result = W.preprocess_argumenttype(typed)
    @test typed_result == W.preprocess_argumenttype(Any[typed...])
    @test typed_result !== typed && typed == typed_saved
    typed_pc = PC(:execution_function; pattern = :work, args = typed)
    @test typed_pc.args == typed_result && typed_pc.args !== typed
    @test_throws ArgumentError W.preprocess_argumenttype(W.ArgumentSpec[normal, ignored])
end

@testset "Broadcasting selects broadcast or ordinary syntax" begin
    source = quote
        a = f(x)
        b = f.(xs)
        c = xs .+ ys
        dest .= g.(xs)
        e .+= 1
        e += 1
    end
    selected(pc) = [o.path for o in select_joinpoints(source, pc).occurrences]
    @test length(selected(PC(:call_function; pattern = :f))) == 2
    @test selected(PC(:call_function; pattern = :f) & Broadcasting()) ==
          [only(selected(PC(:call_function; pattern = :f) & Broadcasting()))]
    @test only(selected(PC(:call_function; pattern = :f) & Broadcasting())) !=
          only(selected(PC(:call_function; pattern = :f) & Broadcasting(false)))
    @test length(selected(PC(:call_function) & Broadcasting())) == 3
    @test length(selected(PC(:update_assignment) & Broadcasting())) == 1
    @test length(selected(PC(:update_assignment) & Broadcasting(false))) == 1
    @test Broadcasting() == Broadcasting(true)
    for pc in (
        PC(:call_function; pattern = :f) & Broadcasting(),
        PC(:assignment) & Broadcasting(false)
    )
        @test selected(pc) == selected(@PointcutXPath(AspectWeaver.to_xpath(pc)))
        @test repr(parse_pointcut(repr(pc))) == repr(pc)
    end
end

@testset "Source file and line conditions select by target positions" begin
    W = AspectWeaver.Weaving
    dir = joinpath(pkgdir(AspectWeaver), "virtual-source")
    file = joinpath(dir, "main.jl")
    other = joinpath(dir, "other.jl")
    text = "f(1)\ng(2)\nfunction work()\n    f(3)\nend\n"
    code = Meta.parseall(text; filename = file)
    # Both routes: the XML index and the walk with a plan for `pc`.
    function routes(ex, pc)
        xml_index = W.structure_index(ex)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk_index = W.structure_index(ex; plan)
        @test isnothing(walk_index.doc)
        # Selection reads locations by number and builds no position tuple.
        W.selected_ids!(walk_index, pc, Dict{Any, Vector{Int}}())
        entries = walk_index.occurrences.entries
        @test !any(i -> isassigned(entries, i), eachindex(entries))
        xml = W.selected_occurrences(xml_index, pc)
        walk = W.selected_occurrences(walk_index, pc)
        @test first.(walk) == first.(xml)
        @test typeof.(last.(walk)) == typeof.(last.(xml))
        # The XPath string selects the same occurrences.
        @test first.(W.selected_occurrences(xml_index, AspectWeaver.to_xpath(pc))) ==
              first.(xml)
        [string(nameof(typeof(t))) for t in last.(xml)]
    end
    lines(ex, pc) = [o.location.line for o in select_joinpoints(ex, pc).occurrences]
    calls = PC(:call_function)
    @test routes(code, calls & InSourceFile(file)) == fill("FunctionCallNode", 3)
    @test lines(code, calls & InSourceFile(file)) == [1, 2, 4]
    @test isempty(routes(code, calls & InSourceFile(other)))
    @test lines(code, calls & AtSource(file; first_line = 2, last_line = 4)) == [2, 4]
    @test lines(code, calls & AtSource(file; first_line = 2)) == [2]
    @test isempty(lines(code, calls & AtSource(other; first_line = 1, last_line = 9)))
    routes(code, calls & AtSource(file; first_line = 2, last_line = 4))
    routes(code, PC(:execution_function) & AtSource(file; first_line = 3, last_line = 3))
    # The representative line is the recorded line, not the extent of the expression.
    @test isempty(lines(code, PC(:execution_function) & AtSource(file; first_line = 4)))
    @test lines(code, PC(:execution_function) & AtSource(file; first_line = 3)) == [3]
    within = calls & Within(PC(:execution_function) & AtSource(file; first_line = 3))
    @test lines(code, within) == [4]
    routes(code, within)
    routes(code, (calls & AtSource(file; first_line = 1)) | (calls & InSourceFile(other)))
    routes(code, Except(calls, calls & AtSource(file; first_line = 4)))

    # Paths are absolute or resolved against an explicit base, then normalized.
    @test InSourceFile(joinpath(dir, "sub", "..", "main.jl")) == InSourceFile(file)
    @test InSourceFile("main.jl"; base = dir) == InSourceFile(file)
    @test InSourceFile(file).path == normpath(file)
    @test AtSource("./main.jl"; base = dir, first_line = 2) ==
          AtSource(file; first_line = 2, last_line = 2)
    @test hash(AtSource(file; first_line = 1, last_line = 3)) ==
          hash(AtSource(file; first_line = 1, last_line = 3))
    @test_throws ArgumentError InSourceFile("main.jl")
    @test_throws ArgumentError InSourceFile("main.jl"; base = "relative")
    @test_throws ArgumentError InSourceFile("")
    @test_throws ArgumentError AtSource(file; first_line = 0)
    @test_throws ArgumentError AtSource(file; first_line = 3, last_line = 2)
    @test_throws ArgumentError AtSource("main.jl"; first_line = 1)
    @test_throws UndefKeywordError AtSource(file)
    # Recorded files are normalized the same way.
    spelled = Meta.parseall(text; filename = joinpath(dir, "sub", "..", "main.jl"))
    @test lines(spelled, calls & AtSource(file; first_line = 1, last_line = 2)) == [1, 2]
    routes(spelled, calls & InSourceFile(file))

    # Unknown or relative recorded positions never match.
    for ex in (Meta.parseall(text), Meta.parseall(text; filename = "main.jl"), :(f(1)))
        @test isempty(routes(ex, calls & InSourceFile(file)))
        @test isempty(routes(ex, calls & AtSource(file; first_line = 1, last_line = 9)))
        @test !isempty(routes(ex, Except(calls, calls & InSourceFile(file))))
    end

    # The Pointcut's own file and line keep meaning where it was written.
    line = @__LINE__
    located = @PointcutCallFunction(:f) & AtSource(file; first_line = 1)
    @test located.file == (@__FILE__) && located.line == line + 1
    @test (calls & InSourceFile(file)).file == "" && (calls & InSourceFile(file)).line == 0
    @test AspectWeaver.pointcut_source(located) == ((@__FILE__), line + 1)

    # The DSL keeps the normalized file name and integer lines.
    for pc in (
        calls & InSourceFile(file),
        calls & AtSource(file; first_line = 2, last_line = 4),
        located & InSourceFile(other) & Tagged(:x),
        calls & Within(PC(:execution_function) & AtSource(file; first_line = 3))
    )
        text = repr(pc)
        @test parse_pointcut(text) == pc
        @test repr(parse_pointcut(text)) == text
    end
    @test repr(AtSource(file; first_line = 2, last_line = 4)) ==
          "AtSource($(repr(normpath(file))); first_line = 2, last_line = 4)"
    @test repr(InSourceFile(file)) == "InSourceFile($(repr(normpath(file))))"
    @test parse_pointcut(
        "PC(:call_function) & AtSource(\"main.jl\"; base = $(repr(dir)), first_line = 2)"
    ) == calls & AtSource(file; first_line = 2)
    @test_throws ArgumentError parse_pointcut("PC(:call_function) & InSourceFile(\"a.jl\")")
    @test_throws ArgumentError parse_pointcut(
        "PC(:call_function) & AtSource($(repr(file)))"
    )
    @test_throws ArgumentError parse_pointcut(
        "PC(:call_function) & AtSource($(repr(file)); first_line = 1.5)"
    )

    # Weaving selects through either route.
    diagnostics = WeaveDiagnostic[]
    weave(
        code,
        [Aspect(calls & AtSource(file; first_line = 2, last_line = 4), @AdviceNothing())];
        diagnostics
    )
    @test only(diagnostics).selected_count == 2
    # Display paths do not show the source attributes.
    @test all(
        o -> !occursin("_aj", o.path),
        select_joinpoints(code, calls & InSourceFile(file)).occurrences
    )
    @test !any(p -> occursin("_aj", p), AspectWeaver.Weaving.listepath(code))
end

@testset "HasKeyword requires a declaration of one keyword" begin
    W = AspectWeaver.Weaving
    code = quote
        f1(x; timeout::Real = 1.0) = x
        f2(x; timeout) = x
        f3(; timeout::Int, retries = 2) = retries
        f4(x; opts...) = x
        f5(x, timeout) = x
        f6(x; timeout::Real) = x
        f7(x; var"a|b;c\d"::Real = 1) = x
        f8(; timeout::Val{Symbol("a;|\\")} = Val(Symbol("a;|\\"))) = 0
        f9(x; t::Vector{Int} = Int[], timeouts = 1) = x
        function f10(a, b = 2; timeout::Base.Real = 3, rest...)
            run(a)
        end
        function f11(; timeout = 1)
            run(timeout)
        end
        run(1; timeout = 2)
        (; timeout = 1) -> run(timeout)
        (x; timeout::Real) -> x
    end
    # The functions the XML index, the walk and the XPath string select, which agree.
    function names(ex, pc)
        xml_index = W.structure_index(ex)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk_index = W.structure_index(ex; plan)
        @test isnothing(walk_index.doc)
        xml = W.selected_occurrences(xml_index, pc)
        walk = W.selected_occurrences(walk_index, pc)
        @test first.(walk) == first.(xml)
        @test typeof.(last.(walk)) == typeof.(last.(xml))
        @test first.(W.selected_occurrences(xml_index, AspectWeaver.to_xpath(pc))) ==
              first.(xml)
        [t isa W.FunctionDefinitionNode ? t.name : nameof(typeof(t)) for t in last.(xml)]
    end
    exec = PC(:execution_function)
    @test names(code, exec & HasKeyword(:timeout)) == [:f1, :f2, :f3, :f6, :f8, :f10, :f11]
    # Types compare as annotation syntax, as in `KAType`; a Type stands for its name.
    @test names(code, exec & HasKeyword(:timeout; type = :Real)) == [:f1, :f6]
    @test names(code, exec & HasKeyword(:timeout; type = Real)) == [:f1, :f6]
    @test names(code, exec & HasKeyword(:timeout; type = :(Base.Real))) == [:f10]
    @test names(code, exec & HasKeyword(:t; type = :(Vector{Int}))) == [:f9]
    @test names(code, exec & HasKeyword(:timeout; type = :Int)) == [:f3]
    @test isempty(names(code, exec & HasKeyword(:timeout; type = :Integer)))
    # Defaults and keyword varargs, each left open unless given.
    @test names(code, exec & HasKeyword(:timeout; hasdefault = true)) ==
          [:f1, :f8, :f10, :f11]
    @test names(code, exec & HasKeyword(:timeout; hasdefault = false)) == [:f2, :f3, :f6]
    @test names(code, exec & HasKeyword(:timeout; type = :Real, hasdefault = false)) ==
          [:f6]
    @test names(code, exec & HasKeyword(:opts)) == [:f4]
    @test names(code, exec & HasKeyword(:opts; variadic = true)) == [:f4]
    @test names(code, exec & HasKeyword(:rest; variadic = true, hasdefault = false)) ==
          [:f10]
    @test isempty(names(code, exec & HasKeyword(:opts; variadic = false)))
    @test isempty(names(code, exec & HasKeyword(:timeout; variadic = true)))
    @test names(code, exec & HasKeyword(:timeout; variadic = false)) ==
          [:f1, :f2, :f3, :f6, :f8, :f10, :f11]
    # Positional parameters and names that only start alike are not the keyword.
    @test isempty(names(code, exec & HasKeyword(:x)))
    @test isempty(names(code, exec & HasKeyword(:time)))
    @test names(code, exec & HasKeyword(:timeouts)) == [:f9]
    # Delimiters and escapes in names and types do not join or split declarations.
    @test names(code, exec & HasKeyword(Symbol("a|b;c\\d"); type = :Real)) == [:f7]
    @test isempty(names(code, exec & HasKeyword(Symbol("a|b"))))
    @test isempty(names(code, exec & HasKeyword(:c)))
    @test names(code, exec & HasKeyword(:timeout; type = :(Val{Symbol("a;|\\")}))) == [:f8]
    @test isempty(names(code, exec & HasKeyword(:timeout; type = :(Val{Symbol("a;")}))))
    # Several conditions, other selectors, scopes and the algebra.
    @test names(code, exec & HasKeyword(:timeout) & HasKeyword(:retries)) == [:f3]
    @test names(code, PC(:execution_function; pattern = :f1) & HasKeyword(:timeout)) ==
          [:f1]
    @test length(names(code, PC(:execution_arrow) & HasKeyword(:timeout))) == 2
    @test length(names(code, PC(:execution_arrow) & HasKeyword(:timeout; type = :Real))) ==
          1
    @test isempty(names(code, PC(:call_function) & HasKeyword(:timeout)))
    calls = PC(:call_function; pattern = :run)
    @test length(names(code, calls & Within(exec & HasKeyword(:timeout)))) == 2
    @test length(
        names(code, calls & Within(exec & HasKeyword(:timeout; hasdefault = true)))
    ) == 2
    @test isempty(names(code, calls & Within(exec & HasKeyword(:timeout; type = :Int))))
    @test names(code, Except(exec, exec & HasKeyword(:timeout))) == [:f4, :f5, :f7, :f9]
    @test names(code, (exec & HasKeyword(:opts)) | (exec & HasKeyword(:retries))) ==
          [:f3, :f4]
    # Argument conditions select as before beside the condition.
    args = PC(:execution_function; args = [AAny(:x), KAType(:Real, :timeout)])
    @test names(code, args) == [:f6]
    @test names(code, args & HasKeyword(:timeout)) == [:f6]

    # The XPath string tests the keyword records with literals.
    @test AspectWeaver.to_xpath(exec & HasKeyword(:timeout)) ==
          "(//function[@name])[contains(@_ajkeywords,';|timeout|')]"
    @test AspectWeaver.to_xpath(exec & HasKeyword(:timeout; variadic = false)) ==
          "(//function[@name])[contains(@_ajkeywords,';|timeout|false|')]"

    # Construction: a nonempty Symbol name, single-name types and Bool flags.
    @test HasKeyword(:timeout; type = Real) == HasKeyword(:timeout; type = :Real)
    @test hash(HasKeyword(:t; hasdefault = true)) == hash(HasKeyword(:t; hasdefault = true))
    @test HasKeyword(:t) != HasKeyword(:t; hasdefault = false)
    @test HasKeyword(:t).type === nothing
    @test HasKeyword(:t).hasdefault === nothing && HasKeyword(:t).variadic === nothing
    @test_throws ArgumentError HasKeyword(Symbol(""))
    @test_throws ArgumentError HasKeyword("timeout")
    @test_throws ArgumentError HasKeyword(nothing)
    @test_throws ArgumentError HasKeyword(:t; type = Vector{Int})
    @test_throws ArgumentError HasKeyword(:t; hasdefault = 1)
    @test_throws ArgumentError HasKeyword(:t; variadic = :yes)
    @test_throws MethodError HasKeyword(:t; default = true)
    @test HasKeyword(:t) isa PointcutCondition

    # The DSL writes the given fields and reads them back.
    for pc in (
        exec & HasKeyword(:timeout),
        exec & HasKeyword(:timeout; type = :Real, hasdefault = true, variadic = false),
        exec & HasKeyword(:t; type = :(Vector{Int})),
        PC(:call_function) & Within(exec & HasKeyword(Symbol("a b"); variadic = true))
    )
        text = repr(pc)
        @test parse_pointcut(text) == pc
        @test repr(parse_pointcut(text)) == text
    end
    @test repr(HasKeyword(:timeout)) == "HasKeyword(:timeout)"
    @test repr(HasKeyword(:timeout; type = Real, hasdefault = true)) ==
          "HasKeyword(:timeout; type = :Real, hasdefault = true)"
    @test repr(HasKeyword(:t; variadic = false, type = :(Vector{Int}))) ==
          "HasKeyword(:t; type = :(Vector{Int}), variadic = false)"
    @test_throws ArgumentError parse_pointcut("PC(:execution_function) & HasKeyword(1)")
    @test_throws ArgumentError parse_pointcut(
        "PC(:execution_function) & HasKeyword(:t; hasdefault = 1)"
    )
    @test_throws ArgumentError parse_pointcut(
        "PC(:execution_function) & HasKeyword(:t; other = true)"
    )

    # Weaving selects through either route, and display paths hide the records.
    diagnostics = WeaveDiagnostic[]
    weave(
        code,
        [Aspect(exec & HasKeyword(:timeout; type = :Real), @AdviceNothing())];
        diagnostics
    )
    @test only(diagnostics).selected_count == 2
    @test all(
        o -> !occursin("_aj", o.path),
        select_joinpoints(code, exec & HasKeyword(:timeout)).occurrences
    )
    @test !any(p -> occursin("_aj", p), AspectWeaver.Weaving.listepath(code))
    # Definitions without keywords carry no record.
    doc = W.structure_index(:(f(x) = x)).doc
    @test isempty(W.EzXML.findall("//*[@_ajkeywords]", doc))
end

@testset "ReferenceKind selects a reference by its last operation" begin
    W = AspectWeaver.Weaving
    code = quote
        a[i]
        a[i][j]
        obj.field
        a[i].field
        obj.field[i]
        f().x
        (p, q)[1]
        g(a.b)
        r[]
        obj.field = 1
        a[i] = 2
        (; u, v) = obj
    end
    # The `@ref` of the references (other occurrences by kind) that the XML index, the walk and the XPath string
    # select, which agree. An index has reads without an index only when asked.
    function refs(ex, pc)
        zero_index_reads = W.reads_zero_index(pc)
        xml_index = W.structure_index(ex; zero_index_reads)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk_index = W.structure_index(ex; plan)
        @test isnothing(walk_index.doc)
        xml = W.selected_occurrences(xml_index, pc)
        walk = W.selected_occurrences(walk_index, pc)
        @test first.(walk) == first.(xml)
        @test typeof.(last.(walk)) == typeof.(last.(xml))
        @test first.(W.selected_occurrences(xml_index, AspectWeaver.to_xpath(pc))) ==
              first.(xml)
        [t isa W.ReferenceNode ? W.xml_ref(t) : nameof(typeof(t)) for t in last.(xml)]
    end
    ref = PC(:reference)
    # Every reference ends with an index or a field step, outermost occurrence first.
    @test refs(code, ref & ReferenceKind(:index)) ==
          ["%[]", "%[][]", "%[]", "%[]", "%.field[]", "%[]"]
    @test refs(code, ref & ReferenceKind(:field)) ==
          ["%.field", "%[].field", "%.field", "%.x", "%.b"]
    @test length(refs(code, ref)) == 11
    # The outermost `a[i][j]` and `a[i].field`, which the string selectors leave out.
    @test refs(code, PC(:reference_array)) == ["%[]", "%[]", "%[]", "%[]"]
    @test "%[][]" in refs(code, ref & ReferenceKind(:index))
    @test refs(code, PC(:reference_struct)) ==
          ["%.field", "%.field[]", "%.field", "%.x", "%.b"]
    @test "%[].field" in refs(code, ref & ReferenceKind(:field))
    # Beside the existing selectors, names and other conditions.
    @test isempty(refs(code, PC(:reference_array) & ReferenceKind(:field)))
    @test refs(code, PC(:reference_struct) & ReferenceKind(:index)) == ["%.field[]"]
    @test refs(code, PC(:reference; pattern = :obj) & ReferenceKind(:field)) ==
          ["%.field", "%.field"]
    @test refs(code, PC(:reference; pattern = NamePrefix("o")) & ReferenceKind(:index)) ==
          ["%.field[]"]
    @test refs(code, Except(ref, ref & ReferenceKind(:index))) ==
          refs(code, ref & ReferenceKind(:field))
    @test length(
        refs(code, (ref & ReferenceKind(:index)) | (ref & ReferenceKind(:field)))
    ) == 11
    @test isempty(refs(code, ref & ReferenceKind(:index) & ReferenceKind(:field)))
    @test refs(code, ref & ReferenceKind(:field) & Within(ref & ReferenceKind(:index))) ==
          ["%.field"]
    calls = PC(:call_function; pattern = :g)
    @test length(refs(code, calls & Within(ref & ReferenceKind(:field)))) == 0
    @test length(refs(code, PC(:call_function) & Within(ref & ReferenceKind(:field)))) == 1
    # A read without an index, `r[]`, is an index read for `index_count = 0` only.
    zero = PC(:reference_array; index_count = 0)
    @test refs(code, zero & ReferenceKind(:index)) == ["%[]"]
    @test isempty(refs(code, zero & ReferenceKind(:field)))
    # Assignments and other occurrences never match, nor do property targets.
    for pc in (PC(:assignment), PC(:assignment_array), PC(:assignment_struct))
        @test isempty(refs(code, pc & ReferenceKind(:index)))
        @test isempty(refs(code, pc & ReferenceKind(:field)))
    end
    @test isempty(refs(code, PC(:call_function) & ReferenceKind(:index)))

    # The XPath string tests an internal attribute.
    @test AspectWeaver.to_xpath(ref & ReferenceKind(:index)) ==
          "(//ref[true()])[@_ajrefkind='index']"

    # Construction: `:index` or `:field`.
    @test ReferenceKind(:index) == ReferenceKind(:index)
    @test ReferenceKind(:index) != ReferenceKind(:field)
    @test hash(ReferenceKind(:field)) == hash(ReferenceKind(:field))
    @test ReferenceKind(:field).kind === :field
    @test ReferenceKind(:index) isa PointcutCondition
    for bad in (:tuple, :ref, Symbol(""))
        @test_throws ArgumentError ReferenceKind(bad)
    end
    @test_throws MethodError ReferenceKind("index")

    # The DSL writes the kind and reads it back.
    for pc in (
        ref & ReferenceKind(:index),
        PC(:reference_struct; pattern = :obj) & ReferenceKind(:field),
        PC(:call_function) & Within(ref & ReferenceKind(:field))
    )
        text = repr(pc)
        @test parse_pointcut(text) == pc
        @test repr(parse_pointcut(text)) == text
    end
    @test repr(ReferenceKind(:index)) == "ReferenceKind(:index)"
    @test_throws ArgumentError parse_pointcut("PC(:reference) & ReferenceKind(:tuple)")
    @test_throws ArgumentError parse_pointcut("PC(:reference) & ReferenceKind(\"index\")")

    # Weaving selects through either route, and display paths hide the attribute.
    diagnostics = WeaveDiagnostic[]
    weave(code, [Aspect(ref & ReferenceKind(:field), @AdviceNothing())]; diagnostics)
    @test only(diagnostics).selected_count == 5
    @test all(
        o -> !occursin("_aj", o.path),
        select_joinpoints(code, ref & ReferenceKind(:index)).occurrences
    )
    @test !any(p -> occursin("_aj", p), AspectWeaver.Weaving.listepath(code))
    @test length(select_joinpoints(code, zero & ReferenceKind(:index)).occurrences) == 1
    # Only reference elements carry the attribute.
    doc = W.structure_index(code).doc
    @test length(W.EzXML.findall("//*[@_ajrefkind]", doc)) == 11
    @test isempty(W.EzXML.findall("//*[@_ajrefkind][not(self::ref)]", doc))
end

@testset "HasWhereUpperBound selects a method by its declared where bound" begin
    W = AspectWeaver.Weaving
    code = quote
        number28(x::T) where {T <: Real} = x
        text28(x::T) where {T <: AbstractString} = x
        plain28(x::T) where {T} = x
        lower28(x::T) where {T >: Int} = x
        both28(x::T) where {Int <: T <: Real} = x
        flipped28(x::T) where {Real >: T >: Int} = x
        nested28(x::S) where {S <: Vector{T}} where {T <: Real} = x
        container28(x::(Vector{T} where {T <: Real})) = x
        returned28(x)::T where {T <: Real} = x
        function long28(x)::T where {T <: Real}
            run(x)
        end
        qualified28(x::T) where {T <: Base.Real} = x
        vector28(x::T) where {T <: Vector{Int}} = x
        odd28(x::T) where {T <: var"a|b;c\d"} = x
        pair28(x::T, y::U) where {T <: Integer, U <: Real} = x
        ((x::T) where {T <: Real}) -> x
        function (x::T) where {T <: AbstractString}
            x
        end
        none28(x) = x
        run(1)
    end
    # The functions the XML index, the walk and the XPath string select, which agree.
    function names(ex, pc)
        xml_index = W.structure_index(ex)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk_index = W.structure_index(ex; plan)
        @test isnothing(walk_index.doc)
        xml = W.selected_occurrences(xml_index, pc)
        walk = W.selected_occurrences(walk_index, pc)
        @test first.(walk) == first.(xml)
        @test typeof.(last.(walk)) == typeof.(last.(xml))
        @test first.(W.selected_occurrences(xml_index, AspectWeaver.to_xpath(pc))) ==
              first.(xml)
        [t isa W.FunctionDefinitionNode ? t.name : nameof(typeof(t)) for t in last.(xml)]
    end
    exec = PC(:execution_function)
    real = [:number28, :both28, :flipped28, :nested28, :long28, :pair28]
    # Only an upper bound written on the method's own where declaration: not `where T`,
    # a lower bound alone, a where inside an argument type, nor the where that the short
    # form `f(x)::T where {...} = x` attaches to its return type.
    @test names(code, exec & HasWhereUpperBound(:Real)) == real
    @test names(code, exec & HasWhereUpperBound(Real)) == real
    @test names(code, exec & HasWhereUpperBound(:AbstractString)) == [:text28]
    @test isempty(names(code, exec & HasWhereUpperBound(:Int)))
    # Bounds compare as syntax, as `AType` compares annotations: no alias, no subtype.
    @test names(code, exec & HasWhereUpperBound(:(Base.Real))) == [:qualified28]
    @test isempty(names(code, exec & HasWhereUpperBound(:Number)))
    @test names(code, exec & HasWhereUpperBound(:Integer)) == [:pair28]
    @test names(code, exec & HasWhereUpperBound(:(Vector{Int}))) == [:vector28]
    @test names(code, exec & HasWhereUpperBound(:(Vector{T}))) == [:nested28]
    # `parameter` names the bounded type variable.
    @test names(code, exec & HasWhereUpperBound(:Real; parameter = :T)) ==
          [:number28, :both28, :flipped28, :nested28, :long28]
    @test names(code, exec & HasWhereUpperBound(:Real; parameter = :U)) == [:pair28]
    @test names(code, exec & HasWhereUpperBound(:(Vector{T}); parameter = :S)) ==
          [:nested28]
    @test isempty(names(code, exec & HasWhereUpperBound(:(Vector{T}); parameter = :T)))
    @test isempty(names(code, exec & HasWhereUpperBound(:Real; parameter = :S)))
    # Delimiters and escapes in bounds do not join or split declarations.
    @test names(code, exec & HasWhereUpperBound(Symbol("a|b;c\\d"))) == [:odd28]
    @test names(code, exec & HasWhereUpperBound(Symbol("a|b;c\\d"); parameter = :T)) ==
          [:odd28]
    @test isempty(names(code, exec & HasWhereUpperBound(Symbol("a|b"))))
    @test isempty(names(code, exec & HasWhereUpperBound(:c)))
    # The argument conditions keep matching the `::T` they see, beside the condition.
    typed = PC(:execution_function; args = [AType(:T)])
    @test :number28 in names(code, typed) && :text28 in names(code, typed)
    @test names(code, typed & HasWhereUpperBound(:Real)) == [:number28, :both28, :flipped28]
    # Other selectors, scopes and the algebra.
    @test length(names(code, PC(:execution_arrow) & HasWhereUpperBound(:Real))) == 1
    @test length(
        names(
            code,
            PC(:execution_anonymous_function) & HasWhereUpperBound(:AbstractString)
        )
    ) == 1
    @test isempty(names(code, PC(:execution_arrow) & HasWhereUpperBound(:AbstractString)))
    @test isempty(names(code, PC(:call_function) & HasWhereUpperBound(:Real)))
    calls = PC(:call_function; pattern = :run)
    @test length(names(code, calls & Within(exec & HasWhereUpperBound(:Real)))) == 1
    @test isempty(names(code, calls & Within(exec & HasWhereUpperBound(:Integer))))
    @test names(code, Except(exec, exec & HasWhereUpperBound(:Real))) == [
        :text28,
        :plain28,
        :lower28,
        :container28,
        :returned28,
        :qualified28,
        :vector28,
        :odd28,
        :none28
    ]
    @test names(
        code,
        (exec & HasWhereUpperBound(:Integer)) |
        (exec & HasWhereUpperBound(:AbstractString))
    ) == [:text28, :pair28]
    @test names(code, exec & HasWhereUpperBound(:Real) & HasWhereUpperBound(:Integer)) ==
          [:pair28]

    # The XPath string tests the bound records with literals.
    @test AspectWeaver.to_xpath(exec & HasWhereUpperBound(:Real)) ==
          "(//function[@name])[contains(@_ajwherebounds,';|s:Real|')]"
    @test AspectWeaver.to_xpath(exec & HasWhereUpperBound(:Real; parameter = :T)) ==
          "(//function[@name])[contains(@_ajwherebounds,';|s:Real|T;')]"

    # Construction: a bound as for `AType` and a nonempty Symbol parameter or nothing.
    @test HasWhereUpperBound(Real) == HasWhereUpperBound(:Real)
    @test hash(HasWhereUpperBound(:Real; parameter = :T)) ==
          hash(HasWhereUpperBound(:Real; parameter = :T))
    @test HasWhereUpperBound(:Real) != HasWhereUpperBound(:Real; parameter = :T)
    @test HasWhereUpperBound(:Real).bound === :Real
    @test HasWhereUpperBound(:Real).parameter === nothing
    @test_throws ArgumentError HasWhereUpperBound(nothing)
    @test_throws ArgumentError HasWhereUpperBound(Vector{Int})
    @test_throws ArgumentError HasWhereUpperBound(:Real; parameter = "T")
    @test_throws ArgumentError HasWhereUpperBound(:Real; parameter = Symbol(""))
    @test_throws MethodError HasWhereUpperBound(:Real; name = :T)
    @test HasWhereUpperBound(:Real) isa PointcutCondition

    # The DSL writes the given fields and reads them back.
    for pc in (
        exec & HasWhereUpperBound(:Real),
        exec & HasWhereUpperBound(:(Vector{Int}); parameter = :T),
        PC(:call_function) & Within(exec & HasWhereUpperBound(Symbol("a b")))
    )
        text = repr(pc)
        @test parse_pointcut(text) == pc
        @test repr(parse_pointcut(text)) == text
    end
    @test repr(HasWhereUpperBound(Real)) == "HasWhereUpperBound(:Real)"
    @test repr(HasWhereUpperBound(:(Vector{Int}); parameter = :T)) ==
          "HasWhereUpperBound(:(Vector{Int}); parameter = :T)"
    @test parse_condition("HasWhereUpperBound(:Real; parameter = :T)") ==
          HasWhereUpperBound(:Real; parameter = :T)
    @test_throws ArgumentError parse_pointcut(
        "PC(:execution_function) & HasWhereUpperBound(nothing)"
    )
    @test_throws ArgumentError parse_pointcut(
        "PC(:execution_function) & HasWhereUpperBound(:Real; parameter = 1)"
    )
    @test_throws ArgumentError parse_pointcut(
        "PC(:execution_function) & HasWhereUpperBound(:Real; other = :T)"
    )

    # Weaving selects through either route, and display paths hide the records.
    diagnostics = WeaveDiagnostic[]
    weave(code, [Aspect(exec & HasWhereUpperBound(:Real), @AdviceNothing())]; diagnostics)
    @test only(diagnostics).selected_count == length(real)
    @test all(
        o -> !occursin("_aj", o.path),
        select_joinpoints(code, exec & HasWhereUpperBound(:Real)).occurrences
    )
    @test !any(p -> occursin("_aj", p), AspectWeaver.Weaving.listepath(code))
    # Methods without an explicit upper bound carry no record.
    for ex in (:(f(x) = x), :(f(x::T) where {T} = x), :(f(x::T) where {T >: Int} = x))
        doc = W.structure_index(ex).doc
        @test isempty(W.EzXML.findall("//*[@_ajwherebounds]", doc))
    end
end

@testset "Default argument source locations agree across selection routes" begin
    definition_file = abspath("definition-review.jl")
    body_file = abspath("body-review.jl")
    fn = Expr(
        :function,
        Expr(:call, :f, Expr(:kw, :x, 1)),
        Expr(:block, LineNumberNode(20, Symbol(body_file)), :x)
    )
    code = Expr(:toplevel, LineNumberNode(10, Symbol(definition_file)), fn)
    for condition in
        (AtSource(definition_file; first_line = 10), InSourceFile(definition_file))
        pc = PC(:default_argument; owner = :f) & condition
        aspects = [Aspect(pc, @AdviceNothing())]
        diagnostics = WeaveDiagnostic[]
        weave(code, aspects; diagnostics)
        @test only(filter(d -> d.kind == :matched, diagnostics)).selected_count == 1
        for detail in (:full, :generated, :summary)
            p = preview_weave(code, aspects; detail)
            @test p.summary.selected_count == 1
        end
    end
end

@testset "Sparse Within results are shared within one walk index" begin
    W = AspectWeaver.Weaving
    body = Expr(:block, [Expr(:call, Symbol(:target_, i), i) for i = 1:32]...)
    for i = 1:48
        body = Expr(:function, Expr(:call, Symbol(:level_, i)), body)
    end
    source = Expr(
        :block,
        Expr(:function, :(outer()), body),
        [Expr(:call, :unrelated, i) for i = 1:1500]...
    )
    scope = PC(:execution_function; pattern = :outer)
    pcs = [PC(:call_function; pattern = Symbol(:target_, i)) & Within(scope) for i = 1:32]
    plan = W.WalkPlan()
    foreach(pc -> W.plan_pointcut!(plan, pc), pcs)
    W.plan_pointcut!(plan, PC(:call_function))
    index = W.structure_index(source; plan)
    queries = Dict{Any, Vector{Int}}()
    xml = W.structure_index(source)
    for pc in pcs
        ids = W.selected_ids!(index, pc, queries, W.selection_key(pc))
        @test length(ids) == 1
        @test first.(W.selected_occurrences(index, pc)) ==
              first.(W.selected_occurrences(xml, pc))
    end
    @test length(index.lookup.within) == 1
    flags = only(values(index.lookup.within))
    @test flags isa Dict{Int, Int}
    saved = copy(flags)
    foreach(pc -> W.selected_occurrences(index, pc), reverse(pcs))
    @test only(values(index.lookup.within)) === flags
    @test flags == saved
    other = W.structure_index(source; plan)
    @test isempty(other.lookup.within)
    @test W.selected_occurrences(other, first(pcs)) ==
          W.selected_occurrences(other, first(pcs))
    @test only(values(other.lookup.within)) !== flags
end


struct CandidateContextCondition <: PointcutCondition
    xpath::String
end
AspectWeaver.Weaving.condition_predicate(c::CandidateContextCondition) = c.xpath

@testset "Custom XPath conditions retain each candidate's singleton context" begin
    source = quote
        @attr marked f(1)
        f(2)
        @attr marked f(3)
    end
    calls = PC(:call_function; pattern = :f)
    signature(result) = [(o.path, o.location.position) for o in result.occurrences]
    for (predicate, expected) in (
        ("position() = 1", 3),
        ("position() = last()", 3),
        ("last() = 1", 3),
        ("1", 3),
        ("2", 0),
        ("count(@attr)", 2),
        ("@attr", 2),
        ("../call", 3),
        ("false()", 0)
    )
        condition = CandidateContextCondition(predicate)
        direct = select_joinpoints(source, calls & condition)
        @test length(direct.occurrences) == expected
        for pc in (
            calls & condition,
            calls & Tagged(:marked) & condition,
            calls & condition & Tagged(:marked),
            calls & CandidateContextCondition("1") & condition,
            calls & condition & CandidateContextCondition("last() = 1"),
            (calls & condition) | PC(:call_function; pattern = :absent)
        )
            xpath = AspectWeaver.to_xpath(pc)
            @test signature(select_joinpoints(source, pc)) ==
                  signature(select_joinpoints(source, PC(:xpath; xpath)))
        end
        @test_throws ArgumentError AspectWeaver.to_xpath(Except(calls, calls & condition))
    end
end

@testset "Adjacent built-in conditions build one predicate group linearly" begin
    source = quote
        @attr a @attr b @attr c @attr d f(1)
        @attr a @attr b f(2)
        @attr c @attr d f(3)
    end
    calls = PC(:call_function; pattern = :f)
    position(result) = [o.path for o in result.occurrences]
    marked(tags...) = foldl(&, (Tagged(tag) for tag in tags); init = calls)
    @test length(select_joinpoints(source, marked(:a, :b, :c, :d)).occurrences) == 1
    @test length(select_joinpoints(source, marked(:a, :b)).occurrences) == 2
    custom = CandidateContextCondition("last() = 1")
    for pc in (
        calls & Tagged(:a) & Tagged(:b) & custom & Tagged(:c) & Tagged(:d),
        calls & custom & Tagged(:a) & Tagged(:b) & custom
    )
        xpath = AspectWeaver.to_xpath(pc)
        @test position(select_joinpoints(source, pc)) ==
              position(select_joinpoints(source, PC(:xpath; xpath)))
    end

    # No candidate exists, so the bytes are those of building the predicates.
    function selection_bytes(count)
        tags = [Symbol("tag_", lpad(string(i), 6, '0')) for i = 1:count]
        pc = FilteredPointcut(
            PC(:xpath; xpath = "//call[@name='missing']"),
            Tuple(Tagged(tag) for tag in tags)
        )
        context = prepare_inspection_context(:(f(1)))
        function select()
            clear_selection_cache!(context)
            select_joinpoints(context, pc)
            nothing
        end
        select()
        minimum(@allocated(select()) for _ = 1:3)
    end
    @test selection_bytes(512) < 16 * selection_bytes(64)
end

@testset "Source ranges preserve integer precision through XPath" begin
    if Sys.WORD_SIZE == 64
        W = AspectWeaver.Weaving
        boundary = Int(1) << 53
        maximum = typemax(Int)
        lines = [
            1,
            boundary-1,
            boundary,
            boundary+1,
            boundary+2,
            10^16-1,
            10^16,
            maximum-1,
            maximum
        ]
        file = abspath("generated-source.jl")
        source = Expr(:toplevel)
        for (i, line) in enumerate(lines)
            push!(source.args, LineNumberNode(line, Symbol(file)), Expr(:call, :target, i))
        end
        calls = PC(:call_function; pattern = :target)
        xml = W.structure_index(source)
        for (lo, hi) in (
            (1, 1),
            (1, maximum),
            (boundary-1, boundary-1),
            (boundary, boundary),
            (boundary+1, boundary+1),
            (boundary+1, boundary+2),
            (boundary-1, boundary),
            (boundary-1, boundary+1),
            (10^16-1, 10^16),
            (maximum-1, maximum-1),
            (maximum, maximum),
            (maximum-1, maximum)
        )
            selected = calls & AtSource(file; first_line = lo, last_line = hi)
            for (pc, expected) in (
                (selected, filter(n -> lo <= n <= hi, lines)),
                (Except(calls, selected), filter(n -> !(lo <= n <= hi), lines))
            )
                @test [
                    o.location.line for o in select_joinpoints(source, pc).occurrences
                ] == expected
                plan = W.WalkPlan()
                @test W.plan_pointcut!(plan, pc)
                walk = W.structure_index(source; plan)
                positions = first.(W.selected_occurrences(xml, pc))
                @test positions == first.(W.selected_occurrences(walk, pc))
                @test positions == first.(W.selected_occurrences(xml, W.to_xpath(pc)))
                seen = Int[]
                weave(
                    source,
                    [
                        Aspect(
                            pc,
                            @AdviceBefore(
                                jp -> (
                                    push!(seen, jp.original_full_expr.args[2]);
                                    :(() -> 0)
                                )
                            )
                        )
                    ]
                )
                @test lines[seen] == expected
                preview = preview_weave(source, [Aspect(pc, @AdviceNothing())])
                @test [o.location.line for o in only(preview.selections).occurrences] == expected
            end
        end
    end
end

@testset "Source ranges above 2^53 exclude zero and negative lines in XPath" begin
    if Sys.WORD_SIZE == 64
        W = AspectWeaver.Weaving
        boundary = Int(1) << 53
        maximum = typemax(Int)
        lines = [
            -maximum,
            -10^18,
            -10^17,
            -10^16,
            -10^15,
            -1,
            0,
            1,
            boundary-1,
            boundary,
            boundary+1,
            10^16-1,
            10^16,
            maximum-1,
            maximum
        ]
        file = abspath("generated-source.jl")
        source = Expr(:toplevel, Expr(:call, :target, 0))
        for (i, line) in enumerate(lines)
            push!(source.args, LineNumberNode(line, Symbol(file)), Expr(:call, :target, i))
        end
        recorded = [nothing; lines]
        calls = PC(:call_function; pattern = :target)
        xml = W.structure_index(source)
        targets = first.(W.selected_occurrences(xml, calls))
        @test length(targets) == length(recorded)
        bounds = [1, boundary-1, boundary, boundary+1, 10^16, maximum-1, maximum]
        for lo in bounds, hi in bounds
            lo <= hi || continue
            inside = [!isnothing(n) && lo <= n <= hi for n in recorded]
            selected = calls & AtSource(file; first_line = lo, last_line = hi)
            for (pc, expected) in
                ((selected, targets[inside]), (Except(calls, selected), targets[.!inside]))
                plan = W.WalkPlan()
                @test W.plan_pointcut!(plan, pc)
                walk = W.structure_index(source; plan)
                @test first.(W.selected_occurrences(walk, pc)) == expected
                @test first.(W.selected_occurrences(xml, pc)) == expected
                @test first.(W.selected_occurrences(xml, W.to_xpath(pc))) == expected
            end
        end
    end
end

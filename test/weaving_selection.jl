@testset "Occurrence selection and nested weaving" begin
    fixture(body) = (init = quote
        events = Symbol[]
        f(x) = (push!(events, :f); x+1)
        g(x) = (push!(events, :g); x+1)
    end, body = body, observe = :(copy(events)))
    before(label) = @AdviceBefore(jp -> :(() -> push!(events, $(QuoteNode(label)))))
    run(body, aspects) =
        run_fixture(fixture(body); transform = ex -> public_weave(ex, aspects))
    for (selector, expected) in (
        ("(//call[@name='f'])[1]", [:before, :f, :f]),
        ("(//call[@name='f'])[last()]", [:f, :before, :f])
    )
        result = run(
            Expr(:block, :(f(1)), :(f(1))),
            [Aspect(@PointcutXPath(selector), before(:before))]
        )
        @test result.exception === nothing
        @test result.value == 2
        @test result.observation == expected
    end
    result =
        run(Expr(:block, :(f(f(1)))), [Aspect(@PointcutCallFunction(:f), before(:before))])
    @test result.exception === nothing
    @test result.value == 3
    @test result.observation == [:before, :before, :f, :f]
    parent = Aspect(@PointcutCallFunction(:g), before(:parent))
    child = Aspect(@PointcutCallFunction(:f), before(:child))
    for aspects in ([parent, child], [child, parent])
        result = run(Expr(:block, :(g(f(1)))), aspects)
        @test result.exception === nothing
        @test result.observation == [:parent, :child, :f, :g]
    end
    for selector in
        ("//call[@name='g']/call[@name='f']", "//call[@name='f'][parent::call[@name='g']]")
        result = run(
            Expr(:block, :(g(f(1))), :(f(1))),
            [Aspect(@PointcutXPath(selector), before(:child))]
        )
        @test result.exception === nothing
        @test result.observation == [:child, :f, :g, :f]
    end
    # Inserted calls are emitted only after all original selections are fixed.
    extra = @AdviceAppendBack(jp -> :(f(10)))
    result = run(Expr(:block, :(f(1))), [Aspect(@PointcutCallFunction(:f), extra), child])
    @test result.exception === nothing
    @test result.value == 11
    @test result.observation == [:child, :f, :f]
end

@testset "Advice ordering at one occurrence" begin
    aspects = map((:a, :b)) do label
        before = @AdviceBefore(
            jp -> :(() -> push!(events, $(QuoteNode(Symbol(label, :_before)))))
        )
        around = @AdviceRewrite(
            (jp, ex) -> quote
                push!(events, $(QuoteNode(Symbol(label, :_enter))))
                value = $ex
                push!(events, $(QuoteNode(Symbol(label, :_exit))))
                value
            end
        )
        after = @AdviceAfter(
            jp -> :(() -> push!(events, $(QuoteNode(Symbol(label, :_after)))))
        )
        Aspect(@PointcutExecutionFunction(:work), before & around & after)
    end
    result = run_fixture(
        semantic_fixture();
        transform = ex -> public_weave(ex, collect(aspects))
    )
    @test result.exception === nothing
    @test result.value == 41
    @test result.observation.events == [
        :a_before,
        :a_enter,
        :b_before,
        :b_enter,
        :start,
        :finish,
        :b_exit,
        :b_after,
        :a_exit,
        :a_after
    ]
end

@testset "Advice sharing an AST position receives its own joinpoint" begin
    # `x |> sqrt` selects both `|>` and `sqrt` at one position.
    fixture = (init = :(events = Any[]), body = quote
        x = 4.0
        x |> sqrt
    end, observe = :(copy(events)))
    seen = Any[]
    tagged(kind, tag) =
        kind == :around ? @AdviceRewrite((jp, ex) -> (push!(seen, (tag, jp.name)); ex)) :
        kind == :before ?
        @AdviceBefore(
            jp -> (push!(seen, (tag, jp.name)); :(() -> push!(events, $(QuoteNode(tag)))))
        ) :
        kind == :after ?
        @AdviceAfter(
            jp -> (push!(seen, (tag, jp.name)); :(() -> push!(events, $(QuoteNode(tag)))))
        ) :
        @AdviceAfterReturning(
            jp -> (push!(seen, (tag, jp.name)); :(r -> push!(events, $(QuoteNode(tag)))))
        )
    for kind in (:before, :after, :after_returning, :around), order in (identity, reverse)
        empty!(seen)
        aspects = order([
            Aspect(@PointcutCallFunction(:sqrt), tagged(kind, :sqrt)),
            Aspect(@PointcutCallFunction(:|>), tagged(kind, :pipe))
        ])
        result = run_fixture(fixture; transform = ex -> public_weave(ex, aspects))
        @test result.exception === nothing
        @test result.value == 2.0
        @test sort(seen) == [(:pipe, :|>), (:sqrt, :sqrt)]
        kind == :around || @test sort(result.observation) == [:pipe, :sqrt]
    end
    # WithArgs advice on one of the joinpoints still combines with NoArg advice on the other.
    withargs = @AdviceBeforeWithArgs(
        jp -> (
            push!(seen, (:withargs, jp.name));
            :((refs, args) -> push!(events, :withargs))
        )
    )
    empty!(seen)
    result = run_fixture(
        fixture;
        transform = ex -> public_weave(
            ex,
            [
                Aspect(@PointcutCallFunction(:sqrt), tagged(:before, :sqrt)),
                Aspect(@PointcutCallFunction(:|>), withargs)
            ];
            call_scope = :complete
        )
    )
    @test result.exception === nothing
    @test result.value == 2.0
    @test sort(seen) == [(:sqrt, :sqrt), (:withargs, :|>)]
    # Argument information cannot describe two different joinpoints at once.
    rejected = try
        public_weave(
            fixture.body,
            [
                Aspect(@PointcutCallFunction(:sqrt), withargs),
                Aspect(@PointcutCallFunction(:|>), withargs)
            ];
            call_scope = :complete
        )
        nothing
    catch err
        err
    end
    @test rejected isa ArgumentError
    @test occursin(
        "WithArgs advice for different joinpoints cannot share one AST position",
        rejected isa Exception ? sprint(showerror, rejected) : ""
    )
end

@testset "Repeated selectors retain occurrence and input identity" begin
    seen = Any[]
    before(label) = @AdviceBefore(jp -> begin
        push!(seen, (label, deepcopy(jp.original_arg_exprs)))
        :(() -> nothing)
    end)
    pc = @PointcutCallFunction(:f)
    transform =
        AspectWeaver.Weaving.weaver([Aspect(pc, before(:a)), Aspect(pc, before(:b))])
    for input in (:(f(1)), :(f(2)))
        original = deepcopy(input)
        selected = transform(input)
        AspectWeaver.Weaving.emit(selected, :repeated_selector)
        @test input == original
    end
    shared = :(f(3))
    input = Expr(:block, shared, shared)
    original = deepcopy(input)
    AspectWeaver.Weaving.emit(transform(input), :shared_occurrences)
    @test input == original
    @test seen == Any[
        (:a, Any[1]),
        (:b, Any[1]),
        (:a, Any[2]),
        (:b, Any[2]),
        (:a, Any[3]),
        (:b, Any[3]),
        (:a, Any[3]),
        (:b, Any[3])
    ]
end

@testset "Selection observers retain their per-aspect node view" begin
    pc = @PointcutCallFunction(:f)
    advice = @AdviceBefore(_ -> :(() -> nothing))
    records = WeaveDiagnostic[]
    context = AspectWeaver.Weaving.DiagnosticContext(records, true, false, nothing)
    observer(index, aspect, nodes, guards) = (aspect == 2 && pop!(nodes); nothing)
    input = Expr(:block, :(f(1)), :(f(2)))
    original = deepcopy(input)
    AspectWeaver.Weaving.weaver(
        [Aspect(pc, advice), Aspect(pc, advice)];
        context,
        selection_observer = observer
    )(
        input
    )
    @test input == original
    @test [d.selected_count for d in records] == [2, 1]
    @test [d.applied_count for d in records] == [2, 1]
    @test [p.position for p in records[1].locations] == [(1,), (2,)]
    @test [p.position for p in records[2].locations] == [(1,)]
end

@testset "Function-head predicates preserve signature boundaries" begin
    w = AspectWeaver.Weaving
    marker = AspectWeaver.Weaving.AttributeNode(:tag)
    signatures = Any[
        :value,
        7,
        LineNumberNode(4, :signature),
        QuoteNode(:(f(x))),
        Expr(:tuple, :x),
        Expr(:call, :f),
        :(f(x, y)),
        :(f(x)::Int),
        :(f(x) where T),
        :((f(x)::T) where T),
        Expr(:call, :f, marker, :x),
        Expr(:aj, nothing, :call, :f, :x, marker)
    ]
    for signature in signatures
        original = deepcopy(signature)
        expected = !isnothing(w.get_function_head(signature))
        @test w.has_function_head(signature) === expected
        @test signature == original
    end
    for signature in (Expr(:call), Expr(:(::)), Expr(:where), Expr(:where, Expr(:call)))
        error_from(f) =
            try
                f(signature)
                nothing
            catch err
                err
            end
        before = error_from(w.get_function_head)
        after = error_from(w.has_function_head)
        @test before isa BoundsError
        @test typeof(after) === typeof(before)
        @test sprint(showerror, after) == sprint(showerror, before)
    end
    signature = :(f(x, y)::Int where T)
    first = w.get_function_head(signature)
    second = w.get_function_head(signature)
    @test first[1] == :f
    @test first[2] == Any[:x, :y]
    @test first[2] !== second[2]
    push!(first[2], :output_only)
    @test second[2] == Any[:x, :y]
end

@testset "Runtime conditions read the information of their own occurrence" begin
    # `a, b = rhs` selects two assignments at one AST position; their references
    # differ only in the tuple position.
    fixture(body) = (
        init = quote
            events = Any[]
            mark(x) = (push!(events, (:rhs, x)); x)
            slot(info) = only(info.refs).value
            is_first(info) = (push!(events, (:guard, slot(info))); slot(info) == 1)
            is_second(info) = (push!(events, (:guard, slot(info))); slot(info) == 2)
        end,
        body = body,
        observe = :(copy(events))
    )
    destructure = :((a, b) = (mark(1), mark(2)))
    rhs = Any[(:rhs, 1), (:rhs, 2)]
    quiet(name) =
        Aspect(PC(:assignment; pattern = name), @AdviceBefore(_ -> :(() -> nothing)))
    guarded(name, condition) = Aspect(
        PC(:assignment; pattern = name) & condition,
        @AdviceBefore(_ -> :(() -> push!(events, $(QuoteNode(name)))))
    )
    withargs(name) = Aspect(
        PC(:assignment; pattern = name),
        @AdviceBeforeWithArgs(
            :typed,
            _ -> :((refs, value) ->
                    push!(events, ($(QuoteNode(name)), only(refs).value)))
        )
    )
    run(body, aspects) =
        run_fixture(fixture(body); transform = ex -> public_weave(ex, aspects))
    for (target, other, condition, index) in
        ((:b, :a, RuntimeIf(:is_second), 2), (:a, :b, RuntimeIf(:is_first), 1))
        guard = guarded(target, condition)
        # Neither the registration order nor unrelated advice changes the guard's input.
        for aspects in ([guard], [quiet(other), guard], [guard, quiet(other)])
            result = run(destructure, aspects)
            @test result.exception === nothing
            @test result.value == (1, 2)
            # The right-hand side is evaluated once, before the guard.
            @test result.observation == [rhs..., (:guard, index), target]
            @test Core.eval(result.scope, :((a, b))) == (1, 2)
        end
        # Advice that reads the same occurrence shares the guard's information.
        for aspects in ([withargs(target), guard], [guard, quiet(other), withargs(target)])
            result = run(destructure, aspects)
            @test result.exception === nothing
            @test sort(result.observation[3:end]; by = string) ==
                  sort([(:guard, index), target, (target, index)]; by = string)
            @test result.observation[1:2] == rhs
        end
    end
    # A type condition on the shared value is also bound to the occurrence it guards.
    typed = guarded(:b, RuntimeArgs(:Tuple))
    for aspects in ([typed], [quiet(:a), typed], [typed, quiet(:a)])
        result = run(destructure, aspects)
        @test result.exception === nothing
        @test result.observation == [rhs..., :b]
    end
    # One resolution cannot describe two occurrences at once.
    message = "Runtime argument information for different joinpoints cannot share one AST position"
    for aspects in (
        [withargs(:a), guarded(:b, RuntimeIf(:is_second))],
        [guarded(:b, RuntimeIf(:is_second)), withargs(:a)],
        [withargs(:a), guarded(:b, RuntimeArgs(:Tuple))],
        [guarded(:a, RuntimeIf(:is_first)), guarded(:b, RuntimeIf(:is_second))]
    )
        rejected = try
            public_weave(destructure, aspects)
            nothing
        catch err
            err
        end
        @test rejected isa ArgumentError
        @test occursin(message, rejected isa Exception ? sprint(showerror, rejected) : "")
    end
    # A control-flow condition reads no argument information.
    inside = quote
        f(n) = ((a, b) = (mark(n), mark(2n)); a + b)
        f(1)
    end
    entry = @PointcutExecutionFunction(:f)
    for aspects in (
        [withargs(:a), guarded(:b, CFlow(entry))],
        [guarded(:b, CFlow(entry)), withargs(:a)]
    )
        result = run_fixture(
            fixture(inside);
            transform = ex -> public_weave(ex, aspects; call_scope = :complete)
        )
        @test result.exception === nothing
        @test result.value == 3
        @test sort(result.observation; by = string) ==
              sort([rhs..., (:a, 1), :b]; by = string)
        @test result.observation[1:2] == rhs
    end
end

@testset "Keyword-definition field defaults are declarations" begin
    W = AspectWeaver.Weaving
    kwdef = quote
        Base.@kwdef struct Counter
            count::Int = make_count()
            label = "c"
        end
        Base.@kwdef mutable struct Inner
            v::Int = 1
            Inner(v) = (w = v + 1; new(w))
        end
    end
    # Field defaults are not assignments, by XPath or by a walk plan; their values and
    # inner constructor bodies are still executable code.
    for (pc, expected) in (
        (PC(:assignment; pattern = :count), 0),
        (PC(:assignment; pattern = :label), 0),
        (PC(:assignment; pattern = :v), 0),
        (PC(:assignment; pattern = :w), 1),
        (PC(:call_function; pattern = :make_count), 1),
        (@PointcutExecutionFunction(:Inner), 1)
    )
        xml = W.structure_index(kwdef)
        @test length(W.selected_occurrences(xml, pc, Dict{Any, Vector{W.EzXML.Node}}())) ==
              expected
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.structure_index(kwdef; plan)
        @test length(W.selected_occurrences(walk, pc, Dict{Any, Vector{Int}}())) == expected
    end
    @test isempty(
        W.selected_occurrences(
            W.structure_index(kwdef),
            @PointcutXPath("//assign[@name='count']"),
            Dict{Any, Vector{W.EzXML.Node}}()
        )
    )
    init = quote
        events = Any[]
        make_count() = (push!(events, :make_count); 1)
    end
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    # Constructed values are compared by their fields and constructor types.
    probe = quote
        a = Counter()
        b = Counter(count = 5)
        c = Counter(2, "d")
        d = Inner()
        e = Inner(v = 3)
        g = Inner(4)
        (
            (a.count, a.label),
            (b.count, b.label),
            (c.count, c.label),
            (d.v, e.v, g.v),
            nameof.(typeof.((a, d)))
        )
    end
    fixture = (; init, body = Expr(:block, kwdef, probe), observe = :(copy(events)))
    native = run_fixture(fixture)
    @test native.exception === nothing
    @test native.value === ((1, "c"), (5, "c"), (2, "d"), (2, 4, 5), (:Counter, :Inner))
    @test native.observation == [:make_count]
    for pc in (
        PC(:assignment; pattern = :count),
        @PointcutXPath("//assign[@name='count']"),
        PC(:assignment; pattern = :v)
    )
        result = compare_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test result.transformed.exception === nothing
        @test result.transformed.value === native.value
    end
    # Advice on a default's value runs only when a construction uses that default.
    for pc in (
        PC(:call_function; pattern = :make_count),
        @PointcutXPath("//call[@name='make_count']")
    )
        result =
            run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, before)]))
        @test result.exception === nothing
        @test result.value === native.value
        @test result.observation == [:before, :make_count]
    end
    # Inner constructor bodies keep their assignment joinpoints.
    result = run_fixture(
        fixture;
        transform = ex ->
            public_weave(ex, [Aspect(PC(:assignment; pattern = :w), before)])
    )
    @test result.exception === nothing
    @test result.value === native.value
    @test result.observation == [:make_count, :before, :before, :before]
end

@testset "A do block applied to a macro call is that macro call" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    init = quote
        events = Any[]
        g(x) = (push!(events, (:g, x)); x + 1)
        macro discard(block)
            7
        end
        macro apply1(f, rest...)
            :($(esc(f))(1, $(map(esc, rest)...)))
        end
    end
    fixture(body) = (; init, body, observe = :(copy(events)))
    # A macro call in do syntax and the same call with its callback as the first
    # argument, which is what Julia passes to the macro.
    forms = (
        (quote
            @discard() do x
                g(x)
            end
        end, quote
            @discard(x -> g(x))
        end, 7, []),
        (quote
            @apply1(2) do x, y
                g(y)
            end
        end, quote
            @apply1((x, y) -> g(y), 2)
        end, 3, [(:g, 2)])
    )
    selectors = (
        PC(:call_function),
        PC(:call_function; pattern = :g),
        PC(:call_function; pattern = Symbol("@discard")),
        PC(:call_function; pattern = Symbol("@apply1")),
        @PointcutXPath("//call"),
        @PointcutXPath("//call[@name='@discard' or @name='@apply1']"),
        @PointcutXPath("//macrocall/function/call[@name='g']")
    )
    walk_names(st, pc) = begin
        plan = W.WalkPlan()
        W.plan_pointcut!(plan, pc) || return nothing
        [n.name for (_, n) in W.selected_occurrences(W.structure_index(st; plan), pc)]
    end
    xml_names(st, pc) =
        [n.name for (_, n) in W.selected_occurrences(W.structure_index(st), pc)]
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    for (do_form, arrow_form, value, observation) in forms
        Base.remove_linenums!(do_form)
        Base.remove_linenums!(arrow_form)
        index = W.structure_index(do_form)
        # One macro call element whose child is the callback, as for the arrow form.
        @test length(E.findall("//macrocall", index.doc)) == 1
        @test length(
            E.findall("//macrocall/function[@syntax='do']/call[@name='g']", index.doc)
        ) == 1
        @test isempty(E.findall("//call[starts-with(@name, '@')]", index.doc))
        @test AspectWeaver.Weaving.listepath(do_form) ==
              AspectWeaver.Weaving.listepath(arrow_form)
        macrocalls = [n for (_, n) in values(index.occurrences) if n isa W.MacroCallNode]
        @test length(macrocalls) == 1
        @test only(macrocalls).full_expr == do_form.args[1]
        @test only(macrocalls).args ==
              [do_form.args[1].args[2]; do_form.args[1].args[1].args[3:end]]
        native = run_fixture(fixture(do_form))
        @test native.exception === nothing
        @test native.value === value
        @test native.observation == observation
        @test run_fixture(fixture(arrow_form)).value === value
        for pc in selectors
            names = xml_names(do_form, pc)
            @test names == xml_names(arrow_form, pc)
            @test all(==(:g), names)
            walked = walk_names(do_form, pc)
            isnothing(walked) || @test walked == names
            woven = run_fixture(
                fixture(do_form);
                transform = ex -> public_weave(ex, [Aspect(pc, before)])
            )
            arrow = run_fixture(
                fixture(arrow_form);
                transform = ex -> public_weave(ex, [Aspect(pc, before)])
            )
            @test woven.exception === nothing
            @test woven.value === value
            @test woven.observation == arrow.observation
            @test woven.observation == (
                isempty(names) || isempty(observation) ? observation :
                [:before; observation]
            )
            @test woven.input_unchanged
        end
    end
    # Advice on the macro call itself surrounds the whole do block, as for the arrow form.
    for (do_form, arrow_form, value, observation) in forms
        pc = @PointcutXPath("//macrocall")
        woven = run_fixture(
            fixture(do_form);
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        arrow = run_fixture(
            fixture(arrow_form);
            transform = ex -> public_weave(ex, [Aspect(pc, before)])
        )
        @test woven.exception === nothing
        @test woven.value === arrow.value === value
        @test woven.observation == arrow.observation == [:before; observation]
    end
    # A do block applied to an ordinary call remains that call.
    plain = quote
        map([1]) do x
            g(x)
        end
    end
    Base.remove_linenums!(plain)
    @test xml_names(plain, PC(:call_function)) == [:map, :g]
    @test walk_names(plain, PC(:call_function)) == [:map, :g]
    result = run_fixture(
        fixture(plain);
        transform = ex ->
            public_weave(ex, [Aspect(PC(:call_function; pattern = :map), before)])
    )
    @test result.exception === nothing
    @test result.value == [2]
    @test result.observation == [:before, (:g, 1)]
    # WithArgs advice on every call does not see the macro call.
    seen = Any[]
    with_args = @AdviceBeforeWithArgs(
        jp -> (push!(seen, jp.name); :(info -> push!(events, info.args)))
    )
    for body in (quote
        @discard() do x
            x
        end
    end, quote
        @discard(x -> x)
    end)
        result = run_fixture(
            fixture(body);
            transform = ex -> public_weave(ex, [Aspect(PC(:call_function), with_args)])
        )
        @test result.exception === nothing
        @test result.value === 7
        @test result.observation == []
    end
    @test isempty(seen)
end

@testset "A tuple callee is one called value" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    init = quote
        events = Any[]
        struct Left end
        struct Right end
        left = Left()
        right = Right()
        pair = (left, right)
        (t::Tuple{Left, Right})(x) = (push!(events, (:pair, x)); x + 1)
        (l::Left)(x) = (push!(events, (:left, x)); 10x)
    end
    fixture(body) = (; init, body, observe = :(copy(events)))
    names(st, pc) = [n.name for (_, n) in W.selected_occurrences(W.structure_index(st), pc)]
    walk_names(st, pc) = begin
        plan = W.WalkPlan()
        W.plan_pointcut!(plan, pc) || return nothing
        [n.name for (_, n) in W.selected_occurrences(W.structure_index(st; plan), pc)]
    end
    # Each tuple form and the same call through the name `pair`.
    forms = (
        (:((left, right)(2)), :(pair(2)), 3),
        (:(((left, right)::Tuple)(2)), :(pair(2)), 3),
        (:(2 |> (left, right)), :(2 |> pair), 3),
        (:(((left, right)::Tuple)[1](2)), :(pair[1](2)), 20)
    )
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    around = @AdviceAround(jp -> :(proceed -> (push!(events, :around); proceed())))
    with_args =
        @AdviceBeforeWithArgs(jp -> :((refs, info) -> push!(events, (:args, info.args))))
    for (tuple_form, named_form, value) in forms
        native = run_fixture(fixture(tuple_form))
        @test native.exception === nothing
        @test isequal(native.value, value)
        @test typeof(native.value) == typeof(value)
        named = names(named_form, PC(:call_function))
        # One nameless call where the named form calls `pair`.
        @test names(tuple_form, PC(:call_function)) == replace(named, :pair => nothing)
        @test walk_names(tuple_form, PC(:call_function)) ==
              names(tuple_form, PC(:call_function))
        for pattern in (:left, :right)
            pc = PC(:call_function; pattern)
            @test isempty(names(tuple_form, pc))
            @test walk_names(tuple_form, pc) == []
        end
        @test length(E.findall("//call", W.structure_index(tuple_form).doc)) ==
              length(named)
        # Around and WithArgs reject a pipe's two selected calls, as for any pipe.
        pipe = Meta.isexpr(tuple_form, :call) && tuple_form.args[1] === :|>
        for advice in (pipe ? (before,) : (before, around, with_args))
            woven = run_fixture(
                fixture(tuple_form);
                transform = ex -> public_weave(
                    ex,
                    [Aspect(PC(:call_function), advice)];
                    call_scope = :complete
                )
            )
            reference = run_fixture(
                fixture(named_form);
                transform = ex -> public_weave(
                    ex,
                    [Aspect(PC(:call_function), advice)];
                    call_scope = :complete
                )
            )
            @test woven.exception === nothing
            @test isequal(woven.value, value)
            @test typeof(woven.value) == typeof(value)
            @test woven.observation == reference.observation
            @test woven.input_unchanged
        end
    end
    # A dotted call of a tuple is one nameless broadcast call; Julia's broadcast rejects
    # the tuple as a function, and so does the woven call, after the Advice.
    dotted = :((left, right).([1, 2]))
    @test names(dotted, PC(:call_function)) == [nothing]
    @test walk_names(dotted, PC(:call_function)) == [nothing]
    @test isempty(names(dotted, PC(:call_function; pattern = :left)))
    @test walk_names(dotted, PC(:call_function; pattern = :left)) == []
    native = run_fixture(fixture(dotted))
    woven = run_fixture(
        fixture(dotted);
        transform = ex -> public_weave(ex, [Aspect(PC(:call_function), before)])
    )
    @test native.exception !== nothing
    @test woven.exception_type === native.exception_type
    @test woven.observation == [:before]
    # A tuple that is not callable fails as natively, after Advice before the call.
    # Each fixture has its own types, so values compare by their type names.
    type_names(x) = map(nameof ∘ typeof, x)
    native = run_fixture(fixture(:((right, left)(2))))
    @test native.exception isa MethodError
    @test type_names(native.exception.f) == (:Right, :Left)
    for advice in (before, around)
        woven = run_fixture(
            fixture(:((right, left)(2)));
            transform = ex -> public_weave(
                ex,
                [Aspect(PC(:call_function), advice)];
                call_scope = :complete
            )
        )
        @test woven.exception_type === native.exception_type
        @test type_names(woven.exception.f) == (:Right, :Left)
        @test woven.observation == [advice === before ? :before : :around]
    end
    # A tuple under a type assertion is also a computed base of a reference.
    for body in (:(((left, right)::Tuple)[1]), :((left, right)[1]))
        @test isempty(names(body, PC(:reference; pattern = :left)))
        @test walk_names(body, PC(:reference; pattern = :left)) == []
        @test names(body, PC(:reference)) == [nothing]
        @test walk_names(body, PC(:reference)) == [nothing]
        woven = run_fixture(
            fixture(body);
            transform = ex -> public_weave(ex, [Aspect(PC(:reference), before)])
        )
        @test woven.exception === nothing
        @test nameof(typeof(woven.value)) == :Left
        @test nameof(typeof(run_fixture(fixture(body)).value)) == :Left
        @test woven.observation == [:before]
    end
    # A destructuring target keeps each of its names.
    for body in (:((x, y) = (1, 2)), :((x, y)::Tuple = (1, 2)))
        @test names(body, PC(:assignment)) == [:x, :y]
        @test walk_names(body, PC(:assignment)) == [:x, :y]
        @test names(body, PC(:assignment; pattern = :y)) == [:y]
    end
end

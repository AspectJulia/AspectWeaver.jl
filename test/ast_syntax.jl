@testset "Update operators and public semantics" begin
    operators = [
        "+=",
        "-=",
        "*=",
        "/=",
        "//=",
        "\\=",
        "^=",
        "÷=",
        "%=",
        "|=",
        "&=",
        "⊻=",
        "<<=",
        ">>=",
        ">>>="
    ]
    for op in operators
        ex = Meta.parse("x $op f()")
        index = AspectWeaver.Weaving.structure_index(ex)
        @test length(AspectWeaver.Weaving.selected_occurrences(index, "//assign[@op]")) == 1
        @test length(
            AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='f']")
        ) == 1
    end
    fixture = (
        init = quote
            events = Symbol[]
            arr = [10, 20]
            idx() = (push!(events, :idx); 2)
            rhs() = (push!(events, :rhs); arr[2] = 100; 7)
        end,
        body = Expr(:block, :(arr[idx()] += rhs())),
        observe = :((copy(arr), copy(events)))
    )
    noop = @AdviceBeforeWithArgs(:mutable, jp -> :((refs, value, op) -> nothing))
    result = compare_fixture(
        fixture;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutXPath("//assign[@op]"), noop)])
    )
    @test result.transformed.exception === nothing
    @test result.transformed.value == 27
    @test result.transformed.observation == ([10, 27], [:idx, :rhs])
end

@testset "Generator body and ranges" begin
    for expression in (
        :([f(x) for x in range1()]),
        :(collect(f(x) for x in range1())),
        :([f(x+y) for x in range1(), y in range2()])
    )
        index = AspectWeaver.Weaving.structure_index(expression)
        for name in (:f, :range1)
            @test length(
                AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='$name']")
            ) == 1
        end
        @test length(
            AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='range2']")
        ) == (occursin("range2", string(expression)) ? 1 : 0)
        fixture = (
            init = quote
                events = Symbol[]
                hits = Ref(0)
                range1() = (push!(events, :range1); 1:2)
                range2() = (push!(events, :range2); 3:4)
                f(x) = (push!(events, :f); 2x)
                targets = (; f)
            end,
            body = Expr(:block, expression),
            observe = :(copy(events))
        )
        noop =
            @AdviceBeforeWithArgs(:mutable, jp -> :((refs, args) -> (hits[] += 1; nothing)))
        # Keep the original generator syntax and its intentional bounded rejection.
        rejected = try
            public_weave(
                fixture.body,
                [Aspect(@PointcutCallFunction(:f), noop)];
                call_scope = :complete
            )
            nothing
        catch err
            err
        end
        @test rejected isa ArgumentError
        @test occursin(
            "unsupported binding or expansion construct in enclosing scope",
            rejected isa Exception ? sprint(showerror, rejected) : ""
        )
        # A property callee has a known native read point even inside a generator.
        function qualify_f!(ex)
            ex isa Expr || return ex
            ex.head == :call && ex.args[1] == :f && (ex.args[1] = :(targets.f))
            foreach(qualify_f!, ex.args)
            ex
        end
        runtime_fixture = merge(fixture, (body = qualify_f!(deepcopy(fixture.body)),))
        @test run_fixture(runtime_fixture).value == run_fixture(fixture).value
        @test run_fixture(runtime_fixture).observation == run_fixture(fixture).observation
        result = compare_fixture(
            runtime_fixture;
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutXPath(
                            "//call[@name='targets' or @name='range1' or @name='range2']"
                        ),
                        noop
                    )
                ];
                call_scope = :complete
            )
        )
        @test result.transformed.exception === nothing
        @test Core.eval(result.transformed.scope, :(hits[])) ==
              length(result.transformed.observation)
    end
end

@testset "Where, parametric struct and qualified method" begin
    body = quote
        function work(x::T) where T
            identity(x)
        end
        struct Box{T} <: Any
            value::T
            Box(x::T) where T = new{T}(identity(x))
        end
        function LocalMethods.work(x::Int)
            identity(x+1)
        end
        (work(3), Box(4).value, LocalMethods.work(5))
    end
    index = AspectWeaver.Weaving.structure_index(body)
    for path in (
        "//function[@name='work']",
        "//struct[@name='Box']",
        "//function[@name='LocalMethods.work']"
    )
        @test length(AspectWeaver.Weaving.selected_occurrences(index, path)) == 1
    end
    @test length(
        AspectWeaver.Weaving.selected_occurrences(index, "//call[@name='identity']")
    ) == 3
    initialization = Expr(:toplevel, :(module LocalMethods
    events = Symbol[]
    function work end
    end), :(events = LocalMethods.events))
    fixture = (init = initialization, body = body, observe = :(copy(events)))
    before = @AdviceBefore(jp -> :(() -> push!(events, :entered)))
    result = run_fixture(
        fixture;
        transform = ex -> public_weave(
            ex,
            [
                Aspect(
                    @PointcutXPath("//function[@name='work' or @name='LocalMethods.work']"),
                    before
                )
            ]
        )
    )
    @test result.exception === nothing
    @test result.value == (3, 4, 6)
    @test result.observation == [:entered, :entered]
    # Scalar method bodies can also carry execution advice.
    scalar = Expr(:block, Expr(:(=), Expr(:call, :scalar, :x), :x), :(scalar(7)))
    result = run_fixture(
        (init = :(events=Symbol[]), body = scalar, observe = :(copy(events)));
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutExecutionFunction(:scalar), before)])
    )
    @test result.exception === nothing
    @test result.value == 7
    @test result.observation == [:entered]
end

@testset "Macro declaration and expansion" begin
    definition = quote
        macro echo_value(x)
            identity(esc(x))
        end
    end
    index = AspectWeaver.Weaving.structure_index(definition)
    @test length(
        AspectWeaver.Weaving.selected_occurrences(index, "//macro[@name='echo_value']")
    ) == 1
    @test length(
        AspectWeaver.Weaving.selected_occurrences(index, "//macro/call[@name='identity']")
    ) == 1
    scope = Module(gensym(:MacroFixture))
    Core.eval(scope, :(events=Symbol[]))
    aspects = [
        Aspect(@PointcutXPath("//macro"), @AdviceRewrite((jp, ex) -> ex)),
        Aspect(
            @PointcutCallFunction(:identity),
            @AdviceBefore(jp -> :(() -> push!(events, :expanded)))
        )
    ]
    Core.eval(scope, public_weave(definition, aspects))
    @test Core.eval(scope, :(@echo_value 42)) == 42
    @test Core.eval(scope, :(events)) == [:expanded]
    @test_throws ArgumentError AspectWeaver.Weaving.structure_index(
        Expr(:function, :unsupported, Expr(:block))
    )
    @test_throws ArgumentError AspectWeaver.Weaving.structure_index(
        Expr(:struct, false, 1, Expr(:block))
    )
end

@testset "Anonymous-function and do-block parameters are signatures" begin
    # Parameter lists are metadata, not assignment/call joinpoints.
    init = quote
        events = Any[]
        h() = (push!(events, :h); 10)
    end
    lambda = (init, body = quote
        g = (a, b = h()) -> a + b
        (g(1), g(1, 5))
    end, observe = :(copy(events)))
    hits = Ref(0)
    count_before = @AdviceBefore(jp -> (hits[] += 1; :(() -> nothing)))
    for pc in (@PointcutAssignment(:b), @PointcutCallFunction(:h))
        hits[] = 0
        result = compare_fixture(
            lambda;
            transform = ex -> public_weave(ex, [Aspect(pc, count_before)])
        )
        @test result.transformed.exception === nothing
        @test result.transformed.value == (11, 6)
        @test hits[] == 0
    end
    doblock = (init, body = quote
        map([1, 2]) do y
            y = y + h()
            y
        end
    end, observe = :(copy(events)))
    hits[] = 0
    result = compare_fixture(
        doblock;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutAssignment(:y), count_before)])
    )
    @test result.transformed.exception === nothing
    @test hits[] == 1 # only the body assignment is a joinpoint
    # Bodies remain selectable.
    hits[] = 0
    compare_fixture(
        lambda;
        transform = ex ->
            public_weave(ex, [Aspect(@PointcutCallFunction(:+), count_before)])
    )
    @test hits[] == 1
    for (signature, expected) in (
        (:((a, b = h()) -> a + b), [:a => false, :b => true]),
        (:((x = 1) -> x), [:x => true]),
        (:((a::Int, xs...) -> a), [:a => false, :xs => false])
    )
        paths = AspectWeaver.Weaving.listepath(signature)
        for (i, (name, default)) in enumerate(expected)
            @test occursin("[@arg$(i)_name='$name']", paths[1])
            @test occursin("[@arg$(i)_default='$default']", paths[1])
        end
    end
    keyword = AspectWeaver.Weaving.listepath(
        Expr(:->, Expr(:block, :a, Expr(:(=), :b, 1)), Expr(:block, :a))
    )
    @test occursin("[@arg2_kind='kw'][@arg2_name='b']", keyword[1])
    @test occursin("[@arg2_default='true']", keyword[1])
end

@testset "Anonymous-function defaults match execution conditions" begin
    # `=` defaults match hasdefault and are named for WithArgs.
    index = AspectWeaver.Weaving.structure_index(Expr(:block, :((a, b = 2) -> a + b)))
    unnamed = "[not(@name)]"
    pc = @PointcutExecutionFunction("", [AAny(:a), AAny(:b; hasdefault = true)])
    @test length(
        AspectWeaver.Weaving.selected_occurrences(
            index,
            AspectWeaver.to_xpath(pc) * unnamed
        )
    ) == 1
    nodefault = @PointcutExecutionFunction("", [AAny(:a), AAny(:b)])
    @test isempty(
        AspectWeaver.Weaving.selected_occurrences(
            index,
            AspectWeaver.to_xpath(nodefault) * unnamed
        )
    )
    fixture = (
        init = :(events=Any[]),
        body = :(g = (a, b = 2) -> a+b; g(3)),
        observe = :(copy(events))
    )
    before =
        @AdviceBeforeWithArgs(:mutable, jp -> :(info -> push!(events, copy(info.args))))
    selected =
        Aspect(@PointcutXPath("//function[not(@name)][@arg2_default='true']"), before)
    result = run_fixture(fixture; transform = ex -> public_weave(ex, [selected]))
    @test result.exception === nothing
    @test result.value == 5
    @test result.observation == [[3, 2]]

end

@testset "Binding positions are not assignment joinpoints" begin
    # Let/for/generator variables, declarations and named-tuple
    # fields bind names; replacing them with an advice block would change the syntax.
    init = quote
        events = Any[]
        r(n) = (push!(events, (:r, n)); 1:n)
        v(n) = (push!(events, (:v, n)); n)
    end
    cases = [
        (:x, quote
            let x = v(1)
                x + 1
            end
        end),
        (:y, quote
            let x = v(1), y = x + v(2)
                x + y
            end
        end),
        (:i, quote
            (() -> (s = 0; for i in r(3)
                s += i
            end; s))()
        end),
        (:j, quote
            (() -> (s = 0; for i in r(2), j in r(2)
                s += i * j
            end; s))()
        end),
        (:i, quote
            sum(i for i in r(3))
        end),
        (:i, quote
            [i for i in r(3) if i > 1]
        end),
        (:g, quote
            (() -> (global g = v(3); g))()
        end),
        (:z, quote
            (() -> (local z = v(4); z))()
        end),
        (:c, quote
            const c = v(7)
            c
        end),
        (:q, quote
            const global q = v(8)
            q
        end),
        (:a, quote
            (a = v(1), b = v(2)).a
        end)
    ]
    hits = Ref(0)
    count_before = @AdviceBefore(jp -> (hits[] += 1; :(() -> nothing)))
    trace = @AdviceBefore(jp -> :(() -> push!(events, :advice)))
    for (name, body) in cases
        fixture = (init, body, observe = :(copy(events)))
        hits[] = 0
        result = compare_fixture(
            fixture;
            transform = ex ->
                public_weave(ex, [Aspect(@PointcutAssignment(name), count_before)])
        )
        @test result.transformed.exception === nothing
        @test hits[] == 0
        # Values bound by the declaration remain ordinary code, evaluated once in order.
        for callee in (:r, :v)
            selected = run_fixture(
                fixture;
                transform = ex ->
                    public_weave(ex, [Aspect(@PointcutCallFunction(callee), trace)])
            )
            @test selected.exception === nothing
            @test isequal(selected.value, result.original.value)
            @test filter(e -> e != :advice, selected.observation) ==
                  result.original.observation
            @test count(==(:advice), selected.observation) ==
                  count(e -> e isa Tuple && e[1] == callee, result.original.observation)
        end
    end
    # Assignments inside a let body or loop body are still joinpoints.
    hits[] = 0
    body = quote
        let x = 1
            x = x + 1
            x
        end
    end
    compare_fixture(
        (init, body, observe = :(copy(events)));
        transform = ex -> public_weave(ex, [Aspect(@PointcutAssignment(:x), count_before)])
    )
    @test hits[] == 1
end

@testset "Extraction leaves definition syntax unchanged" begin
    W = AspectWeaver.Weaving
    for (ex, first_index) in (
        (:(
            for i in xs
                ;f(i);
            end
        ), 2),
        (:(function f(x)
            ;g(x);
        end), 2),
        (Meta.parse("module ChildTail; f(x) = g(x); end"), 3),
        (:(struct ChildTail
            ;x::Int;
        end), 3),
        (:(macro childtail(x)
            ;esc(x);
        end), 2),
        (:(x -> f(x)), 2)
    )
        original = deepcopy(ex)
        W.extract(ex)
        @test ex == original
        @test !isempty(W.structure_index(ex).occurrences)
    end
end

@testset "Line numbers in quoted data are kept" begin
    parsed = Meta.parse("""
    begin
        plain = () -> quote
            f
        end
        nested = () -> quote
            g
            quote
                h
                \$(\$(:(k)))
            end
        end
        spliced = () -> quote
            a
            \$(begin
                b = :(c)
                b
            end)
            \$(quote
                d
            end)
        end
        inert = () -> INERT
        function body()
            x = 1
            x + 1
        end
        (plain(), nested(), spliced(), inert(), body())
    end
    """)
    inert = Expr(:inert, Expr(:block, LineNumberNode(7, :inert), :e))
    splice(x) = x === :INERT ? inert : x isa Expr ? Expr(x.head, map(splice, x.args)...) : x
    parsed = splice(parsed)
    run(ex) = Base.invokelatest(Core.eval, Module(gensym(:QuotedLines)), ex)
    native = run(parsed)
    @test native[4] == inert.args[1]
    # Lines in code: outside quotes, or in a `$` back at the code level.
    function code_line(ex, interpolated = false, depth = 0, spliced = false)
        ex isa Expr && ex.head !== :inert || return false
        inner = ex.head === :quote ? depth + 1 : ex.head === :$ ? max(depth - 1, 0) : depth
        into = spliced || ex.head === :$ && depth == 1
        counted = depth == 0 && (spliced || !interpolated) && ex.head === :block
        counted && any(a -> a isa LineNumberNode, ex.args) && return true
        any(a -> code_line(a, interpolated, inner, into), ex.args)
    end
    @test code_line(parsed, true)
    for preserve in (false, true)
        output = weave(parsed; config = AspConfig(preserve_linenumbernodes = preserve))
        @test run(output) == native
        @test code_line(output) == preserve
        @test code_line(output, true) == preserve
    end
end
@testset "Trailing empty blocks keep the value nothing" begin
    run(ex) = Base.invokelatest(Core.eval, Module(gensym(:EmptyTail)), ex)
    line = LineNumberNode(1, :none)
    inputs = [
        Expr(:block, 42, Expr(:block)),
        Expr(:block, 42, Expr(:block, Expr(:block, Expr(:block)))),
        Expr(:block, 42, Expr(:block, line, Expr(:block, line))),
        Expr(:toplevel, 42, Expr(:toplevel)),
        Expr(:toplevel, 42, Expr(:toplevel, Expr(:block, line))),
        Expr(:block, 42, Expr(:toplevel, Expr(:block)), line)
    ]
    for ex in inputs
        @test run(ex) === nothing
        for preserve in (false, true)
            config = AspConfig(preserve_linenumbernodes = preserve)
            @test run(weave(ex, Aspect[]; config)) === nothing
        end
    end
    # A non-final empty block still leaves no statement.
    @test weave(Expr(:block, Expr(:block), 42), Aspect[]).args == Any[42]
    @test weave(Expr(:block, 42), Aspect[]).args == Any[42]
    @test isempty(weave(Expr(:block, Expr(:block)), Aspect[]).args)

    back = Aspect(@PointcutCallFunction(:identity), @AdviceAppendBack(jp -> Expr(:block)))
    macro_run(ex) = Base.invokelatest(Core.eval, @__MODULE__, ex)
    @test run(:(identity(1))) === 1
    @test run(weave(:(identity(1)), [back])) === nothing
    @test run(weave(Expr(:block, :(identity(1))), [back])) === nothing
    @test run(weave(:(f() = identity(1); f()), [back])) === nothing
    @test macro_run(:(@weave [$back] identity(1))) === nothing
    @test macro_run(:(@weave Aspect[] begin
        42
        begin
            begin end
        end
    end)) === nothing
end

@testset "Parametric type aliases are declarations" begin
    # `Alias{T} = Vector{T}` declares an alias like its `const` form; neither is an
    # assignment joinpoint, and the alias is usable after weaving.
    body = quote
        Pairs{T} = Vector{Pair{Symbol, T}}
        const Boxes{T} = Vector{Ref{T}}
        Pairs{Int}() isa Vector{Pair{Symbol, Int}} && Boxes{Int}() isa Vector{Ref{Int}}
    end
    assigned = @AdviceBefore(jp -> :(() -> push!(events, :assigned)))
    result = run_fixture(
        (; init = :(events = Any[]), body, observe = :(copy(events)));
        transform = ex -> public_weave(ex, [Aspect(@PointcutAssignment(""), assigned)])
    )
    @test result.exception === nothing
    @test result.value === true
    @test result.observation == []
    @test isempty(select_joinpoints(body, @PointcutAssignment("")).occurrences)
end

@testset "Declared and macro-bound assignments are not joinpoints" begin
    assign = @AdviceBefore(jp -> :(() -> push!(events, :assign)))
    reference = @AdviceBefore(jp -> :(() -> push!(events, :reference)))
    cases = [
        # `global x += v` and `local x += v` declare, as `global x = v` does.
        (
            quote
                acc = 0
                function bump()
                    global acc += 2
                end
                bump()
                let
                    global acc *= 10
                end
                acc
            end,
            [Aspect(PC(:update_assignment; pattern = :acc), assign)],
            20
        ),
        # The type of a typed target or declaration is syntax, as in a signature.
        (
            quote
                function h()
                    v::Base.Int = 2
                    local u::Vector{Base.Int}
                    u = [v]
                    a::Base.Int, b = (1, 2)
                    v + only(u) + a + b
                end
                h()
            end,
            [Aspect(PC(:reference_struct; pattern = :Base), reference)],
            7
        ),
        # `@enum` members, a documented assignment and logging keywords declare names.
        (
            quote
                @enum Color red = 1 blue = 2
                "documented"
                G = 5
                Base.CoreLogging.with_logger(Base.CoreLogging.NullLogger()) do
                    @info "message" key = 3
                end
                Int(blue) + G
            end,
            [Aspect(PC(:assignment), assign)],
            7
        )
    ]
    for (body, aspects, value) in cases
        result = run_fixture(
            (; init = :(events = Any[]), body, observe = :(copy(events)));
            transform = ex -> public_weave(ex, aspects; call_scope = :complete)
        )
        @test result.exception === nothing
        @test result.value == value
        @test result.observation == []
    end
    # A block that declares a local stays one top-level statement.
    nested = quote
        a = [1, 2]
        begin
            local tmp = a[1] + a[2]
            r = tmp * 10
        end
        r
    end
    result = run_fixture(
        (; init = :(events = Any[]), body = nested, observe = :(copy(events)));
        transform = ex ->
            public_weave(ex, [Aspect(PC(:assignment; pattern = :r), assign)])
    )
    @test result.exception === nothing
    @test result.value == 30
    @test result.observation == [:assign]
end

@testset "Module values in the input are kept, not copied" begin
    # An expanded `@enum` or an interpolation can hold a Module object, which
    # `deepcopy` refuses; the fixture helpers copy too, so this test weaves directly.
    body = Expr(:block, :(m = $(Base.Math)), :(m.pi > 3))
    aspects =
        [Aspect(@PointcutAssignment(:m), @AdviceBefore(jp -> :(() -> push!(events, :m))))]
    scope = Module(gensym(:ModuleValue))
    Core.eval(scope, :(events = Any[]))
    woven = weave(body, aspects)
    @test Core.eval(scope, woven) === true
    @test Core.eval(scope, :(events)) == [:m]
    @test body.args[1].args[2] === Base.Math
end

@testset "Values holding a Module are kept, not copied" begin
    # Base refuses to deepcopy a Module anywhere inside a value, as an expanded
    # docstring holds `:module => M` in a Dict.
    meta = Dict{Symbol, Any}(:module => Base.Math, :path => "x.jl")
    pair = :module => Base.Math
    input = Expr(
        :block,
        :(record = $meta),
        :(entry = $pair),
        :(identity(record[:module]) === entry.second)
    )
    aspects =
        [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))]
    for strict in (true, false)
        woven = weave(input, aspects; strict)
        @test Core.eval(Module(gensym(:Held)), woven) === true
    end
    @test AspectWeaver.Weaving.ast_deepcopy(input) !== input
end

@testset "A local inside non-scoping syntax keeps its block whole" begin
    for body in (quote
        begin
            if true
                local x = 1
            end
            x
        end
    end, quote
        begin
            begin
                local y = 2
            end
            y * 1
        end
    end)
        result = run_fixture(
            (; init = :(events = Any[]), body, observe = :(copy(events)));
            transform = ex -> public_weave(
                ex,
                [
                    Aspect(
                        @PointcutCallFunction(:identity),
                        @AdviceBefore(jp -> :(() -> nothing))
                    )
                ]
            )
        )
        @test result.exception === nothing
        @test result.value in (1, 2)
    end
end

@testset "Updates and type expressions in tuple elements run and are joinpoints" begin
    body = quote
        x = 1
        t = (x += 1, 2)
        v = [1]
        u = (v .+= 1, 3)
        w = (1, x::typeof(identity(1)))
        (t, u, w)
    end
    result = run_fixture(
        (; init = :(events = Any[]), body, observe = :(copy(events)));
        transform = ex -> public_weave(
            ex,
            [
                Aspect(
                    PC(:update_assignment; pattern = :x),
                    @AdviceBefore(jp -> :(() -> push!(events, :update)))
                ),
                Aspect(
                    @PointcutCallFunction(:identity),
                    @AdviceBefore(jp -> :(() -> push!(events, :call)))
                )
            ]
        )
    )
    @test result.exception === nothing
    @test result.value == ((2, 2), ([2], 3), (1, 2))
    @test result.observation == [:update, :call]
end

@testset "Nested containers holding a Module keep their aliasing" begin
    inner = Any[1, Base.Math]
    outer = Any[inner]
    input = Expr(:block, :(a = $outer), :(b = $inner), :((a[1] === b, b[1], identity(1))))
    aspects =
        [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))]
    woven = weave(input, aspects)
    @test Core.eval(Module(gensym(:Aliased)), woven) == (true, 1, 1)
    @test inner == Any[1, Base.Math] && outer == Any[inner]
end

@testset "Local detection sees through macros and flattens the input itself" begin
    # A macro opens no scope, so a `local` inside `@static if` spans the block.
    nested = Expr(:block, :(x = 10), :(
        begin
            @static if true
                local x = 1
            end
            y = x + 1
        end
    ), :((x, y)))
    native = Core.eval(Module(gensym(:Native)), Expr(:toplevel, nested.args...))
    @test Core.eval(Module(gensym(:Woven)), weave(nested, Aspect[])) == native
    # The input block is a sequence of top-level statements: a `local` inside a
    # short-form function body does not keep it whole, so its module is at top level.
    root = quote
        g() = (local z = 1; z)
        module A
        f() = 1
        end
        (g(), A.f())
    end
    @test Core.eval(Module(gensym(:Root)), weave(root, Aspect[])) == (1, 1)
    @test length(weave(root, Aspect[]).args) > 1
end

@testset "Containers holding a Module are copied with the Module passing through" begin
    w = Any[1]
    d = Dict{Symbol, Any}(:module => Base.Math, :v => w)
    input = Expr(:block, :(a = $d), :(b = $w), :((a[:v] === b, a[:module], identity(1))))
    aspects =
        [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))]
    woven = weave(input, aspects)
    copied =
        woven.args[findfirst(a->Meta.isexpr(a, :(=))&&a.args[1]==:a, woven.args)].args[2]
    @test copied !== d && copied[:v] !== w
    @test Core.eval(Module(gensym(:Copied)), woven) == (true, Base.Math, 1)
    # A set holding a Module, and on Julia 1.11+ a Memory, are shared as they are.
    held = Any[Base.IdSet{Any}([Base.Math])]
    isdefined(Base, :Memory) && push!(held, Memory{Any}([Base.Math]))
    for value in held
        shared = weave(Expr(:block, :(identity($value))), aspects)
        @test Core.eval(Module(gensym(:Shared)), shared) === value
    end
end

@testset "Immutable values holding a Module are rebuilt, not shared" begin
    inner = :(identity(1))
    v = [1, 2]
    input = Expr(:toplevel, Expr(:call, :identity, (Base.Math, v)), inner, :(identity($v)))
    copied = AspectWeaver.Weaving.copy_input(input)
    @test copied.args[2] !== inner && copied.args[2] == inner
    pair = copied.args[1].args[2]
    @test pair[1] === Base.Math && pair[2] !== v && pair[2] == v
    # The two occurrences of `v` stay one object in the copy.
    @test pair[2] === copied.args[3].args[2]
    aspects =
        [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))]
    preview = preview_weave(input, aspects)
    @test preview.rawinput.args[2] !== inner
    @test Core.eval(Module(gensym(:Rebuilt)), weave(input, aspects)) == v
end

@testset "A mutable leaf repeated at every joinpoint is copied once" begin
    state = Ref{Any}([Any[i] for i = 1:50])
    calls = [:(push!($state[][$(mod1(i, 50))], $i)) for i = 1:200]
    input = Expr(:block, calls..., :(length($state[])))
    copied = AspectWeaver.Weaving.copy_input(input)
    refs = [a.args[2].args[1].args[1] for a in copied.args[1:200]]
    @test all(r -> r === refs[1], refs)
    @test refs[1] !== state && refs[1][] !== state[] && refs[1][] == state[]
    aspects = [Aspect(@PointcutCallFunction(:push!), @AdviceBefore(jp -> :(() -> nothing)))]
    @test Core.eval(Module(gensym(:Repeated)), weave(input, aspects)) == 50
end

@testset "Distinct wrappers of one shared value are scanned once" begin
    shared = Any[Any[i] for i = 1:200]
    boxes = [Ref{Any}(shared) for _ = 1:300]
    input =
        Expr(:block, [:(identity($(boxes[i])[][1])) for i = 1:300]..., :(length($shared)))
    copied = AspectWeaver.Weaving.copy_input(input)
    inner = [a.args[2].args[1].args[1][] for a in copied.args[1:300]]
    @test all(v -> v === inner[1], inner)
    @test inner[1] !== shared && inner[1] == shared
    aspects =
        [Aspect(@PointcutCallFunction(:identity), @AdviceBefore(jp -> :(() -> nothing)))]
    @test Core.eval(Module(gensym(:Boxes)), weave(input, aspects)) == 200
end

@testset "The copy's own bookkeeping key passes through as a leaf" begin
    key = AspectWeaver.Weaving.MODULE_FREE_KEY
    input = Expr(:block, :(identity($(Ref{Any}([1])))), :(k = $key))
    copied = AspectWeaver.Weaving.copy_input(input)
    @test copied.args[2].args[2] === key
end

@testset "Copied vectors preserve shared array storage" begin
    @static if isdefined(Base, :Memory)
        for reverse_order in (false, true)
            vector = Any[1, 2, 3, 4]
            matrix = reshape(vector, 2, 2)
            bindings = [:(a = $vector), :(b = $matrix)]
            reverse_order && reverse!(bindings)
            input = Expr(:block, bindings..., :(a[1] = 9), :(b[1]))
            @test Core.eval(Module(gensym(:NativeStorage)), deepcopy(input)) == 9
            for copied in (
                AspectWeaver.Weaving.copy_input(input),
                weave(input, Aspect[]),
                preview_weave(input, Aspect[]).rawinput
            )
                @test Core.eval(Module(gensym(:CopiedStorage)), copied) == 9
                @test vector == Any[1, 2, 3, 4]
            end
        end
    end
end

@testset "Vector payload copies preserve cycles and undefined elements" begin
    vector = Vector{Any}(undef, 4)
    vector[1] = vector
    vector[2] = Base.Math
    vector[4] = :(identity(2))
    input = Expr(:call, :identity, vector)
    copied = AspectWeaver.Weaving.copy_input(input).args[2]
    @test copied !== vector
    @test copied[1] === copied
    @test copied[2] === Base.Math
    @test !isassigned(copied, 3)
    @test copied[4] == vector[4] && copied[4] !== vector[4]
    @test vector[1] === vector && !isassigned(vector, 3)
end

@testset "Vector payload copies preserve offsets and views" begin
    vector = Any[1:128...]
    for _ = 1:20
        popfirst!(vector)
    end
    sliced = view(vector, 2:4)
    input = Expr(:call, :identity, (vector, sliced))
    copied, copied_view = AspectWeaver.Weaving.copy_input(input).args[2]
    @test copied == vector && copied !== vector
    @test parent(copied_view) === copied
    @test copied_view == sliced
    copied[2] = :changed
    @test copied_view[1] === :changed
    @test sliced[1] == 22
end

@testset "AST copies honor newly defined deepcopy methods" begin
    fixture = Module(gensym(:LateASTCopy))
    Core.eval(fixture, :(struct Payload
        data::Vector{Int}
    end))
    payload = Core.eval(fixture, :(Payload([1])))
    input = Expr(:call, :identity, payload)
    copiers = (
        AspectWeaver.Weaving.copy_input,
        expr -> weave(expr, Aspect[]),
        expr -> preview_weave(expr, Aspect[]).rawinput
    )
    for copier in copiers
        copied = Base.invokelatest(copier, input)
        @test Core.eval(fixture, copied).data == [1]
    end
    Core.eval(fixture, :(Base.deepcopy_internal(x::Payload, ::IdDict) = Payload([2])))
    @test Base.invokelatest(deepcopy, payload).data == [2]
    for copier in copiers
        copied = Base.invokelatest(copier, input)
        @test Core.eval(fixture, copied).data == [2]
    end
    @test payload.data == [1]
end

@testset "Runtime include temporary cannot overwrite user locals" begin
    mktempdir() do dir
        write(joinpath(dir, "child.jl"), ":included\n")
        source = quote
            function load()
                var"#aop#included" = :kept
                include("child.jl")
                var"#aop#included"
            end
            load()
        end
        woven = weave(source, Aspect[]; dir)
        @test Core.eval(Module(), woven) == :kept
        @test woven == weave(source, Aspect[]; dir)
    end
end

@testset "Multiple runtime includes retain reserved-name bindings" begin
    mktempdir() do dir
        write(joinpath(dir, "child.jl"), "var\"#aop#included#2\" = :child\n:included\n")
        source = quote
            function load()
                var"#aop#included" = :first
                var"#aop#included#1" = :second
                one = include("child.jl")
                two = include("child.jl")
                (var"#aop#included", var"#aop#included#1", one, two)
            end
            load()
        end
        woven = weave(source, Aspect[]; dir)
        @test Core.eval(Module(), woven) == (:first, :second, :included, :included)
        @test woven == weave(source, Aspect[]; dir)
    end
end

@testset "Literal include reads preserve parser content and locations" begin
    mktempdir() do dir
        child = joinpath(dir, "child.jl")
        for text in (
            "identity(3)",
            "identity(3)\n",
            "identity(3)\r\n",
            "s = \"\"\"one\r\ntwo\"\"\"\r\nidentity(s)\r\n"
        )
            write(child, text)
            scope = Module()
            native = Base.include(scope, child)
            woven = Core.eval(Module(), weave(:(include("child.jl")), Aspect[]; dir))
            @test woven == native
            result = select_joinpoints(
                :(include("child.jl")),
                PC(:call_function; pattern = :identity);
                dir
            )
            @test only(result.occurrences).location.file == child
        end
    end
end

@testset "A let initializer can declare a local in its enclosing statement" begin
    cases = [
        ("x = (local y = 1; 0)", "nothing", (10, 1)),
        ("(x, z) = (local y = 1; (0, 0))", "nothing", (10, 1)),
        ("x::Int = (local y = 1; 0)", "nothing", (10, 1)),
        ("x = let z = (local y = 1; 0); 0; end", "nothing", (10, 1)),
        ("first = 0, second = (local y = 1; 0)", "nothing", (10, 10)),
        ("x, second = (local y = 1; 0)", "nothing", (10, 10)),
        ("", "local y = 1", (10, 10)),
        ("x::(local y = 1; Int) = 0", "nothing", (10, 10)),
        ("x::(local y = 1; Int)", "nothing", (10, 10)),
        ("f(x) = (local y = 1; x)", "f(2)", (10, 10)),
        ("f(x::(local y = 1; Int)) = x", "f(2)", (10, 10)),
        ("f(x) = x, second = (local y = 1; 0)", "f(2)", (10, 10))
    ]
    for (bindings, body, expected) in cases
        source = Meta.parseall(
            "y = 10\nx = 4\nbegin\nlet $bindings\n$body\nend\nglobal result = y\nend\n(y, result)"
        )
        fixture = (; init = quote end, body = source, observe = :y)
        pair = compare_fixture(fixture; transform = ex -> weave(ex, Aspect[]))
        @test !pair.original.threw
        @test pair.original.value == expected
        @test pair.transformed.input_unchanged
    end

    source = Meta.parseall(
        "y = 10\nbegin\nlet x = (if false; local y = 1; end; 0)\nnothing\nend\nglobal result = y\nend"
    )
    pair = compare_fixture(
        (; init = quote end, body = source, observe = :y);
        transform = ex -> weave(ex, Aspect[])
    )
    @test pair.original.exception_type === UndefVarError

    mktempdir() do dir
        child = joinpath(dir, "child.jl")
        write(child, "global seen_y = y\n")
        source = Meta.parseall(
            "y = 10\nbegin\nlet x = (local y = 1; 0)\nnothing\nend\ninclude($(repr(child)))\nglobal result = y\nend\n(y, result, seen_y)"
        )
        fixture = (
            init = :(include(path) = Base.include(@__MODULE__, path)),
            body = source,
            observe = :y
        )
        pair = compare_fixture(fixture; transform = ex -> weave(ex, Aspect[]; dir))
        @test !pair.original.threw
        @test pair.original.value == (10, 1, 10)
    end
end

@testset "A while condition or first for iterator can declare an enclosing local" begin
    cases = [
        ("while (local y = 1; false)\nend", (10, 1)),
        ("for i = (local y = 1; ())\nend", (10, 1)),
        ("while (if true; local y = 1; end; false)\nend", (10, 1)),
        ("while (begin local y = 1; end; false)\nend", (10, 1)),
        ("for i = (let q = (local y = 1; ()); q; end)\nend", (10, 1)),
        ("for i = 1:1, j = (local y = 1; 1:1)\nend", (10, 10)),
        ("while false\nlocal y = 1\nend", (10, 10)),
        ("for i = 1:1\nlocal y = 1\nend", (10, 10))
    ]
    for (loop, expected) in cases
        source = Meta.parseall("y = 10\nbegin\n$loop\nglobal result = y\nend\n(y, result)")
        fixture = (; init = quote end, body = source, observe = :y)
        pair = compare_fixture(fixture; transform = ex -> weave(ex, Aspect[]))
        @test !pair.original.threw
        @test pair.original.value == expected
        @test pair.transformed.input_unchanged
    end

    mktempdir() do dir
        child = joinpath(dir, "child.jl")
        write(child, "global seen_y = y\n")
        for loop in ("while (local y = 1; false)\nend", "for i = (local y = 1; ())\nend")
            source = Meta.parseall(
                "y = 10\nbegin\n$loop\ninclude($(repr(child)))\nglobal result = y\nend\n(y, result, seen_y)"
            )
            fixture = (
                init = :(include(path) = Base.include(@__MODULE__, path)),
                body = source,
                observe = :y
            )
            pair = compare_fixture(fixture; transform = ex -> weave(ex, Aspect[]; dir))
            @test !pair.original.threw
            @test pair.original.value == (10, 1, 10)
        end
    end
end

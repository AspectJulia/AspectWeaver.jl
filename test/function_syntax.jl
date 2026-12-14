@testset "Original function syntax selects independent execution bodies" begin
    fixture = (
        init = quote
            events = Any[]
            apply_pair(f, g, x) = f(g(x))
        end,
        body = quote
            named(x) = x + 100
            arrow = x -> x + 1
            anonymous = function (x)
                x * 2
            end
            a = arrow(2)
            b = anonymous(3)
            c = map([4]) do x
                nested = y -> y + 3
                inner = map([x]) do y
                    nested(y)
                end
                only(inner)
            end
            d = map(x -> x - 1, [8])
            e = apply_pair(x -> x * 2, 9) do x
                x + 1
            end
            (a, b, c, d, e, named(1))
        end,
        observe = :(copy(events))
    )
    Base.remove_linenums!(fixture.body)
    original = deepcopy(fixture.body)
    index = AspectWeaver.Weaving.structure_index(fixture.body)
    xml = index.doc
    E = AspectWeaver.Weaving.EzXML
    cases = (
        ("//function[@syntax='do']", 3, [4, 4, 18]),
        ("//function[@syntax='arrow']", 4, [2, 4, 8, 9]),
        ("//function[@syntax='anonymous-function']", 1, [3]),
        ("//function[@syntax='arrow' or @syntax='anonymous-function']", 5, [2, 3, 4, 8, 9]),
        ("//function[not(@name)]", 8, [2, 3, 4, 4, 4, 8, 9, 18]),
        ("//function[@name='named']", 1, [1])
    )
    @test length(E.findall("//function[@name][@syntax]", xml)) == 0
    @test length(
        E.findall("//function[@syntax][@argcount='1'][@arg1_kind='normal']", xml)
    ) == 8
    # Exact original positions: no wrapper or argument is added to reach a body.
    @test AspectWeaver.Weaving.findpath(fixture.body, "//function[@syntax='do']") ==
          [(6, 2, 2, 2), (6, 2, 2, 2, 2, 2, 2, 2), (8, 2, 2, 2)]
    @test length(E.findall("//call[@name='map']/function[@syntax='do']", xml)) == 2
    @test length(
        E.findall(
            "//function[@syntax='do']/assign[@name='nested']/function[@syntax='arrow']",
            xml
        )
    ) == 1
    @test length(E.findall("//call[@name='apply_pair']/function[@syntax='arrow']", xml)) ==
          1
    @test length(E.findall("//call[@name='apply_pair']/function[@syntax='do']", xml)) == 1
    # Compare to the legacy display algorithm with just the added XML attr removed.
    legacy_segments = Dict{String, String}()
    for node in E.findall("//*[@_ajid]", xml)
        legacy_segments[node["_ajid"]] =
            node.name * join([
                "[@$(attr.name)=$(AspectWeaver.Weaving.xpath_literal(attr.content))]" for
                attr in E.attributes(node) if attr.name ∉ ("_ajid", "syntax")
            ])
        @test AspectWeaver.Weaving.xml_display_segment(node) ==
              legacy_segments[node["_ajid"]]
    end
    function legacy_path(node)
        node.name == "joinpoint" && return ""
        legacy_path(E.parentnode(node)) * "/" * legacy_segments[node["_ajid"]]
    end
    @test AspectWeaver.Weaving.listepath(fixture.body) ==
          legacy_path.(E.findall("//*[@_ajid]", xml))
    for (_, type) in values(index.occurrences)
        type isa AspectWeaver.Weaving.FunctionDefinitionNode || continue
        @test AspectWeaver.Weaving.to_path(type) ==
              AspectWeaver.Weaving.xml_display_segment(AspectWeaver.to_xml(type))
    end
    plain = run_fixture(fixture)
    @test plain.exception === nothing
    @test plain.value == (3, 6, [7], [7], 19, 101)
    for (xpath, expected_count, expected_events) in cases
        selected = AspectWeaver.Weaving.selected_occurrences(index, xpath)
        @test length(selected) == expected_count
        metadata = Any[]
        before = @AdviceBeforeWithArgs(
            :typed,
            jp -> begin
                push!(
                    metadata,
                    (
                        jp.name,
                        deepcopy(jp.original_full_expr),
                        deepcopy(jp.original_arg_exprs),
                        deepcopy(jp.original_body_expr)
                    )
                )
                :(info -> push!(events, info.args[1]))
            end
        )
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(@PointcutXPath(xpath), before)])
        )
        @test result.exception === nothing
        @test result.value == plain.value
        @test result.observation == expected_events
        @test result.input_unchanged
        # The emitter invokes generators in AST postorder, including nested bodies
        # before their outer function; XML selections themselves remain preorder.
        order =
            xpath == "//function[@syntax='do']" ? [2, 1, 3] :
            xpath == "//function[not(@name)]" ? [1, 2, 4, 5, 3, 6, 7, 8] :
            collect(1:expected_count)
        @test metadata == [
            (n.name, n.full_expr, n.arg_exprs, n.body_expr) for (_, n) in selected[order]
        ]
    end
    @test fixture.body == original
end

@testset "Shared Expr objects retain occurrence-specific function syntax" begin
    callback = :((x,) -> x + 1)
    body = Expr(:block, Expr(:do, :(map([2])), callback), Expr(:(=), :g, callback), :(g(7)))
    original = deepcopy(body)
    @test body.args[1].args[2] === body.args[2].args[2]
    @test AspectWeaver.Weaving.findpath(body, "//function[@syntax='do']") == [(1, 2, 2)]
    @test AspectWeaver.Weaving.findpath(body, "//function[@syntax='arrow']") == [(2, 2, 2)]
    fixture = (init = :(events=Any[]), body = body, observe = :(copy(events)))
    plain = run_fixture(fixture)
    @test plain.exception === nothing
    @test plain.value == 8
    for (syntax, expected) in (("do", [2]), ("arrow", [7]))
        generated = Ref(0)
        before = @AdviceBeforeWithArgs(jp -> begin
            generated[] += 1
            @test jp.original_full_expr == callback
            :(info -> push!(events, info.args[1]))
        end)
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(
                ex,
                [Aspect(@PointcutXPath("//function[@syntax='$syntax']"), before)]
            )
        )
        @test result.exception === nothing
        @test result.value == plain.value
        @test result.observation == expected
        @test result.input_unchanged
        @test generated[] == 1
    end
    @test body == original
end

@testset "Woven assignment values keep execution preparation to execution advice" begin
    value = :(sqrt(4.0))
    body = :(function work(x, (p, q))
        v = $value
        w = $value
        (v, w, sqrt(p) + q)
    end)
    source = Expr(:block, body, :(work(1, (9.0, 1))))
    original = deepcopy(source)
    nodes(x, acc = IdDict{Expr, Nothing}()) =
        x isa Expr ? (acc[x] = nothing; foreach(a -> nodes(a, acc), x.args); acc) : acc
    input_nodes = nodes(source)
    generated = Ref(0)
    calls = @AdviceBeforeWithArgs(
        :mutable,
        jp -> begin
            generated[] += 1
            :((refs, info) -> push!(events, (:call, info.args[1])))
        end
    )
    execution = @AdviceBeforeWithArgs(
        :typed,
        jp -> begin
            generated[] += 1
            :(info -> push!(events, (:execution, info.args)))
        end
    )
    sqrt_calls = @PointcutCallFunction(:sqrt)
    fixture = (init = :(events=Any[]), body = source, observe = :(copy(events)))
    for (aspects, expected) in (
        ([Aspect(sqrt_calls, calls)], Any[(:call, 4.0), (:call, 4.0), (:call, 9.0)]),
        (
            [
                Aspect(@PointcutExecutionFunction(:work), execution),
                Aspect(sqrt_calls, calls)
            ],
            Any[(:execution, (1, (9.0, 1))), (:call, 4.0), (:call, 4.0), (:call, 9.0)]
        )
    )
        generated[] = 0
        woven = public_weave(source, aspects; call_scope = :complete)
        # The output is a private tree, also where the input shares one value Expr.
        @test !any(x -> haskey(input_nodes, x), keys(nodes(woven)))
        result = run_fixture(fixture; transform = ex -> woven)
        @test result.exception === nothing
        @test result.value == (2.0, 2.0, 4.0)
        @test result.observation == expected
        @test generated[] == length(aspects) + 2
    end
    # Information for two joinpoints at one assignment value is rejected before any
    # generator runs.
    generated[] = 0
    piped = Expr(:block, :(t = sqrt(1.0)), :(y = x |> sqrt))
    rejected = try
        public_weave(
            piped,
            [Aspect(sqrt_calls, calls), Aspect(@PointcutCallFunction(:|>), calls)];
            call_scope = :complete
        )
        nothing
    catch err
        err
    end
    @test rejected isa ArgumentError
    @test occursin("cannot share one AST position", sprint(showerror, rejected))
    @test generated[] == 0
    @test source == original
end

@testset "Execution frames forward arguments and method declarations" begin
    before = @AdviceBefore(jp -> :(() -> push!(LOG, :before)))
    typed = @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(LOG, info.args)))
    runtime = @AdviceAround(jp -> :(proceed -> proceed()))
    code = quote
        const LOG = Any[]
        function work(x)
            x = x + 1
            x
        end
        lambda = x -> (x = x * 2; x)
        function relaxed(x)
            @nospecialize x
            x
        end
        Base.@propagate_inbounds function element(A, i)
            @boundscheck push!(LOG, :boundscheck)
            A[i]
        end
        unchecked(A) = @inbounds element(A, 1)
        ignored(_, ::Int, y) = y
    end
    # Around rejects destructured bindings, so this method is not shared.
    destructured = quote
        function unpack((a, b), xs...; k = 1, kw...)
            a = a + b + k + length(xs) + length(kw)
            a
        end
    end
    pointcut = PC(:execution_function) | PC(:execution_arrow)
    for advice in (before, typed, runtime)
        source = advice === runtime ? code : Expr(:block, code, destructured)
        scope = Module(gensym(:Frame))
        Core.eval(scope, weave(source, [Aspect(pointcut, advice)]))
        probe(ex) = Core.eval(scope, ex)
        # Reassigned arguments stay frame locals rather than boxed captures.
        @test probe(:(Base.return_types(work, (Int,)))) == [Int]
        @test probe(:(work(1))) == 2
        @test probe(:(Base.return_types(lambda, (Int,)))) == [Int]
        @test probe(:(lambda(3))) == 6
        @test probe(:(methods(relaxed).ms[1].nospecialize)) == 1
        @test probe(:(ignored(1, 2, 3))) == 3
        probe(:(empty!(LOG)))
        @test probe(:(unchecked([7]))) == 7
        # Pkg.test forces bounds checks; otherwise an inbounds caller elides them.
        # Around enters the body through proceed, which has no inbounds context.
        forced = Base.JLOptions().check_bounds == 1
        @test (:boundscheck in probe(:LOG)) == (forced || advice === runtime)
        if advice !== runtime
            @test probe(:(Base.return_types(unpack, (Tuple{Int, Int}, Int)))) == [Int]
            @test probe(:(unpack((1, 2), 3; z = 1))) == 6
        end
    end
end

@testset "Execution frames keep call-site inlining annotations in place" begin
    init = quote
        events = Any[]
        touch(x) = (push!(events, x); x)
    end
    body = quote
        function wrapped(x)
            Base.@inline touch(x)
        end
        function bare(x)
            @noinline touch(x)
        end
        function declared(x)
            @inline
            Base.@noinline(touch(x)) + 1
        end
        (wrapped(1), bare(2), declared(4))
    end
    fixture = (; init, body, observe = :(copy(events)))
    pointcut = reduce(
        |,
        (PC(:execution_function; pattern = n) for n in (:wrapped, :bare, :declared))
    )
    quiet = @AdviceBefore(jp -> :(() -> nothing))
    result =
        compare_fixture(fixture; transform = ex -> weave(ex, [Aspect(pointcut, quiet)]))
    @test result.transformed.value == (1, 2, 5)
    @test result.transformed.observation == [1, 2, 4]

    logged = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    result = run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pointcut, logged)]))
    @test result.exception === nothing
    @test result.observation == [:before, 1, :before, 2, :before, 4]

    for calls = 0:2
        around = @AdviceAround(jp -> :(proceed -> begin
            result = nothing
            for _ = 1:($calls)
                result = proceed()
            end
            result
        end))
        result =
            run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pointcut, around)]))
        @test result.exception === nothing
        @test result.observation == repeat([1, 2, 4]; inner = calls)
    end

    # The wrapped expression may read locals assigned earlier in the body.
    local_body = quote
        function local_read(x)
            y = x + 1
            @inline identity(y)
        end
        local_read(3)
    end
    local_fixture = (; init, body = local_body, observe = :(copy(events)))
    result = compare_fixture(
        local_fixture;
        transform = ex -> weave(ex, [Aspect(PC(:execution_function), quiet)])
    )
    @test result.transformed.value == 4

    # Only the bare method declaration is repeated in the enclosing method.
    woven = weave(body, [Aspect(pointcut, quiet)])
    macros = Any[]
    walk(ex) =
        ex isa Expr && (ex.head == :macrocall && push!(macros, ex); foreach(walk, ex.args))
    walk(woven)
    count_form(f) = count(m -> f(filter(a -> !(a isa LineNumberNode), m.args)), macros)
    @test count_form(a -> a == [Symbol("@inline")]) == 2
    @test count_form(a -> length(a) == 2 && a[2] == :(touch(x))) == 3
end

@testset "Execution frames copy method declarations by their owning module" begin
    nospecialize = Symbol("@nospecialize")
    line = LineNumberNode(1, :none)
    forms = (
        unqualified = Expr(:macrocall, nospecialize, line, :x),
        base = Expr(:macrocall, Expr(:., :Base, QuoteNode(nospecialize)), line, :x),
        core = Expr(:macrocall, Expr(:., :Core, QuoteNode(nospecialize)), line, :x),
        base_ref = Expr(:macrocall, GlobalRef(Base, nospecialize), line, :x),
        core_ref = Expr(:macrocall, GlobalRef(Core, nospecialize), line, :x)
    )
    quiet = @AdviceBefore(jp -> :(() -> nothing))
    for (label, form) in pairs(forms)
        source = :(function relaxed(x)
            $form
            x
        end)
        native = Module(gensym(:Native))
        Core.eval(native, deepcopy(source))
        woven = Module(gensym(:Woven))
        Core.eval(woven, weave(source, [Aspect(PC(:execution_function), quiet)]))
        expected = Core.eval(native, :(methods(relaxed).ms[1].nospecialize))
        @test expected == 1
        @test (label, Core.eval(woven, :(methods(relaxed).ms[1].nospecialize))) ==
              (label, expected)
        @test Core.eval(woven, :(relaxed(5))) == 5
    end

    # Core's bootstrap `@inline` is a bare declaration as well.
    source = quote
        function eager(x)
            Core.@inline
            x
        end
    end
    woven = weave(source, [Aspect(PC(:execution_function), quiet)])
    declarations = Any[]
    walk(ex) =
        ex isa Expr &&
        (ex.head == :macrocall && push!(declarations, ex.args[1]); foreach(walk, ex.args))
    walk(woven)
    @test count(==(Expr(:., :Core, QuoteNode(Symbol("@inline")))), declarations) == 2
end

@testset "Execution frames keep static parameters and return type scope" begin
    body = quote
        outcome(f) =
            try
                (:value, f())
            catch err
                (:error, typeof(err))
            end
        probe(xs::T...) where {T} = @isdefined(T)
        reads(xs::T...) where {T} = T
        maybe(x::Union{T, Nothing}) where {T} = @isdefined(T)
        function ranked(xs::T...)::(@isdefined(T) ? T : Float64) where {T}
            1.5
        end
        function explicit()::(@isdefined(t) ? Int : Float64)
            local t = 0
            1.5
        end
        function plain()::(@isdefined(t) ? Int : Float64)
            t = 0
            1.5
        end
        function counted(x)::(push!(events, :type); @isdefined(t) ? Int : Float64)
            push!(events, :body)
            t = x
            1.5
        end
        function shared()::(local u = 5; Int)
            u
        end
        function multi(
            x::Union{S, Nothing},
            ys::T...;
            k::K = 1
        )::(@isdefined(t) ? Int : Any) where {S <: Real, T, K}
            local t = 0
            (@isdefined(S), @isdefined(T), K)
        end
        bounded(xs::R...) where {Int <: R <: Real} = @isdefined(R)
        (
            outcome(() -> probe()),
            outcome(() -> probe(1)),
            outcome(() -> reads()),
            outcome(() -> reads(1)),
            outcome(() -> maybe(nothing)),
            outcome(() -> maybe(1)),
            outcome(() -> ranked()),
            outcome(() -> ranked(1)),
            outcome(() -> explicit()),
            outcome(() -> plain()),
            outcome(() -> counted(2)),
            outcome(() -> shared()),
            outcome(() -> multi(nothing)),
            outcome(() -> multi(1, 2.0; k = :k)),
            outcome(() -> bounded()),
            outcome(() -> bounded(1))
        )
    end
    record(kind) = :((args...) -> push!(advised, $(QuoteNode(kind))))
    advices = (
        before = @AdviceBefore(jp -> record(:before)),
        after_returning = @AdviceAfterReturning(jp -> record(:after_returning)),
        after_throwing = @AdviceAfterThrowing(jp -> record(:after_throwing)),
        after = @AdviceAfter(jp -> record(:after)),
        around = @AdviceAround(jp -> :(proceed -> proceed())),
        before_withargs = @AdviceBeforeWithArgs(jp -> record(:before_withargs)),
        typed_withargs = @AdviceBeforeWithArgs(:typed, jp -> record(:typed_withargs)),
        after_withargs = @AdviceAfterReturningWithArgs(jp -> record(:after_withargs))
    )
    pointcut = reduce(
        |,
        (
            PC(:execution_function; pattern = n) for n in (
                :probe,
                :reads,
                :maybe,
                :ranked,
                :explicit,
                :plain,
                :counted,
                :shared,
                :multi,
                :bounded
            )
        )
    )
    for global_t in (false, true)
        init = quote
            events = Any[]
            advised = Any[]
            $(global_t ? :(t = 1) : nothing)
        end
        observe = :((copy(events), @isdefined(t) ? t : :absent))
        fixture = (; init, body, observe)
        for (kind, advice) in pairs(advices)
            result = compare_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(pointcut, advice)])
            )
            @test (kind, global_t, result.transformed.value) ==
                  (kind, global_t, result.original.value)
            kind == :around || @test !isempty(Core.eval(result.transformed.scope, :advised))
        end
    end
end

@testset "Execution frames evaluate a body-scoped return type once" begin
    init = quote
        events = Any[]
        t = 1
    end
    for calls = 0:2
        around = @AdviceAround(jp -> :(proceed -> begin
            result = 1.5
            for _ = 1:($calls)
                result = proceed()
            end
            result
        end))
        body = quote
            function counted()::(push!(events, :type); @isdefined(t) ? Int : Float64)
                local t = 0
                push!(events, :body)
                1.5
            end
            function split((a, b))::(push!(events, :type); @isdefined(t) ? Int : Float64)
                local t = a
                push!(events, :body)
                b
            end
            (counted(), split((0, 2.5)))
        end
        result = run_fixture(
            (; init, body, observe = :(copy(events)));
            transform = ex -> weave(ex, [Aspect(PC(:execution_function), around)])
        )
        @test result.exception === nothing
        @test result.value === (1.5, calls == 0 ? 1.5 : 2.5)
        @test result.observation == repeat([:type; fill(:body, calls)], 2)
    end
    # Inference sees through the type-only frame call and the static parameter values.
    source = quote
        function local_typed(x::T)::(@isdefined(t) ? Int : Vector{T}) where {T}
            local t = 0
            [x]
        end
        unbound(xs::T...) where {T} = @isdefined(T) ? T : Nothing
    end
    native = Module(gensym(:Native))
    Core.eval(native, source)
    inferred(scope) = Core.eval(
        scope,
        :((
            Base.return_types(local_typed, (Int,)),
            Base.return_types(unbound, (Int,)),
            Base.return_types(unbound, ())
        ))
    )
    for advice in
        (@AdviceAfter(jp -> :(() -> nothing)), @AdviceAround(jp -> :(proceed -> proceed())))
        scope = Module(gensym(:Frame))
        Core.eval(scope, weave(source, [Aspect(PC(:execution_function), advice)]))
        @test inferred(scope) == inferred(native)
    end
    @test inferred(native)[1:2] == ([Vector{Int}], [Type{Int}])

    # Destructured arguments, also renamed for WithArgs advice, keep the body scope.
    destructured = quote
        function split((a, b))::(@isdefined(t) ? Int : Float64)
            local t = a
            b
        end
        split((0, 1.5))
    end
    fixture = (; init, body = destructured, observe = :(copy(events)))
    for advice in (
        @AdviceBefore(jp -> :(() -> nothing)),
        @AdviceBeforeWithArgs(jp -> :(info -> push!(events, info.args))),
        @AdviceAfterReturningWithArgs(:typed, jp -> :((x, info) -> nothing))
    )
        result = run_fixture(
            fixture;
            transform = ex -> weave(ex, [Aspect(PC(:execution_function), advice)])
        )
        @test result.exception === nothing
        @test result.value === 1.5
    end
end

@testset "Execution return types precede destructuring and see macro-made names" begin
    init = quote
        events = Any[]
        advised = Any[]
        t = 1
        struct Logged
            xs::Any
        end
        function Base.iterate(l::Logged, state = 1)
            push!(events, (:iterate, state))
            iterate(l.xs, state)
        end
        macro made_local()
            esc(:(local t = 0))
        end
    end
    body = quote
        outcome(f) =
            try
                (:value, f())
            catch err
                (:error, typeof(err))
            end
        function pair((a, b))::(@isdefined(a) ? Int : Float64)
            1.5
        end
        function named((; a))::(@isdefined(a) ? Int : Float64)
            1.5
        end
        function scoped((
            a,
            b
        ))::(push!(events, :type); @isdefined(a) ? Int : @isdefined(t) ? Int : Float64)
            local t = a
            push!(events, :body)
            b
        end
        function made()::(@isdefined(t) ? Int : Float64)
            @made_local
            1.5
        end
        function inbounds()::(@isdefined(t) ? Int : Float64)
            @inbounds 1.5
        end
        (
            outcome(() -> pair((1, 2))),
            outcome(() -> named((; a = 1))),
            outcome(() -> scoped(Logged((0, 2.5)))),
            outcome(() -> scoped(Logged((0,)))),
            outcome(() -> made()),
            outcome(() -> inbounds())
        )
    end
    record(kind) = :((args...) -> push!(advised, $(QuoteNode(kind))))
    advices = (
        before = @AdviceBefore(jp -> record(:before)),
        after = @AdviceAfter(jp -> record(:after)),
        after_returning = @AdviceAfterReturning(jp -> record(:after_returning)),
        around = @AdviceAround(jp -> :(proceed -> proceed())),
        before_withargs = @AdviceBeforeWithArgs(jp -> record(:before_withargs)),
        typed_withargs = @AdviceBeforeWithArgs(:typed, jp -> record(:typed_withargs)),
        after_withargs = @AdviceAfterReturningWithArgs(jp -> record(:after_withargs))
    )
    pointcut = reduce(
        |,
        (
            PC(:execution_function; pattern = n) for
            n in (:pair, :named, :scoped, :made, :inbounds)
        )
    )
    fixture = (; init, body, observe = :(copy(events)))
    native = run_fixture(fixture)
    @test native.value == (
        (:value, 1.5),
        (:value, 1.5),
        (:value, 2.5),
        (:error, BoundsError),
        (:value, 1.5),
        (:error, InexactError)
    )
    @test native.observation[1:3] == [:type, (:iterate, 1), (:iterate, 2)]
    inferred(scope) = Core.eval(
        scope,
        :((
            Base.return_types(pair, (Tuple{Int, Int},)),
            Base.return_types(scoped, (Tuple{Int, Float64},)),
            Base.return_types(made, ())
        ))
    )
    for (kind, advice) in pairs(advices)
        result =
            run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pointcut, advice)]))
        @test (kind, result.exception) === (kind, nothing)
        @test (kind, result.value) == (kind, native.value)
        @test (kind, result.observation) == (kind, native.observation)
        @test (kind, inferred(result.scope)) == (kind, inferred(native.scope))
        kind == :around || @test !isempty(Core.eval(result.scope, :advised))
    end
end

@testset "Execution entry failures run no execution advice" begin
    init = quote
        events = Any[]
        advised = Any[]
        struct Logged
            xs::Any
        end
        function Base.iterate(l::Logged, state = 1)
            push!(events, (:iterate, state))
            iterate(l.xs, state)
        end
        failtype() = (push!(events, :rettype); error("return type"))
        macro made_local()
            esc(:(local t = 0))
        end
    end
    body = quote
        function observed(f)
            empty!(advised)
            result = try
                (:value, f())
            catch err
                (:error, typeof(err))
            end
            (result, copy(advised))
        end
        function plain(x)::failtype()
            push!(events, :body)
            x
        end
        function static(x::T)::failtype() where {T}
            push!(events, :body)
            x
        end
        function pair((a, b))::failtype()
            push!(events, :body)
            a
        end
        function ordered((a, b))::(@isdefined(t) ? Int : Float64)
            local t = a
            push!(events, :body)
            b
        end
        function split((a, b))::Int
            push!(events, :body)
            a
        end
        function scoped(x)::(@isdefined(t) ? Int : failtype())
            local t = x
            push!(events, :body)
            x
        end
        function made()::(@isdefined(t) ? Int : failtype())
            @made_local
            push!(events, :body)
            1
        end
        function converted(x)::Int
            push!(events, :body)
            x
        end
        function failing(x)::Int
            push!(events, :body)
            error("body")
        end
        (
            entry = (
                observed(() -> plain(1)),
                observed(() -> static(1)),
                observed(() -> pair((1, 2))),
                observed(() -> pair(Logged(()))),
                observed(() -> scoped(1)),
                observed(() -> made())
            ),
            destructured = (
                observed(() -> split(Logged((0,)))),
                observed(() -> ordered(Logged((0,))))
            ),
            exit = (observed(() -> converted(1.5)), observed(() -> failing(1)))
        )
    end
    record(kind) = :((args...) -> push!(advised, $(QuoteNode(kind))))
    advices = (
        before = @AdviceBefore(jp -> record(:before)),
        after_returning = @AdviceAfterReturning(jp -> record(:after_returning)),
        after_throwing = @AdviceAfterThrowing(jp -> record(:after_throwing)),
        after = @AdviceAfter(jp -> record(:after)),
        around = @AdviceAround(jp -> :(proceed -> (push!(advised, :around); proceed()))),
        before_withargs = @AdviceBeforeWithArgs(jp -> record(:before)),
        typed_before = @AdviceBeforeWithArgs(:typed, jp -> record(:before)),
        returning_withargs = @AdviceAfterReturningWithArgs(jp -> record(:after_returning)),
        throwing_withargs = @AdviceAfterThrowingWithArgs(jp -> record(:after_throwing)),
        typed_throwing = @AdviceAfterThrowingWithArgs(
            :typed,
            jp -> record(:after_throwing)
        ),
        after_withargs = @AdviceAfterWithArgs(jp -> record(:after)),
        typed_after = @AdviceAfterWithArgs(:typed, jp -> record(:after))
    )
    pointcut = reduce(
        |,
        (
            PC(:execution_function; pattern = n) for n in
            (:plain, :static, :pair, :ordered, :scoped, :made, :converted, :failing)
        )
    )
    fixture = (; init, body, observe = :(copy(events)))
    native = run_fixture(fixture)
    @test native.exception === nothing
    @test [r[1] for r in native.value.entry] == [
        (:error, ErrorException),
        (:error, ErrorException),
        (:error, ErrorException),
        (:error, ErrorException),
        (:error, ErrorException),
        (:error, ErrorException)
    ]
    @test [r[1] for r in native.value.destructured] == [(:error, BoundsError), (:error, BoundsError)]
    @test [r[1] for r in native.value.exit] == [(:error, InexactError), (:error, ErrorException)]
    @test count(==(:body), native.observation) == 2
    # Each advice kind alone, and all of them at one execution.
    cases = [
        [(kind, [Aspect(pointcut, advice)]) for (kind, advice) in pairs(advices)]
        (:all, [Aspect(pointcut, advice) for advice in values(advices)])
    ]
    exit_advice(kind) =
        kind in (:after_throwing, :throwing_withargs, :typed_throwing) ? [:after_throwing] :
        kind in (:after, :after_withargs, :typed_after) ? [:after] :
        kind in (:before, :before_withargs, :typed_before) ? [:before] :
        kind == :around ? [:around] : Any[]
    for (kind, aspects) in cases
        result = run_fixture(fixture; transform = ex -> weave(ex, aspects))
        @test (kind, result.exception) === (kind, nothing)
        @test (kind, result.value.entry) == (kind, native.value.entry)
        # Around destructures on each proceed, after its own advice has started.
        if kind in (:around, :all)
            @test (kind, [r[1] for r in result.value.destructured]) == (kind, [r[1] for r in native.value.destructured])
        else
            @test (kind, result.value.destructured) == (kind, native.value.destructured)
        end
        @test (kind, [r[1] for r in result.value.exit]) == (kind, [r[1] for r in native.value.exit])
        @test (kind, result.observation) == (kind, native.observation)
        if kind == :all
            @test all(
                r -> sort(unique(r[2])) == [:after, :after_throwing, :around, :before],
                result.value.exit
            )
        else
            @test all(r -> r[2] == exit_advice(kind), result.value.exit)
        end
    end
end

@testset "Execution Around binds a callable receiver for each proceed" begin
    init = quote
        struct Counter
            n::Int
        end
        mutable struct Accumulator
            n::Int
        end
    end
    body = quote
        function (self::Counter)()
            previous = self.n
            self = Counter(previous + 1)
            previous
        end
        function (self::Accumulator)(by)
            self.n += by
            self = Accumulator(0)
            self.n
        end
        accumulator = Accumulator(1)
        (Counter(1)(), accumulator(2), accumulator.n)
    end
    fixture = (; init, body, observe = :(nothing))
    native = run_fixture(fixture)
    @test native.value == (1, 0, 3)
    for (advice, value) in (
        (@AdviceAround(jp -> :(p -> (p(), p()))), ((1, 1), (0, 0), 5)),
        (
            @AdviceAroundWithArgs(
                jp -> :((p, info) -> (info.args, p(info.args, info.kargs), p()))
            ),
            (((), 1, 1), ((2,), 0, 0), 5)
        )
    )
        for (pc, expected) in (
            (
                PC(:execution_function; pattern = "Counter"),
                (value[1], native.value[2:3]...)
            ),
            (PC(:execution_function), value)
        )
            result = run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pc, advice)]))
            @test result.exception === nothing
            @test result.value == expected
        end
    end
end

@testset "Function bodies written without a block select their calls" begin
    # Julia accepts a definition whose body is a bare expression and adds the block
    # itself; selection and weaving treat it as the body block it lowers to.
    # Each definition with the body `body`, which `form(body)` places unchanged.
    forms = (
        body -> Expr(:function, :(f(x)), body),
        body -> Expr(:function, :(f(x::Int)::Int), body),
        body -> Expr(:function, Expr(:where, :(f(x::T)), :T), body),
        body -> Expr(:(=), :(f(x)), body),
        body -> Expr(:(=), :f, Expr(:(->), :x, body)),
        body -> Expr(:(=), :f, Expr(:function, Expr(:tuple, :x), body)),
        body -> Expr(:call, :map, Expr(:(->), :x, body), :([1])),
        body -> Expr(:do, :(map([1])), Expr(:(->), Expr(:tuple, :x), body))
    )
    calls = PC(:call_function; pattern = :g)
    executions =
        PC(:execution_function) | PC(:execution_arrow) | PC(:execution_anonymous_function) |
        PC(:execution_do_block)
    at(node, position) =
        foldl((n, i) -> AspectWeaver.Weaving.ex_args(n)[i], position; init = node)
    for form in forms
        ex = form(:(g(x)))
        saved = deepcopy(ex)
        selected = select_joinpoints(ex, calls)
        @test ex == saved
        @test length(selected.occurrences) == 1
        reference = select_joinpoints(form(Expr(:block, :(g(x)))), calls)
        @test length(reference.occurrences) == 1
        @test only(reference.occurrences).location.position ==
              only(selected.occurrences).location.position
        occurrence = only(selected.occurrences)
        @test at(selected.selection_input, occurrence.location.position) == :(g(x))
        execution = only(select_joinpoints(ex, executions).occurrences)
        @test execution.location.position != occurrence.location.position
        body = at(selected.selection_input, execution.location.position)
        @test Meta.isexpr(body, :block) && body.args == Any[:(g(x))]
        @test length(select_joinpoints(ex, calls & Within(executions)).occurrences) == 1
        context = prepare_inspection_context(ex)
        @test only(select_joinpoints(context, calls).occurrences).location.position ==
              occurrence.location.position
    end
    # Parsed short and long forms already have blocks and keep their positions.
    for source in (:(f(x) = g(x)), :(function f(x)
        g(x)
    end), :(x -> g(x)))
        Base.remove_linenums!(source)
        occurrence = only(select_joinpoints(source, calls).occurrences)
        @test occurrence.location.position == (1, 2, 1)
    end

    # Native and woven definitions agree; execution and call advice both run once.
    for (name, define) in (
        (:long, Expr(:function, :(f(x)), :(g(x)))),
        (:short, Expr(:(=), :(f(x)), :(g(x)))),
        (:arrow, Expr(:(=), :f, Expr(:(->), :x, :(g(x))))),
        (:anonymous, Expr(:(=), :f, Expr(:function, Expr(:tuple, :x), :(g(x)))))
    )
        fixture = (
            init = quote
                events = Any[]
                g(x) = (push!(events, (:g, x)); x isa Int ? x + 1 : error("bad"))
            end,
            body = Expr(:block, define, :((f(1), f(2)))),
            observe = :(copy(events))
        )
        failing = (; fixture..., body = Expr(:block, define, :(f(:bad))))
        native = run_fixture(fixture)
        @test native.exception === nothing
        @test native.value === (2, 3)
        aspects = [
            Aspect(
                executions,
                @AdviceBeforeWithArgs(
                    jp -> :(info -> push!(events, (:execution, info.args[1])))
                )
            ),
            Aspect(
                calls & Within(executions),
                @AdviceBeforeWithArgs(
                    jp -> :((refs, info) -> push!(events, (:call, info.args[1])))
                )
            )
        ]
        woven = run_fixture(
            fixture;
            transform = ex -> public_weave(ex, aspects; call_scope = :complete)
        )
        @test woven.exception === nothing
        @test woven.input_unchanged
        @test woven.value === native.value
        @test woven.observation == Any[
            (:execution, 1),
            (:call, 1),
            (:g, 1),
            (:execution, 2),
            (:call, 2),
            (:g, 2)
        ]
        native_failure = run_fixture(failing)
        woven_failure = run_fixture(
            failing;
            transform = ex -> public_weave(ex, aspects; call_scope = :complete)
        )
        @test native_failure.exception_type ===
              woven_failure.exception_type ===
              ErrorException
        @test native_failure.observation == Any[(:g, :bad)]
        @test woven_failure.observation ==
              Any[(:execution, :bad), (:call, :bad), (:g, :bad)]
    end
end

@testset "Computed names stay out of the Symbol table of the name index" begin
    W = AspectWeaver.Weaving
    interned(text) = ccall(:jl_symbol_lookup, Ptr{Cvoid}, (Cstring,), text) != C_NULL
    function fresh_call()
        salt = Int(time_ns() % UInt(typemax(Int)))
        while true
            callee = Expr(:curly, :Val, Expr(:tuple, salt, 0, 0))
            text = string(callee)
            interned(text) || return Expr(:block, Expr(:call, callee)), text
            salt += 1
        end
    end
    source, text = fresh_call()
    first_pc = PC(:call_function; pattern = :computed_absent_a)
    second_pc = PC(:call_function; pattern = :computed_absent_b)
    advice = @AdviceBefore(jp -> :(() -> nothing))
    weave(source, [Aspect(first_pc, advice), Aspect(second_pc, advice)])
    @test !interned(text)

    # The first exact-name selection scans and later ones read the name index.
    ids(input, pcs...) = begin
        plan = W.WalkPlan()
        foreach(pc -> @test(W.plan_pointcut!(plan, pc)), pcs)
        walk = W.structure_index(input; plan)
        queries = Dict{Any, Vector{Int}}()
        [W.selected_ids!(walk, pc, queries) for pc in pcs]
    end
    absent = PC(:call_function; pattern = :computed_absent)
    computed = Expr(:curly, :Val, 1)
    lone = Expr(:curly, :Val, 2)
    input = Expr(
        :block,
        Expr(:call, Symbol(string(computed)), 1),
        Expr(:call, computed, 2),
        Expr(:call, Symbol(string(computed)), 3),
        Expr(:call, lone, 4),
        Expr(:call, :plain, 5)
    )
    for (pattern, count) in (
        (Symbol(string(computed)), 3),
        (Symbol(string(lone)), 1),
        (:plain, 1),
        (:computed_absent_name, 0)
    )
        pc = PC(:call_function; pattern)
        scanned = only(ids(input, pc))
        @test length(scanned) == count
        @test last(ids(input, absent, pc)) == scanned
    end
    bound = GlobalRef(Main, :computed_bound)
    definition = Expr(:block, Expr(:function, Expr(:call, bound, :x), Expr(:block, :x)))
    pc = PC(:execution_function; pattern = Symbol(string(bound)))
    scanned = only(ids(definition, pc))
    @test length(scanned) == 1
    @test last(ids(definition, PC(:execution_function; pattern = :computed_absent), pc)) ==
          scanned
end

@testset "GlobalRef method names keep their binding" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    bound = Module(gensym(:BoundMethods))
    Core.eval(bound, :(function f end; function h end; function fail end))
    f, h, fail = GlobalRef(bound, :f), GlobalRef(bound, :h), GlobalRef(bound, :fail)
    long = Expr(:function, Expr(:call, f, :x), Expr(:block, :(push!(events, (:f, x))), :x))
    short = Expr(:(=), Expr(:call, h, :x, :y), :((push!(events, :h); x + y)))
    failing = Expr(
        :function,
        Expr(:call, fail, :x),
        Expr(:block, :(push!(events, :fail)), :(throw(ArgumentError("bad $x"))))
    )
    definitions = Expr(:block, long, short, failing)
    # Matching uses `string(name)` for the XML attribute and for the walk alike.
    for (pc, expected) in (
        (PC(:execution_function), 3),
        (PC(:execution_function; pattern = Symbol(string(f))), 1),
        (PC(:execution_function; pattern = Symbol(string(h))), 1),
        (PC(:execution_function; pattern = :f), 0),
        (PC(:execution_function; pattern = string(fail)), 1),
        (@PointcutXPath("//function[@name='$(string(h))']"), 1)
    )
        xml = W.structure_index(definitions)
        @test length(W.selected_occurrences(xml, pc, Dict{Any, Vector{E.Node}}())) ==
              expected
        pc isa W.PointcutXPath && continue
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.structure_index(definitions; plan)
        @test length(W.selected_occurrences(walk, pc, Dict{Any, Vector{Int}}())) == expected
    end
    selected = select_joinpoints(definitions, PC(:execution_function)).occurrences
    @test length(selected) == 3
    for (o, r) in zip(selected, (f, h, fail))
        @test startswith(o.path, "/function[@name='$(string(r))'][@argcount=")
    end
    # The index and the joinpoint parameter keep the GlobalRef object itself.
    index = W.structure_index(definitions)
    nodes = [t for (_, t) in values(index.occurrences) if t isa W.FunctionDefinitionNode]
    @test Set(t.name for t in nodes) == Set([f, h, fail])
    @test all(t -> W.to_joinpoint_param(t).name isa GlobalRef, nodes)

    init = :(events = Any[])
    body = Expr(:block, long, short, Expr(:tuple, Expr(:call, f, 7), Expr(:call, h, 1, 2)))
    fixture = (; init, body, observe = :(copy(events)))
    native = run_fixture(fixture)
    @test native.exception === nothing
    @test native.value === (7, 3)
    @test native.observation == Any[(:f, 7), :h]
    failure = (; init, body = Expr(:block, failing, Expr(:call, fail, 1)), fixture.observe)
    native_failure = run_fixture(failure)
    @test native_failure.exception_type === ArgumentError
    @test native_failure.observation == Any[:fail]

    # Whether `ex` defines a method whose signature names `ref` itself.
    defines(ex, ref) =
        ex isa Expr && (
            ex.head in (:function, :(=)) &&
            Meta.isexpr(ex.args[1], :call) &&
            ex.args[1].args[1] === ref || any(a -> defines(a, ref), ex.args)
        )
    before = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    with_args = @AdviceAroundWithArgs(
        jp -> :((p, info) -> (push!(events, info.args); p(info.args, info.kargs)))
    )
    for (advice, observation) in (
        (before, Any[:before, (:f, 7), :before, :h]),
        (with_args, Any[(7,), (:f, 7), (1, 2), :h])
    )
        aspects = [Aspect(PC(:execution_function), advice)]
        woven = weave(deepcopy(body), aspects)
        @test defines(woven, f) && defines(woven, h)
        result = run_fixture(fixture; transform = ex -> weave(ex, aspects))
        @test result.exception === nothing
        @test result.value === native.value
        @test result.observation == observation
        preview = preview_weave(deepcopy(body), aspects)
        @test preview.changed && preview.summary.applied_count == 2
        @test defines(preview.after, f) && defines(preview.after, h)
        @test Core.eval(Module(gensym(:Preview)), Expr(:block, init, preview.after)) ===
              native.value
        thrown = run_fixture(failure; transform = ex -> weave(ex, aspects))
        @test thrown.exception_type === ArgumentError
        @test thrown.observation ==
              (advice === before ? Any[:before, :fail] : Any[(1,), :fail])
    end
    # Advice selected by the bound name alone leaves the other definitions native.
    named = [Aspect(PC(:execution_function; pattern = Symbol(string(h))), before)]
    result = run_fixture(fixture; transform = ex -> weave(ex, named))
    @test result.value === native.value
    @test result.observation == Any[(:f, 7), :before, :h]
end

@testset "Execution self-references see the original function" begin
    init = quote
        const EV = Any[]
        struct Callable end
    end
    body = quote
        plain() = (push!(EV, (:plain,)); @__FUNCTION__)
        function fact(n)
            push!(EV, (:fact, n))
            n <= 1 ? 1 : n * (@__FUNCTION__)(n - 1)
        end
        function direct(n)
            push!(EV, (:direct, n))
            n <= 0 ? 0 : $(Expr(:thisfunction))(n - 1) + 1
        end
        function keyword(n; step = 1)
            push!(EV, (:keyword, n))
            n <= 0 ? 0 : (@__FUNCTION__)(n - step; step) + 1
        end
        function typed(n)::Float64
            push!(EV, (:typed, n))
            n <= 0 ? 0 : (@__FUNCTION__)(n - 1) + 1
        end
        function static(x::T, n) where {T}
            push!(EV, (:static, n))
            n <= 0 ? T : (@__FUNCTION__)(x, n - 1)
        end
        function bounded(n)
            push!(EV, (:bounded, n))
            n <= 0 ? 0 : @inbounds((@__FUNCTION__)(n - 1)) + 1
        end
        function nested()
            push!(EV, (:nested,))
            inner() = (push!(EV, (:inner,)); @__FUNCTION__)
            lambda = () -> (push!(EV, (:lambda,)); @__FUNCTION__)
            (inner() === inner, lambda() === lambda, @__FUNCTION__)
        end
        lam = n -> (push!(EV, (:lam, n)); n <= 1 ? 1 : n * (@__FUNCTION__)(n - 1))
        (c::Callable)(n) =
            (push!(EV, (:callable, n)); n <= 0 ? c : (@__FUNCTION__)(n - 1))
        function failing(n)
            push!(EV, (:failing, n))
            n <= 0 ? error("bottom") : (@__FUNCTION__)(n - 1)
        end
        caught = try
            failing(2)
        catch err
            push!(EV, :caught => typeof(err))
            typeof(err)
        end
        (
            plain() === plain,
            fact(3),
            direct(2),
            keyword(3; step = 2),
            typed(2),
            static(1, 2),
            bounded(2),
            nested()[1:2],
            nested()[3] === nested,
            lam(3),
            Callable()(2) === Callable(),
            caught
        )
    end
    fixture = (; init, body, observe = :(copy(EV)))
    if !isdefined(Base, Symbol("@__FUNCTION__"))
        # Without `@__FUNCTION__` the body fails to expand, woven or not.
        native = run_fixture(fixture)
        woven = run_fixture(
            fixture;
            transform = ex -> weave(
                ex,
                [Aspect(PC(:execution_function), @AdviceBefore(jp -> :(() -> nothing)))]
            )
        )
        @test native.exception_type !== nothing
        @test woven.exception_type === native.exception_type
        @test woven.observation == native.observation
    else
        native = run_fixture(fixture)
        @test native.exception === nothing
        @test native.value[1] && native.value[9] && native.value[11]
        # Every entry of a function, recursive ones included, runs the advice first.
        expected = Any[]
        for event in native.observation
            event isa Tuple && push!(expected, :advice)
            push!(expected, event)
        end
        pointcut = PC(:execution_function) | PC(:execution_arrow)
        for advice in (
            @AdviceBefore(jp -> :(() -> push!(EV, :advice))),
            @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(EV, :advice))),
            @AdviceAround(jp -> :(p -> (push!(EV, :advice); p()))),
            @AdviceAroundWithArgs(
                jp -> :((p, info) -> (push!(EV, :advice); p(info.args, info.kargs)))
            ),
            @AdviceAppendFront(jp -> :(push!(EV, :advice)))
        )
            woven = run_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(pointcut, advice)])
            )
            @test woven.exception === nothing
            @test isequal(woven.value, native.value)
            @test typeof(woven.value) === typeof(native.value)
            @test woven.observation == expected
        end
    end
end

@testset "Execution frames keep signature specialization annotations" begin
    source = quote
        const LOG = Any[]
        function relaxed(
            @nospecialize(x),
            y::Int,
            @nospecialize(z::Real),
            Base.@nospecialize(ws...);
            @nospecialize(k = 1)
        )
            (x, y, z, ws, k)
        end
        short(@nospecialize x) = x
        defaulted(@nospecialize(x = 1)) = x
        outer_default(@nospecialize(x) = 2) = x
        specialized(@specialize(x)) = x
        typed(@nospecialize(::Int), y) = y
    end
    calls = :((
        relaxed(:a, 2, 3.5, 4, 5; k = 6),
        relaxed(nothing, 1, 1),
        short("s"),
        defaulted(),
        defaulted(3),
        outer_default(),
        outer_default(4),
        specialized(7),
        typed(1, 8)
    ))
    names = (:relaxed, :short, :defaulted, :outer_default, :specialized, :typed)
    masks(scope) = Dict(
        n => sort([(m.nargs, m.nospecialize) for m in methods(Core.eval(scope, n)).ms])
        for n in names
    )
    native = Module(gensym(:Native))
    Core.eval(native, deepcopy(source))
    expected = Core.eval(native, calls)
    expected_masks = masks(native)
    @test expected_masks[:relaxed] |> last |> last != 0
    advices = (
        before = @AdviceBefore(jp -> :(() -> push!(LOG, :before))),
        typed = @AdviceBeforeWithArgs(:typed, jp -> :(info -> push!(LOG, info.args))),
        mutable = @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(info -> push!(LOG, Tuple(info.args)))
        ),
        around = @AdviceAround(jp -> :(proceed -> proceed())),
        around_args = @AdviceAroundWithArgs(
            jp -> :(
                (proceed, info) ->
                    (push!(LOG, info.args); proceed(info.args, info.kargs))
            )
        )
    )
    for (label, advice) in pairs(advices)
        woven_source = weave(source, [Aspect(PC(:execution_function), advice)])
        scope = Module(gensym(:Woven))
        Core.eval(scope, woven_source)
        @test (label, Core.eval(scope, calls)) == (label, expected)
        # The woven methods keep the specialization of the original declarations.
        @test (label, masks(scope)) == (label, expected_masks)
        if label in (:typed, :mutable, :around_args)
            @test (:a, 2, 3.5, (4, 5)) in Core.eval(scope, :LOG)
        end
        # The execution frame declares the same annotations on its own parameters.
        frames = Expr[]
        walk(ex) =
            ex isa Expr && (
                Meta.isexpr(ex, :function) &&
                occursin("#execution", sprint(show, ex.args[1])) &&
                push!(frames, ex);
                foreach(walk, ex.args)
            )
        walk(woven_source)
        @test !isempty(frames)
        annotated(frame) = count(
            a ->
                Meta.isexpr(a, :macrocall) &&
                last(AspectWeaver.Weaving.macro_reference(a.args[1], Base, identity)) in
                (Symbol("@nospecialize"), Symbol("@specialize")),
            AspectWeaver.Weaving.ex_args(let s = frame.args[1]
                while !Meta.isexpr(s, :call)
                    s = s.args[1]
                end
                s
            end)
        )
        @test (label, sort(annotated.(frames))) == (label, sort([4, 1, 1, 1, 1, 0]))
    end
end

@testset "Default argument expressions are opt-in joinpoints" begin
    W = AspectWeaver.Weaving
    E = AspectWeaver.Weaving.EzXML
    # The factory, the XPath and the DSL.
    weight = PC(:default_argument; owner = :build30, parameter = :weight)
    anydefault = PC(:default_argument)
    @test weight isa W.PointcutDefaultArgument
    @test weight.owner === :build30 && weight.parameter === :weight
    @test isnothing(anydefault.keyword) && isnothing(anydefault.position)
    @test W.to_xpath(anydefault) == "//defaultarg"
    @test W.to_xpath(weight) == "//defaultarg[@owner='build30'][@name='weight']"
    @test W.to_xpath(
        PC(
            :default_argument;
            owner = "build",
            parameter = "w",
            keyword = true,
            position = 1
        )
    ) ==
          "//defaultarg[contains(@owner, 'build')][contains(@name, 'w')][@keyword='true'][@position='1']"
    for pc in (
        weight,
        anydefault,
        PC(:default_argument; keyword = false, position = 2),
        PC(:default_argument; owner = "b", parameter = "w", keyword = true)
    )
        @test isequal(parse_pointcut(repr(pc)), pc)
    end
    @test repr(anydefault) ==
          "PC(:default_argument; owner=nothing, parameter=nothing, keyword=nothing, position=nothing, file=\"\", line=0)"
    for (key, bad) in (
        (:owner, 1),
        (:parameter, 1),
        (:keyword, 1),
        (:keyword, :yes),
        (:position, 0),
        (:position, true),
        (:position, 1.0)
    )
        @test_throws ArgumentError PC(:default_argument; (key => bad,)...)
    end
    @test_throws ArgumentError PC(:default_argument; pattern = :x)
    for pc in (
        anydefault,
        anydefault | PC(:call_function),
        PC(:call_function) & Within(anydefault)
    )
        @test W.selects_default_arguments(pc)
        @test !W.selects_operations(pc)
    end
    @test !W.selects_default_arguments(PC(:short_circuit) | PC(:call_function))
    # Only argument-free Before is supported.
    before(label) = @AdviceBefore(jp -> :(() -> push!(events, $(QuoteNode(label)))))
    @test Aspect(anydefault, before(:x)) isa Aspect
    for advice in (
        @AdviceAfter(jp -> :(() -> nothing)),
        @AdviceAfterReturning(jp -> :(v -> nothing)),
        @AdviceAfterThrowing(jp -> :(e -> nothing)),
        @AdviceAround(jp -> :((f, args...) -> f(args...))),
        @AdviceBeforeWithArgs(jp -> :((args...) -> nothing))
    )
        @test_throws ArgumentError Aspect(anydefault, advice)
        @test_throws ArgumentError Aspect(anydefault & Within(PC(:module)), advice)
    end

    code = quote
        seed30() = (push!(events, :seed); 2)
        weight30(x) = (push!(events, (:weight, x)); 10x)
        function build30(x = seed30(); weight = weight30(x))
            x + weight
        end
        apply30(f, y = 1) = f(y)
        lambda30 = (a = 1) -> a
        (build30(), build30(5), build30(5; weight = 7), build30(; weight = 7))
    end
    xml(st; default_arguments = false) = W.structure_index(st; default_arguments)
    positions(index, pc) = first.(W.selected_occurrences(index, pc))
    plain = xml(code)
    opted = xml(code; default_arguments = true)
    # Without a default-argument selection, the index has no new element, also when it
    # is built for short-circuit expressions.
    @test isempty(E.findall("//defaultarg", plain.doc))
    @test isempty(E.findall("//defaultarg", W.structure_index(code; operations = true).doc))
    nodes = E.findall("//defaultarg", opted.doc)
    @test [(n["owner"], n["name"], n["keyword"], n["position"]) for n in nodes] == [
        ("build30", "weight", "true", "1"),
        ("build30", "x", "false", "1"),
        ("apply30", "y", "false", "2")
    ]
    # The occurrences are inside their function's element in AST order, keyword
    # declarations first, and anonymous functions have none.
    @test all(n -> E.nodename(E.parentnode(n)) == "function", nodes)
    # Existing selections and ids do not change; calls in defaults stay unselected.
    for pc in (
        PC(:call_function),
        PC(:call_function; pattern = :seed30),
        PC(:execution_function),
        PC(:xpath; xpath = "//function/call")
    )
        expected = positions(plain, pc)
        @test positions(opted, pc) == expected
    end
    @test length(positions(opted, PC(:call_function; pattern = :seed30))) == 0
    @test [
        n["_ajid"] for n in E.findall("//*[@_ajid][not(self::defaultarg)]", opted.doc)
    ] == [n["_ajid"] for n in E.findall("//*[@_ajid]", plain.doc)]
    # Selection by owner, name, kind and position.
    count_of(pc) = length(W.selected_occurrences(opted, pc))
    @test count_of(anydefault) == 3
    @test count_of(PC(:default_argument; owner = :build30)) == 2
    @test count_of(PC(:default_argument; owner = "30")) == 3
    @test count_of(PC(:default_argument; owner = :build)) == 0
    @test count_of(PC(:default_argument; parameter = :weight)) == 1
    @test count_of(PC(:default_argument; keyword = false)) == 2
    @test count_of(PC(:default_argument; keyword = true)) == 1
    @test count_of(PC(:default_argument; position = 2)) == 1
    @test count_of(PC(:default_argument; keyword = false, position = 1)) == 1
    @test count_of(anydefault & Within(PC(:execution_function; pattern = :apply30))) == 1

    function evaluate(body, transform = identity)
        scope = Module(gensym(:Defaults))
        Core.eval(scope, :(events = Any[]))
        value = try
            Core.eval(scope, transform(body))
        catch err
            err
        end
        (; value, events = Core.eval(scope, :events))
    end
    run(body, aspects) = evaluate(body, ex -> weave(ex, aspects))
    native(body) = evaluate(body)
    aspects = [
        Aspect(PC(:default_argument; owner = :build30, parameter = :x), before(:x)),
        Aspect(weight, before(:w))
    ]
    definitions = quote
        seed30() = (push!(events, :seed); 2)
        weight30(x) = (push!(events, (:weight, x)); 10x)
        function build30(x = seed30(); weight = weight30(x))
            x + weight
        end
    end
    # The value of an argument does not tell whether its default ran.
    for (call, value, events) in (
        (:(build30()), 22, [:x, :seed, :w, (:weight, 2)]),
        (:(build30(5)), 55, [:w, (:weight, 5)]),
        (:(build30(5; weight = 7)), 12, Any[]),
        (:(build30(; weight = 7)), 9, [:x, :seed]),
        (:(build30(2)), 22, [:w, (:weight, 2)])
    )
        body = Expr(:block, definitions.args..., call)
        r = run(body, aspects)
        @test (call, r.value, r.events) == (call, value, events)
        # Without the advice the values and the evaluation order are the native ones.
        n = native(body)
        @test (call, n.value, n.events) ==
              (call, value, filter(e -> !(e in (:x, :w)), events))
    end

    # Earlier arguments, outer names of later arguments, and a throwing default.
    body = quote
        b = 100
        f(a, c = a + 1, d = b; b = c * 2, e = (push!(events, :e); b + d)) =
            (a, c, d, b, e)
        g(x = error("boom"), y = (push!(events, :y); 1)) = (push!(events, :body); x + y)
        (f(1), f(1, 5), f(1; b = 3), try
            g()
        catch err
            err isa ErrorException ? :caught : rethrow()
        end)
    end
    r = run(body, [Aspect(anydefault, before(:default))])
    n = native(body)
    @test r.value ==
          n.value ==
          ((1, 2, 100, 4, 104), (1, 5, 100, 10, 110), (1, 2, 100, 3, 103), :caught)
    @test n.events == [:e, :e, :e]
    @test r.events == [
        :default,
        :default,
        :default,
        :default,
        :e,
        :default,
        :default,
        :default,
        :e,
        :default,
        :default,
        :default,
        :e,
        :default
    ]

    # Optional positional arguments define the same methods, which dispatch as natively.
    body = quote
        h(x::Int, y::Int = 1) = (:int, x + y)
        h(x::String, y = "!") = (:string, x * y)
        h(x::Int, y::String) = (:mixed, y)
        (h(1), h(1, 2), h("a"), h("a", "b"), h(1, "s"), length(methods(h)))
    end
    r = run(body, [Aspect(PC(:default_argument; owner = :h), before(:h))])
    @test r.value == native(body).value
    @test r.events == [:h, :h]

    # Annotations, where clauses and return types keep the default in place.
    body = quote
        k(@nospecialize(x = 1), @nospecialize(y) = 2; @nospecialize(z = 3)) = x + y + z
        m(x::T = one(Int)) where {T} = x
        function n(x = 2)::Float64
            x
        end
        (k(), k(10, 20; z = 30), m(), n())
    end
    r = run(body, [Aspect(anydefault, before(:default))])
    @test r.value == native(body).value == (6, 60, 1, 2.0)
    @test r.events == [:default, :default, :default, :default, :default]

    # Execution advice of the same function runs after the defaults are evaluated.
    body = quote
        p(x = (push!(events, :rhs); 1)) = (push!(events, :body); x)
        p()
    end
    for execution in (
        before(:execution),
        @AdviceBeforeWithArgs(jp -> :((args...) -> push!(events, (:execution, args...))))
    )
        r = run(
            body,
            [
                Aspect(PC(:execution_function; pattern = :p), execution),
                Aspect(anydefault, before(:default))
            ]
        )
        @test r.value == 1
        @test r.events[1:2] == [:default, :rhs]
        @test r.events[end] == :body && length(r.events) == 4
    end
end

@testset "Woven methods keep their source lines" begin
    # The frame holds the body, so the method keeps a copy of the body's first line
    # node, and the pointcut marker is a meta statement that carries no debug line.
    source = Meta.parseall(
        """
        function lined(x)
            x > 0 || error("lined")
            x
        end
        """;
        filename = "lined-source.jl"
    )
    aspects =
        [Aspect(@PointcutExecutionFunction(:lined), @AdviceAfter(jp -> :(() -> nothing)))]
    woven = weave(source, aspects; config = AspConfig(preserve_linenumbernodes = true))
    files = Set{Any}()
    collect_files!(x) =
        x isa LineNumberNode ? push!(files, x.file) :
        x isa Expr ? foreach(collect_files!, x.args) : nothing
    collect_files!(woven)
    @test Symbol("lined-source.jl") in files
    @test !any(file -> occursin("AOP", string(file)), files)
    marker = AspectWeaver.Weaving.debug_marker(first(aspects).pointcut)
    @test Meta.isexpr(marker, :meta) && marker.args[1] === :aop
    scope = Module(gensym(:Lined))
    Core.eval(scope, woven)
    method = only(methods(Core.eval(scope, :lined)))
    @test (method.file, method.line) == (Symbol("lined-source.jl"), 1)
    frames = try
        Base.invokelatest(Core.eval(scope, :lined), -1)
        []
    catch
        stacktrace(catch_backtrace())
    end
    @test any(fr -> basename(string(fr.file)) == "lined-source.jl" && fr.line == 2, frames)
end

@testset "Unnamed expanded annotations reject Around as they reject WithArgs" begin
    # `Expr(:meta, :nospecialize, :x)` is an unnamed declaration; Around passes the
    # arguments to the frame as WithArgs does, so both are rejected the same way.
    scope = Module(gensym(:Expanded))
    expanded = macroexpand(scope, :(f(@nospecialize(x)) = x))
    @test Meta.isexpr(expanded.args[1].args[2], :meta)
    input = Expr(:block, expanded, :(f(1)))
    for advice in
        (@AdviceAround(jp -> :(p -> p())), @AdviceBeforeWithArgs(jp -> :(info -> nothing)))
        aspects = [Aspect(@PointcutExecutionFunction(:f), advice)]
        @test_throws ArgumentError weave(input, aspects)
        diagnostics = WeaveDiagnostic[]
        woven = weave(input, aspects; strict = false, diagnostics)
        @test any(d -> d.kind == :unsupported, diagnostics)
        @test Core.eval(Module(gensym(:Lenient)), woven) == 1
    end
end

@testset "Destructured arguments keep their method line under WithArgs" begin
    source = Meta.parseall(
        """
        f((a, b)) = a + b
        g((; x), y = 2) = x * y
        """;
        filename = "destructured.jl"
    )
    for advice in
        (@AdviceBeforeWithArgs(jp -> :(info -> nothing)), @AdviceAround(jp -> :(p -> p())))
        aspects = [Aspect(@PointcutExecutionFunction(nothing), advice)]
        woven = weave(source, aspects; config = AspConfig(preserve_linenumbernodes = true))
        scope = Module(gensym(:Destructured))
        Core.eval(scope, woven)
        lines(name) = sort([(m.file, m.line) for m in methods(Core.eval(scope, name))])
        @test lines(:f) == [(Symbol("destructured.jl"), 1)]
        @test lines(:g) == [(Symbol("destructured.jl"), 2), (Symbol("destructured.jl"), 2)]
        @test Base.invokelatest(Core.eval(scope, :f), (1, 2)) == 3
        @test Base.invokelatest(Core.eval(scope, :g), (; x = 3)) == 6
    end
end

@testset "Function normalization preserves attribute slots" begin
    AJ = AspectWeaver
    forms = (
        body -> Expr(:function, :(f(x)), body),
        body -> Expr(:function, :(f(x::Int)::Int), body),
        body -> Expr(:function, Expr(:where, :(f(x::T)), :T), body),
        body -> Expr(:(=), :(f(x)), body),
        body -> Expr(:(->), :x, body),
        body -> Expr(:function, Expr(:tuple, :x), body)
    )
    calls = PC(:call_function; pattern = :g)
    for form in forms, slot = 1:3
        source = form(:(g(x)))
        tags = [
            last(AJ.Weaving.appendmeta(tag, :(f(x) = x)).args) for
            tag in (:first_tag, :second_tag)
        ]
        splice!(source.args, slot:(slot-1), tags)
        original = deepcopy(source)
        normalized = AJ.Weaving.block_function_body!(copy(source))
        @test findall(a -> a isa AJ.Weaving.AJNodeType, normalized.args) == [slot, slot+1]
        @test normalized.args[slot:(slot+1)] == tags
        selected = select_joinpoints(source, calls)
        @test source == original
        @test length(selected.occurrences) == 1
        @test length(select_joinpoints(selected.selection_input, calls).occurrences) == 1
    end
    for tagcount = 1:3, slot = 1:2
        source = :(function f end)
        tags = [
            last(AJ.Weaving.appendmeta(Symbol(:tag, i), :(f(x) = x)).args) for
            i = 1:tagcount
        ]
        splice!(source.args, slot:(slot-1), tags)
        saved = deepcopy(source)
        @test isempty(select_joinpoints(source, calls).occurrences)
        @test source == saved
    end
    initial = select_joinpoints(:(@attr tracked function f end), calls)
    @test isempty(select_joinpoints(initial.selection_input, calls).occurrences)
end

@testset "Return-type closures cannot silently capture a different execution binding" begin
    pc = PC(:execution_function; pattern = :work)
    advices = (
        @AdviceBefore(_ -> :(() -> 0)),
        @AdviceBeforeWithArgs(:typed, _ -> :(info -> 0)),
        @AdviceAfterReturning(_ -> :(value -> 0)),
        @AdviceAround(_ -> :(proceed -> proceed()))
    )
    declarations = (
        :(function work(x)::keep(() -> x)
            ;x = 7;
            1;
        end),
        :(function work(x)::keep(() -> t)
            ;local t = 7;
            1;
        end),
        :(function work(x)::keep(() -> x)
            ;set() = (x = 7);
            set();
            1;
        end),
        :(function work(x)::keep(() -> x)
            ;x += 7;
            1;
        end),
        Expr(
            :function,
            Expr(:(::), :(work(x)), Expr(:call, :keep, Expr(:->, Expr(:tuple), :x))),
            :(
                begin
                    x = 7
                    1
                end
            )
        )
    )
    for declaration in declarations
        source = quote
            const saved = Ref{Any}()
            keep(getter) = (saved[] = getter; Int)
            $declaration
            work(0)
            saved[]()
        end
        @test Core.eval(Module(gensym(:NativeReturnCapture)), source) == 7
        for advice in advices
            err = try
                weave(source, [Aspect(pc, advice)])
                nothing
            catch e
                e
            end
            @test err isa ArgumentError
            @test occursin("closure may capture", sprint(showerror, err))
        end
    end
    opaque = quote
        const saved = Ref{Any}()
        keep(getter) = (saved[] = getter; Int)
        macro initialize_return_local()
            esc(:(local t = 7))
        end
        function work(x)::keep(() -> t)
            @initialize_return_local()
            1
        end
        work(0)
        saved[]()
    end
    @test Core.eval(Module(gensym(:NativeReturnMacro)), Expr(:toplevel, opaque.args...)) ==
          7
    @test_throws ArgumentError weave(opaque, [Aspect(pc, first(advices))])
    safe = (
        (:(function work(x)::keep(() -> x[1])
            ;x[1] = 7;
            1;
        end), :([0]), 7),
        (:(function work(x)::keep(() -> x)
            ;1;
        end), 7, 7),
        (:(function work(x)::Int
            ;saved[] = () -> x;
            x = 7;
            1;
        end), 0, 7),
        (:(function work(x)::keep(() -> 7)
            ;x = 8;
            1;
        end), 0, 7),
        (:(function work(x)::keep(() -> x)
            ;let x = 8
                x = 9
            end;
            1;
        end), 7, 7),
        (:(function work(x)::(
            let x = 7
                keep(() -> x);
            end
        )
            ;x = 8;
            1;
        end), 0, 7),
        (:(function work(x)::keep(() -> x)
            ;(x -> x + 1)(8);
            1;
        end), 7, 7)
    )
    for (declaration, argument, expected) in safe
        source = quote
            const saved = Ref{Any}()
            keep(getter) = (saved[] = getter; Int)
            $declaration
            work($argument)
            saved[]()
        end
        @test Core.eval(Module(gensym(:NativeReturnCapture)), source) == expected
        for advice in advices
            woven = weave(source, [Aspect(pc, advice)])
            @test Core.eval(Module(gensym(:WovenReturnCapture)), woven) == expected
        end
    end
end

@testset "Return type annotations stay in the method's scope when woven" begin
    pc = PC(:execution_function; pattern = :work)
    noop = @AdviceBefore(_ -> :(() -> nothing))
    toplevel(ex) = Meta.isexpr(ex, :block) ? Expr(:toplevel, ex.args...) : ex
    outcome(source) =
        try
            Core.eval(Module(gensym(:ReturnType)), toplevel(deepcopy(source)))
        catch err
            typeof(err)
        end
    function same_as_native(source; advices = (noop,))
        expected = outcome(source)
        for advice in advices
            @test outcome(weave(source, [Aspect(pc, advice)])) == expected
        end
        expected
    end

    # An annotation in a binding of the body only reads its type name.
    with_args = @AdviceBeforeWithArgs(:typed, _ -> :(info -> nothing))
    for body in (
        :(local x::Int = 1; x),
        :(local x = 1; x),
        :(x::Int = 1; x),
        :((y::Int, z) = (1, 2); y + z)
    )
        source = quote
            count = Ref(0)
            function work(a = 0)::(count[] += 1; R = Int; R)
                $body
            end
            (work(), count[])
        end
        @test same_as_native(source; advices = (noop, with_args))[2] == 1
    end

    # A declared `global` is not a local the frame could lose.
    for source in (
        quote
            g = 0
            function work()::(global g += 1; @isdefined(t) ? Int : Float64)
                local t = 0
                1
            end
            ((work(), work()), g)
        end,
        quote
            a = 0
            b = 0
            function work()::(global a, b = 1, 2; @isdefined(t) ? Int : Float64)
                local t = 0
                1
            end
            (work(), a, b)
        end,
        quote
            g = 0
            function work()::(global g; g = 5; @isdefined(t) ? Int : Float64)
                local t = 0
                1
            end
            (work(), g)
        end
    )
        same_as_native(source)
    end

    # Real bindings of the type next to a global stay rejected.
    for source in (
        :(function work()::(global g = (u = 1); @isdefined(t) ? Int : Float64)
            local t = 0
            u
        end),
        :(function work()::(h() = (global g = 1);
        g = 2;
        h();
        @isdefined(t) ? Int : Float64)
            local t = 0
            g
        end)
    )
        @test_throws ArgumentError weave(source, [Aspect(pc, noop)])
    end

    # A `return` written in the type leaves the method.
    events_advices = (
        @AdviceBefore(_ -> :(() -> push!(events, :before))),
        @AdviceBeforeWithArgs(:typed, _ -> :(info -> push!(events, :before))),
        @AdviceAround(_ -> :(p -> (push!(events, :around); p()))),
        @AdviceAfterReturning(_ -> :(v -> push!(events, :after)))
    )
    returned = quote
        events = Any[]
        function work(x)::(x > 0 ? (@isdefined(t) ? Int : Float64) : (return :early))
            local t = 0
            push!(events, :body)
            x
        end
        (work(-1), copy(events), work(2) isa Float64, count(==(:body), events))
    end
    @test same_as_native(returned)[1:2] == (:early, Any[])
    for advice in events_advices
        result = outcome(weave(returned, [Aspect(pc, advice)]))
        @test result[1:2] == (:early, Any[])
        @test result[4] == 1
    end
    same_as_native(
        quote
            function work((a, b))::(@isdefined(t) ? Int : (return :early))
                local t = 0
                a + b
            end
            work((1, 2))
        end;
        advices = (noop, with_args)
    )
    @test same_as_native(quote
        function work(x)::(x > 0 ? (() -> (return Float64))() : t)
            local t = 0
            x
        end
        work(1)
    end) === 1.0
    @test same_as_native(
        quote
            function work()::(@isdefined(t) ? Int : (:(return 1); Float64))
                local t = 0
                1
            end
            work()
        end
    ) === 1.0

    if isdefined(Base, Symbol("@__FUNCTION__"))
        for source in (
            quote
                seen = Any[]
                function work()::(
                    push!(seen, @__FUNCTION__);
                    @isdefined(t) ? Int : Float64
                )
                    local t = 0
                    1
                end
                (work(), only(seen) === work)
            end,
            quote
                seen = Any[]
                function work()::(
                    push!(seen, @__FUNCTION__);
                    @isdefined(t) ? Int : Float64
                )
                    local t = 0
                    push!(seen, @__FUNCTION__)
                    1
                end
                (work(), length(seen), all(==(work), seen))
            end,
            quote
                seen = Any[]
                function work(
                    x::T;
                    k = 1
                )::(push!(seen, @__FUNCTION__); @isdefined(t) ? T : Float64) where {T}
                    local t = 0
                    push!(seen, @__FUNCTION__)
                    x
                end
                (work(1), length(seen), all(==(work), seen))
            end,
            quote
                seen = Any[]
                function work((
                    a,
                    b
                ))::(push!(seen, @__FUNCTION__); @isdefined(t) ? Int : Float64)
                    local t = 0
                    a + b
                end
                (work((1, 2)), only(seen) === work)
            end,
            quote
                seen = Any[]
                function work()::(
                    push!(seen, @__FUNCTION__);
                    @isdefined(t) ? Int : Float64
                )
                    local t = 0
                    inner() = @__FUNCTION__
                    push!(seen, inner())
                    1
                end
                (
                    work(),
                    length(seen),
                    seen[1] === work,
                    seen[2] !== work,
                    seen[2] isa Function
                )
            end
        )
            result = same_as_native(source; advices = (noop, with_args))
            @test result isa Tuple
        end
    end

    # A macro in the type may hide a closure over a body local.
    hidden = quote
        t = 99
        const saved = Ref{Any}()
        keep(getter) = (saved[] = getter; Int)
        macro getter()
            esc(:(() -> t))
        end
        function work()::keep(@getter())
            local t = 7
            1
        end
        (work(), saved[]())
    end
    @test outcome(hidden) == (1, 7)
    err = try
        weave(hidden, [Aspect(pc, noop)])
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("closure may capture", sprint(showerror, err))
    diagnostics = WeaveDiagnostic[]
    @test outcome(weave(hidden, [Aspect(pc, noop)]; strict = false, diagnostics)) == (1, 7)
    @test any(d -> d.kind === :unsupported, diagnostics)
    for source in (
        quote
            macro T()
                :Int
            end
            function work(x)::@T()
                x
            end
            work(1)
        end,
        quote
            function work(x)::@NamedTuple{a::Int}
                y = x
                (a = y,)
            end
            work(1)
        end,
        quote
            macro T()
                :Int
            end
            function work(x)::(:(@T()); Int)
                y = x
                y
            end
            work(1)
        end
    )
        same_as_native(source)
    end
end

@testset "Return type limitations follow the unsupported route" begin
    pc = PC(:execution_function; pattern = :work)
    toplevel(ex) = Meta.isexpr(ex, :block) ? Expr(:toplevel, ex.args...) : ex
    run_source(source) = Core.eval(Module(gensym(:Lenient)), toplevel(source))
    limited = (
        quote
            const saved = Ref{Any}()
            keep(getter) = (saved[] = getter; Int)
            function work(x)::keep(() -> t)
                local t = 7
                1
            end
            (work(0), saved[]())
        end,
        quote
            function work()::(u = 1; @isdefined(t) ? Int : Float64)
                local t = 0
                u
            end
            work()
        end
    )
    for source in limited
        expected = run_source(deepcopy(source))
        calls = Ref(0)
        counted = @AdviceBefore(_ -> begin
            calls[] += 1
            :(() -> nothing)
        end)
        @test_throws ArgumentError weave(deepcopy(source), [Aspect(pc, counted)])
        diagnostics = WeaveDiagnostic[]
        woven = weave(deepcopy(source), [Aspect(pc, counted)]; strict = false, diagnostics)
        @test run_source(woven) == expected
        @test calls[] == 0
        unsupported = filter(d -> d.kind === :unsupported, diagnostics)
        @test length(unsupported) == 1
        @test only(unsupported).aspect_index == 1
        @test length(only(unsupported).locations) == 1
        @test only(unsupported).applied_count == 0
        @test !any(d -> d.kind === :internal_error, diagnostics)
    end

    # A rejected function keeps its original code; everything else is still woven.
    mixed = quote
        const saved = Ref{Any}()
        keep(getter) = (saved[] = getter; Int)
        events = Any[]
        inner() = (push!(events, :inner); 1)
        function work(x)::keep(() -> t)
            local t = 7
            inner()
        end
        other() = (push!(events, :other); 2)
        (work(0), other(), saved[](), events)
    end
    aspects = [
        Aspect(pc, @AdviceBefore(_ -> :(() -> push!(events, :work)))),
        Aspect(
            PC(:execution_function; pattern = :other),
            @AdviceBefore(_ -> :(() -> push!(events, :before_other)))
        ),
        Aspect(
            PC(:call_function; pattern = :inner),
            @AdviceBefore(_ -> :(() -> push!(events, :before_inner)))
        )
    ]
    diagnostics = WeaveDiagnostic[]
    woven = weave(deepcopy(mixed), aspects; strict = false, diagnostics)
    @test run_source(woven) == (1, 2, 7, Any[:before_inner, :inner, :before_other, :other])
    @test count(d -> d.kind === :unsupported, diagnostics) == 1

    # A control-flow entry frames the same execution.
    entry = quote
        const saved = Ref{Any}()
        keep(getter) = (saved[] = getter; Int)
        inner() = 1
        function work(x)::keep(() -> t)
            local t = 7
            inner()
        end
        (work(0), saved[]())
    end
    diagnostics = WeaveDiagnostic[]
    woven = weave(
        deepcopy(entry),
        [
            Aspect(
                PC(:call_function; pattern = :inner) & CFlow(pc),
                @AdviceBefore(_ -> :(() -> nothing))
            )
        ];
        strict = false,
        diagnostics
    )
    @test run_source(woven) == (1, 7)
    @test any(d -> d.kind === :unsupported, diagnostics)
    @test !any(d -> d.kind === :internal_error, diagnostics)

    # Generator failures are not limitations of the source and still propagate.
    failing = @AdviceBefore(_ -> error("generator failure"))
    diagnostics = WeaveDiagnostic[]
    @test_throws ErrorException weave(
        :(function work()::(R = Int; R)
            1
        end),
        [Aspect(pc, failing)];
        strict = false,
        diagnostics
    )
    @test any(d -> d.kind === :internal_error, diagnostics)
end

@testset "A callable receiver's rebinding stays in the execution frame" begin
    init = quote
        struct Counter
            n::Int
        end
        mutable struct Accumulator
            n::Int
        end
        events = Any[]
    end
    counter = PC(:execution_function; pattern = "Counter")
    accumulator = PC(:execution_function; pattern = "Accumulator")
    body = quote
        function (self::Counter)()
            self = Counter(2)
            0
        end
        function (self::Accumulator)(by)
            self.n += by
            self = Accumulator(0)
            self.n
        end
        accumulator = Accumulator(1)
        (Counter(1)(), accumulator(2), accumulator.n)
    end
    fixture = (; init, body, observe = :(copy(events)))
    back = @AdviceAppendBack(_ -> :(self.n))
    passthrough = @AdviceAround(_ -> :(p -> p()))
    for (pc, expected) in ((counter, (1, 0, 3)), (accumulator, (0, 3, 3)))
        for aspects in ([Aspect(pc, back)], [Aspect(pc, back), Aspect(pc, passthrough)])
            result = run_fixture(fixture; transform = ex -> weave(ex, aspects))
            @test result.exception === nothing
            @test result.value == expected
        end
    end
    for advice in (
        @AdviceAfter(_ -> :(() -> push!(events, self.n))),
        @AdviceAfterReturning(_ -> :(_ -> push!(events, self.n)))
    )
        result =
            run_fixture(fixture; transform = ex -> weave(ex, [Aspect(counter, advice)]))
        @test result.exception === nothing
        @test result.observation == [1]
    end
end

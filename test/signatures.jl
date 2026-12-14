@testset "Structured signature conditions" begin
    cases = [
        (nothing, "f(x)", true),
        ([], "f()", true),
        ([], "f(x)", false),
        ([AAny(:x)], "f(x)", true),
        ([AAny(:x)], "f(y)", false),
        ([AAny()], "f(x::Int)", true),
        ([AAny()], "f(x,y)", false),
        ([AType(:Int)], "f(x::Int)", true),
        ([AType(:Int)], "f(x::Float64)", false),
        ([AAny(hasdefault = true)], "f(x=1)", true),
        ([AAny(hasdefault = true)], "f(x)", false),
        ([VAAny()], "f(xs...)", true),
        ([VAAny()], "f(xs)", false),
        ([KAAny(:key)], "f(; key)", true),
        ([KAAny(:key)], "f(key)", false),
        ([KAType(:Int, :key; hasdefault = true)], "f(; key::Int=1)", true),
        ([KAType(:Int, :key; hasdefault = true)], "f(; key::Int)", false),
        ([KVAAny(:kwargs)], "f(; kwargs...)", true),
        ([KVAAny(:kwargs)], "f(; kwargs)", false),
        ([AType(:(Vector{Int}))], "f(x :: Vector{ Int })", true),
        ([AType(:(Vector{Int}))], "f(x::Vector{Float64})", false)
    ]
    for (conditions, signature, expected) in cases
        pc = @PointcutExecutionFunction(:f, conditions)
        hits = Ref(0)
        advice = @AdviceBefore(jp -> (hits[] += 1; :(() -> nothing)))
        input = Expr(:block, Meta.parse(signature * " = 1"))
        public_weave(input, [Aspect(pc, advice)])
        @test hits[] == Int(expected)
        @test !isempty(sprint(show, pc))
    end
    @test AspectWeaver.to_xpath(@PCExecFunc(:f, [])) ==
          AspectWeaver.to_xpath(@PointcutExecutionFunction(:f, []))
    named = (
        init = :(events = Any[]),
        body = Expr(:block, :(f(x; y = 2) = x+y), :(f(3; y = 4))),
        observe = :(copy(events))
    )
    withargs = @AdviceBeforeWithArgs(
        :mutable,
        jp -> :(info -> push!(events, (info.args, info.kargs)))
    )
    named_result = run_fixture(
        named;
        transform = ex -> public_weave(ex, [Aspect(@PCExecFunc(:f), withargs)])
    )
    @test named_result.exception === nothing
    @test named_result.value == 7
    @test named_result.observation == [([3], Dict(:y => 4))]
    for (definition, call, expected) in
        ((:(f(::Int) = 1), :(f(2)), 1), (:(f((a, b)) = a+b), :(f((2, 3))), 5))
        fixture = (
            init = :(events = Symbol[]),
            body = Expr(:block, definition, call),
            observe = :(copy(events))
        )
        advice = @AdviceBefore(jp -> :(() -> push!(events, :before)))
        result = run_fixture(
            fixture;
            transform = ex -> public_weave(ex, [Aspect(@PCExecFunc(:f), advice)])
        )
        @test result.exception === nothing
        @test result.value == expected
        @test result.observation == [:before]
    end
end

@testset "Anonymous typed execution arguments preserve dispatch and metadata" begin
    metadata = Any[]
    advice = @AdviceBeforeWithArgs(
        :mutable,
        jp -> begin
            push!(metadata, deepcopy(jp.original_arg_exprs))
            :(info -> push!(events, (info.args, info.kargs)))
        end
    )
    fixture = (
        init = :(events = Any[]),
        body = quote
            f(::Int; k = 2) = k
            f(::AbstractFloat; k = 2) = 10+k
            function bounded(::T, x::T)::T where T <: Integer
                x
            end
            function variadic(::Int, ::Vararg{Int})
                7
            end
            (f(3; k = 4), f(3.0), bounded(2, 3), variadic(1, 2, 3))
        end,
        observe = :(copy(events))
    )
    result = run_fixture(
        fixture;
        transform = ex -> public_weave(
            ex,
            [
                Aspect(@PCExecFunc(:f), advice),
                Aspect(@PCExecFunc(:bounded), advice),
                Aspect(@PCExecFunc(:variadic), advice)
            ]
        )
    )
    @test result.exception === nothing
    @test result.value == (4, 12, 3, 7)
    @test result.input_unchanged
    @test result.observation == [
        ([3], Dict(:k=>4)),
        ([3.0], Dict(:k=>2)),
        ([2, 3], Dict()),
        ([1, (2, 3)], Dict())
    ]
    @test length(metadata) == 4
    @test any(args -> any(a -> a == :(::Int), args), metadata)
    @test all(args -> !occursin("##argument", sprint(show, args)), metadata)
    for (definition, call) in
        ((:(f(::Int) = error("body")), :(f(1))), (:(f(::Int) = 1), :(f("bad"))))
        noop = @AdviceBeforeWithArgs(:mutable, jp -> :(info -> nothing))
        compare_fixture(
            (
                init = :(events=Any[]),
                body = Expr(:block, definition, call),
                observe = :(events)
            );
            transform = ex -> public_weave(ex, [Aspect(@PCExecFunc(:f), noop)])
        )
    end
    destructured = run_fixture(
        (init = :(events=Any[]), body = quote
            f((a, b)) = a+b
            f((2, 3))
        end, observe = :(copy(events)));
        transform = ex -> public_weave(ex, [Aspect(@PCExecFunc(:f), advice)])
    )
    @test destructured.exception === nothing
    @test destructured.value == 5
    @test destructured.observation == [([(2, 3)], Dict())]
end

@testset "Argument helpers" begin
    for (helper, kind, variadic) in (
        (AType, :normal, false),
        (VAType, :normal, true),
        (KAType, :kw, false),
        (KVAType, :kw, true)
    )
        arg = helper(:Int64, :x)
        @test arg isa ArgumentSpec
        @test arg.type == :Int64
        @test arg.kind == kind
        @test arg.isvariadic == variadic
        @test !arg.hasdefault
    end
    @test AType(Int64).type == :Int64
    @test KVAType(Int64, :kw).type == :Int64
    @test KAType(Int64, :key; hasdefault = true).hasdefault
    # Type objects without a single-name syntax would lose parameters or crash.
    @test AType(:(Vector{Int})).type == :(Vector{Int})
    for type in (Vector{Int}, Vector, Union{Int, Nothing}, Union{}, Tuple{})
        @test_throws ArgumentError AType(type)
        @test_throws ArgumentError KAType(type, :k)
    end
    @test AType(:(Tuple{}), :x).type == :(Tuple{})
    # Function and closure types are named `#sin`, `#1#2`: neither annotation syntax nor a binding.
    closure = let y = 1
        x -> x + y
    end
    for type in (typeof(sin), typeof(+), typeof(x -> x), typeof(closure))
        @test_throws ArgumentError AType(type)
        @test_throws ArgumentError KAType(type, :k)
    end
    source = quote
        f(::typeof(sin)) = 1
        f(; k::typeof(sin) = sin) = 2
    end
    for arg in (AType(:(typeof(sin))), KAType(:(typeof(sin)), :k; hasdefault = true))
        pc = PC(:execution_function; pattern = :f, args = [arg])
        @test length(select_joinpoints(source, pc).occurrences) == 1
    end
    # Only positional and keyword conditions exist; other kinds must not vanish.
    stray = ArgumentSpec(:pos, :x, nothing, false, false, nothing)
    @test_throws ArgumentError PC(:execution_function; pattern = :f, args = [stray])
    # Factory and dedicated constructors share one validation and normalization.
    calls = Ref(0)
    input = Any[KAAny(:z), ()->(calls[]+=1; AAny(:x)), KAAny(:a), AAny(:y)]
    saved = copy(input)
    built = (
        PC(:execution_function; pattern = :f, args = input),
        @PCExecFunc(:f, input),
        PC(:execution_arrow; args = input),
        @PointcutExecutionArrow(input)
    )
    @test calls[] == length(built)
    @test isequal(input, saved)
    @test all(pc -> getfield.(pc.args, :symbol) == [:x, :y, :a, :z], built)
    @test built[1].args == built[2].args && built[1].args !== built[2].args
    for (invalid, message) in (
        (:name, "args must be an iterable of argument conditions or nothing"),
        ([1], "args must contain argument conditions"),
        ([stray, 1], "args must contain argument conditions"),
        ([stray], "argument condition kind must be :normal or :kw, got :pos")
    )
        for make in (
            () -> PC(:execution_function; pattern = :f, args = invalid),
            () -> @PCExecFunc(:f, invalid),
            () -> @PointcutExecutionDoBlock(invalid)
        )
            @test_throws ArgumentError(message) make()
        end
    end
    @test !isempty(convert(String, AAny()))
    @test AspectWeaver.to_xpath(@PCExecFunc(:f, [AAny])) ==
          AspectWeaver.to_xpath(@PCExecFunc(:f, [AAny()]))
end

@testset "Signature metadata ordering and literal boundaries" begin
    W = AspectWeaver.Weaving
    unusual = Symbol("名'\"")
    args = [KAAny(:z), AType(:(Vector{Int}), unusual), KAAny(:a), VAAny(:tail)]
    original = copy(args)
    attrs = W.signature_attributes(args)
    @test first(attrs) == ("argcount" => "4")
    @test first.(attrs[2:end]) == [
        "arg$(i)_$(field)" for i = 1:4 for
        field in ("kind", "name", "hasname", "type", "variadic", "default")
    ]
    @test [last(attrs[3+6*i]) for i = 0:3] == [string(unusual), "tail", "a", "z"]
    @test [last(attrs[4+6*i]) for i = 0:3] == fill("true", 4)
    @test W.signature_attributes([AAny()])[4] == ("arg1_hasname" => "false")
    @test args == original
    @test W.signature_attributes(ArgumentSpec[]) == ["argcount" => "0"]
    @test W.execution_argument_predicates(nothing) == ""
    @test W.execution_argument_predicates(ArgumentSpec[]) == "[@argcount='0']"
    condition = AType(Symbol("型'\""), unusual; hasdefault = true)
    @test W.execution_argument_predicates([condition]) ==
          "[@argcount='1'][@arg1_kind='normal'][@arg1_variadic='false'][@arg1_default='true']" *
          "[@arg1_name=" *
          W.xpath_literal(string(unusual)) *
          "]" *
          "[@arg1_type=" *
          W.xpath_literal("s:型'\"") *
          "]"
    @test W.execution_argument_predicates([AAny(), KVAAny(:kwargs)]) ==
          "[@argcount='2'][@arg1_kind='normal'][@arg1_variadic='false'][@arg1_default='false']" *
          "[@arg2_kind='kw'][@arg2_variadic='true'][@arg2_default='false'][@arg2_name='kwargs']"
    raw = Any[
        Expr(:parameters),
        :x,
        Expr(:parameters, :(z::Int=1), :(a...), Expr(:parameters)),
        :(xs...)
    ]
    saved = deepcopy(raw)
    parsed = W.parse_arguments(raw)
    @test [(a.kind, a.symbol, a.isvariadic, a.hasdefault) for a in parsed] == [
        (:normal, :x, false, false),
        (:kw, :z, false, true),
        (:kw, :a, true, false),
        (:kw, nothing, false, false),
        (:normal, :xs, true, false)
    ]
    @test parsed[2].expression === raw[3].args[1]
    @test parsed[4].expression === raw[3].args[3]
    @test raw == saved
    callargs = W.parse_arguments(
        Any[Expr(:parameters, Expr(:kw, :b, 2)), Expr(:kw, :a, 1)];
        context = :call
    )
    @test [(a.kind, a.symbol, a.hasdefault) for a in callargs] == [(:kw, :b, true), (:kw, :a, true)]
end

@testset "Type keys keep structural characters in names apart" begin
    W = AspectWeaver.Weaving
    key = W.syntax_key
    # Ordinary keys are attribute values that explicit XPaths spell out.
    for (type, expected) in (
        (:Int, "s:Int"),
        (:(Vector{Int}), "curly(s:Vector,s:Int)"),
        (
            :(Dict{Symbol, Vector{Float64}}),
            "curly(s:Dict,s:Symbol,curly(s:Vector,s:Float64))"
        ),
        (:(Vector{<:Real}), "curly(s:Vector,<:(s:Real))"),
        (:(NTuple{3, Int}), "curly(s:NTuple,3,s:Int)"),
        (:(Val{:x}), "curly(s:Val,quote(s:x))"),
        (:(Base.Int), ".(s:Base,quote(s:Int))"),
        (:(Union{Int, Nothing}), "curly(s:Union,s:Int,s:Nothing)"),
        (Symbol("a:b"), "s:a:b")
    )
        @test key(type) == expected
    end
    special = [
        Symbol(s) for
        s in ("Int,s:Bool", "a(b", "a)b", "a:b", "a\\b", "a\\,b", "a,", "s:Int", "")
    ]
    @test key(special[1]) == "s:Int\\,s:Bool"
    @test key(special[5]) == "s:a\\\\b"
    @test key(Expr(:quote, :x)) == "\\:quote(s:x)"
    @test key(Text("s:Int")) == "\\:s:Int"
    syntaxes = Any[
        :(Tuple{Int, Bool}),
        :(Tuple{var"Int)", Bool}),
        :(Tuple{var"Int\\", Bool}),
        :Int,
        Text("s:Int"),
        Text("Int\\"),
        QuoteNode(:x),
        Expr(:quote, :x),
        Expr(:curly, :Tuple),
        Symbol("curly(s:Tuple)"),
        Expr(Symbol("s:Int")),
        Expr(:\, :Int),
        Expr(Symbol("\\quote"), :x),
        "a,b",
        Expr(:f),
        Expr(:f, Text("")),
        Expr(:f, Text(""), Text("")),
        special...,
        [Expr(:curly, :Tuple, s) for s in special]...,
        [Expr(:curly, :Tuple, s, :Bool) for s in special]...
    ]
    keys = map(key, syntaxes)
    @test allunique(keys)
    @test length(syntaxes) == length(unique(syntaxes)) # the syntaxes themselves are distinct

    count(ex, pc) = (
        length(W.selected_occurrences(W.structure_index(ex), pc)),
        length(W.selected_occurrences(W.structure_index(ex), AspectWeaver.to_xpath(pc)))
    )
    plain = :(Tuple{Int, Bool})
    tricky = :(Tuple{var"Int,s:Bool"})
    for (written, other) in ((plain, tricky), (tricky, plain))
        definition = Expr(:block, Expr(:(=), Expr(:call, :f, Expr(:(::), :x, written)), 1))
        @test count(definition, @PointcutExecutionFunction(:f, [AType(written)])) == (1, 1)
        @test count(definition, @PointcutExecutionFunction(:f, [AType(other)])) == (0, 0)
        assignment = Expr(:block, Expr(:(=), Expr(:(::), :x, written), 1))
        @test count(assignment, Pointcut(:assignment; pattern = :x, type = written)) ==
              (1, 1)
        @test count(assignment, Pointcut(:assignment; pattern = :x, type = other)) == (0, 0)
    end
    for s in special
        written = Expr(:curly, :Tuple, s)
        definition = Expr(:block, Expr(:(=), Expr(:call, :f, Expr(:(::), :x, written)), 1))
        for t in special
            expected = Int(s === t)
            pc = @PointcutExecutionFunction(:f, [AType(Expr(:curly, :Tuple, t))])
            @test count(definition, pc) == (expected, expected)
        end
    end
    lambda = :(map(x::Int -> x, [1]))
    @test length(
        W.selected_occurrences(
            W.structure_index(lambda),
            "//function[not(@name)][@arg1_type='s:Int']"
        )
    ) == 1
    escaped = Expr(:block, Expr(:(=), Expr(:call, :f, Expr(:(::), :x, special[1])), 1))
    @test length(
        W.selected_occurrences(
            W.structure_index(escaped),
            "//function[@arg1_type='s:Int\\,s:Bool']"
        )
    ) == 1
end

@testset "Named keyword conditions beside an unnamed one keep the XPath linear" begin
    W = AspectWeaver.Weaving
    function selections(pc, source)
        st = Expr(:toplevel, Meta.parse(source))
        xml = W.selected_occurrences(W.structure_index(st), pc)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.selected_occurrences(W.structure_index(st; plan), pc)
        @test first.(walk) == first.(xml)
        length(xml)
    end
    names(n) = [Symbol("k", lpad(i, 4, '0')) for i = 1:n]
    sizes = map((16, 64, 128, 256)) do n
        source = "f(; " * join([names(n - 1); :zzz], ", ") * ") = nothing"
        conditions = [[KAAny(k) for k in names(n - 1)]; KAAny(nothing)]
        pc = PC(:execution_function; pattern = :f, args = conditions)
        @test selections(pc, source) == 1
        typed = [conditions[1:(end-1)]; KAType(:Int, nothing)]
        @test selections(PC(:execution_function; pattern = :f, args = typed), source) == 0
        absent = [KAAny(:absent); conditions[2:end]]
        @test selections(PC(:execution_function; pattern = :f, args = absent), source) == 0
        ncodeunits(W.to_xpath(pc))
    end
    # Linear growth stays within sixteen-fold conditions; a product of them does not.
    @test sizes[4] < 20 * sizes[1]
    U = KAAny(nothing)
    cases = [
        # A repeated declaration is not taken by a single condition of its name.
        ([KAAny(:a), U], "f(; a, a)", 0),
        ([KAAny(:a), U], "f(; a, a = 1)", 0),
        ([KAAny(:a; hasdefault = true), U], "f(; a = 1, b)", 1),
        ([KAAny(:a; hasdefault = true), U], "f(; a, b)", 0),
        ([KAAny(:a), KAAny(nothing; hasdefault = true)], "f(; a, b = 1)", 1),
        ([KAAny(:a), KAAny(nothing; hasdefault = true)], "f(; a, b)", 0),
        ([KVAAny(:rest), U], "f(; rest..., a)", 1),
        ([KVAAny(:rest), U], "f(; rest, a)", 0),
        ([KAType(:Int, :a), KAType(:Real, nothing)], "f(; a::Int, b::Real)", 1),
        ([KAType(:Int, :a), KAType(:Real, nothing)], "f(; a::Real, b::Int)", 0),
        # The declaration of the given name is not available to the unnamed condition.
        ([KAAny(:a), KAType(:Int, nothing)], "f(; a::Int, b)", 0),
        ([KAAny(:a), KAType(:Int, nothing)], "f(; a::Int, b::Int)", 1),
        ([KAAny(Symbol("a|b")), U], "f(; var\"a|b\", c)", 1),
        ([KAAny(Symbol("a;b")), U], "f(; var\"a;b\", c)", 1),
        ([AAny(:p), KAAny(:a), U], "f(p; a, b)", 1),
        ([AAny(:p), KAAny(:a), U], "f(q; a, b)", 0)
    ]
    for (conditions, source, expected) in cases
        pc = PC(:execution_function; pattern = :f, args = conditions)
        @test selections(pc, source * " = nothing") == expected
    end
end

@testset "Unnamed keyword conditions match the declarations left by named ones" begin
    W = AspectWeaver.Weaving
    # Counts by XPath over the XML index and by predicates over the walk index.
    function selections(pc, signature)
        st = Expr(:toplevel, Meta.parse(signature * " = 1"))
        xml = W.selected_occurrences(W.structure_index(st), pc)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.selected_occurrences(W.structure_index(st; plan), pc)
        @test first.(walk) == first.(xml)
        (length(xml), length(walk))
    end
    U = KAAny(nothing)
    cases = [
        ([KAAny(:x), U], "f(; x, y)", true),
        ([U, KAAny(:x)], "f(; x, y)", true),
        ([KAAny(:y), U], "f(; x, y)", true),
        ([KAAny(:a), U], "f(; a, b)", true),
        ([KAAny(:z), U], "f(; x, y)", false),
        ([KAAny(:x), U], "f(; y, x)", true),
        ([KAAny(:b), U], "f(; zz, b)", true),
        ([KAAny(:zz), U], "f(; zz, b)", true),
        ([U, U], "f(; x, y)", true),
        ([U, U, KAAny(:y)], "f(; x, y, z)", true),
        ([U, KAAny(:y), U], "f(; z, y, x)", true),
        ([U, U, U], "f(; x, y, z)", true),
        ([U, U], "f(; x, y, z)", false),
        ([U, U, U], "f(; x, y)", false),
        ([KAAny(:x), KAAny(:x)], "f(; x, y)", false),
        ([KAAny(:x), KAAny(:x), U], "f(; x, y, z)", false),
        ([AAny(:p), U], "f(p; x)", true),
        ([AAny(:p), U], "f(p, x)", false),
        ([U, AAny(:p)], "f(p; x)", true),
        # Type, default and variadic conditions apply to the declaration matched.
        ([KAType(:Int, nothing), U], "f(; a::String, b::Int)", true),
        ([U, KAType(:Int, nothing)], "f(; a::Int, b::String)", true),
        ([U, KAType(:Int, nothing)], "f(; a::String, b::String)", false),
        ([KAType(:Int, nothing), KAType(:Int, nothing)], "f(; a::Int, b::Int)", true),
        ([KAType(:Int, nothing), KAType(:Int, nothing)], "f(; a::Int, b)", false),
        ([KAType(:Int, :b), KAType(:Int, nothing)], "f(; a::Int, b::Int)", true),
        ([KAType(:Int, :a), KAType(:Int, nothing)], "f(; a::Int, b::String)", false),
        (
            [KAType(:String, nothing), KAAny(nothing; hasdefault = true), KAAny(:b)],
            "f(; a::Int=1, b, c::String)",
            true
        ),
        ([KAType(:Int, nothing), U, U], "f(; a::Int=1, b, c::String)", false),
        (
            [KAType(:Int, nothing; hasdefault = true), U, U],
            "f(; a::Int=1, b, c::String)",
            true
        ),
        ([KAAny(nothing; hasdefault = true), U], "f(; a, b=1)", true),
        ([KAAny(nothing; hasdefault = true), KAAny(:b)], "f(; a, b=1)", false),
        ([KVAAny(nothing), U], "f(; a, kw...)", true),
        ([KVAAny(nothing), KAAny(:kw)], "f(; a, kw...)", false),
        ([KVAAny(nothing), KAAny(:a)], "f(; a, kw...)", true),
        ([KAAny(:kw), U], "f(; a, kw...)", false),
        # Named conditions alone keep their selection.
        ([KAAny(:a), KAAny(:b)], "f(; b, a)", true),
        ([KAAny(:a), KAAny(:c)], "f(; b, a)", false),
        ([KAType(:Int, :b), KAAny(:a)], "f(; a, b::Int)", true)
    ]
    for (conditions, signature, expected) in cases
        for pc in (
            @PointcutExecutionFunction(:f, conditions),
            @PointcutExecutionFunction(:f, reverse(conditions)),
            parse_pointcut(repr(@PointcutExecutionFunction(:f, conditions)))
        )
            @test selections(pc, signature) == (Int(expected), Int(expected))
            hits = Ref(0)
            advice = @AdviceBefore(jp -> (hits[] += 1; :(() -> nothing)))
            public_weave(Expr(:block, Meta.parse(signature * " = 1")), [Aspect(pc, advice)])
            @test hits[] == Int(expected)
        end
    end
    # Anonymous-function selectors share the keyword conditions.
    for (pc, source) in (
        (@PointcutExecutionArrow([KAAny(:x), U]), "g = ((; y, x) -> x)"),
        (
            @PointcutExecutionAnonymousFunction([KAAny(:x), U]),
            "g = function (; y, x)
 x
end"
        )
    )
        st = Expr(:toplevel, Meta.parse(source))
        xml = W.selected_occurrences(W.structure_index(st), pc)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.selected_occurrences(W.structure_index(st; plan), pc)
        @test first.(walk) == first.(xml)
        @test length(xml) == 1
    end
    # Woven and native runs agree on value, type, advice order and exceptions.
    fixture = (
        init = :(events = Any[]),
        body = Expr(
            :block,
            :(f(; a, b::Int = 2) = (push!(events, (:body, a, b)); a + b)),
            :(f(; a = 1)),
            :(f(; a = 1.5, b = 3))
        ),
        observe = :(copy(events))
    )
    pc = @PCExecFunc(:f, [KAType(:Int, nothing; hasdefault = true), U])
    advice = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    native = run_fixture(fixture)
    woven = run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, advice)]))
    @test native.exception === woven.exception === nothing
    @test woven.value === native.value === 4.5
    @test native.observation == [(:body, 1, 2), (:body, 1.5, 3)]
    @test woven.observation == [:before, (:body, 1, 2), :before, (:body, 1.5, 3)]
    failing = (
        init = :(events = Any[]),
        body = Expr(
            :block,
            :(h(; a, b) = (push!(events, :body); error("h"))),
            :(h(; a = 1, b = 2))
        ),
        observe = :(copy(events))
    )
    pc = @PCExecFunc(:h, [KAAny(:b), U])
    native = run_fixture(failing)
    woven = run_fixture(failing; transform = ex -> public_weave(ex, [Aspect(pc, advice)]))
    @test native.exception_type === woven.exception_type === ErrorException
    @test native.observation == [:body]
    @test woven.observation == [:before, :body]
end

@testset "An explicit empty argument name differs from a missing name" begin
    W = AspectWeaver.Weaving
    @test W.execution_argument_predicates([AAny(Symbol(""))]) ==
          "[@argcount='1'][@arg1_kind='normal'][@arg1_variadic='false'][@arg1_default='false']" *
          "[@arg1_name=''][@arg1_hasname='true']"
    # Other names keep their XPath.
    @test !occursin("hasname", W.execution_argument_predicates([AAny(:x), KAAny(:y)]))
    @test !occursin("hasname", W.execution_argument_predicates([KAAny(:y), KAAny(nothing)]))
    function selections(pc, source)
        st = Expr(:toplevel, Meta.parse(source))
        xml = W.selected_occurrences(W.structure_index(st), pc)
        plan = W.WalkPlan()
        @test W.plan_pointcut!(plan, pc)
        walk = W.selected_occurrences(W.structure_index(st; plan), pc)
        @test first.(walk) == first.(xml)
        (length(xml), length(walk))
    end
    E = Symbol("")
    U = KAAny(nothing)
    cases = [
        ([AAny(E)], "f(::Int)", false),
        ([AType(:Int, E)], "f(::Int)", false),
        ([VAAny(E)], "f(::Int...)", false),
        ([AAny()], "f(::Int)", true),
        ([AType(:Int)], "f(::Int)", true),
        ([AAny(:x)], "f(::Int)", false),
        ([AAny(:x)], "f(x)", true),
        ([AAny(E)], "f(x)", false),
        ([AAny(E)], "f(var\"\")", true),
        ([AAny()], "f(var\"\")", true),
        ([AAny(:x)], "f(var\"\")", false),
        ([AAny(E), AAny()], "f(::Int, var\"\")", false),
        ([AAny(), AAny(E)], "f(::Int, var\"\")", true),
        # Keyword conditions, by position and by matching.
        ([KAAny(E)], "f(; ::Int)", false),
        ([KAAny(nothing)], "f(; ::Int)", true),
        ([KAAny(E; hasdefault = true)], "f(; var\"\" = 1)", true),
        ([KAAny(nothing; hasdefault = true)], "f(; var\"\" = 1)", true),
        ([KAAny(E), U], "f(; ::Int, a)", false),
        ([KAAny(E), U], "f(; var\"\", ::Int)", true),
        ([KAAny(E), U], "f(; var\"\", a)", true),
        ([KAAny(E), U], "f(; a, b)", false),
        ([U, U], "f(; ::Int, a)", true),
        ([AAny(E), U], "f(::Int; a)", false),
        ([AAny(), U], "f(::Int; a)", true),
        ([AAny(E), U], "f(var\"\"; a)", true)
    ]
    for (conditions, signature, expected) in cases
        for pc in (
            @PointcutExecutionFunction(:f, conditions),
            parse_pointcut(repr(@PointcutExecutionFunction(:f, conditions)))
        )
            @test selections(pc, signature * " = 1") == (Int(expected), Int(expected))
            hits = Ref(0)
            advice = @AdviceBefore(jp -> (hits[] += 1; :(() -> nothing)))
            public_weave(Expr(:block, Meta.parse(signature * " = 1")), [Aspect(pc, advice)])
            @test hits[] == Int(expected)
        end
    end
    # Anonymous-function selectors share the conditions.
    for (pc, source, expected) in (
        (@PointcutExecutionArrow([AAny(E)]), "g = ((::Int) -> 1)", 0),
        (@PointcutExecutionArrow([AAny()]), "g = ((::Int) -> 1)", 1),
        (
            @PointcutExecutionAnonymousFunction([AAny(E)]),
            "g = function (::Int)\n 1\nend",
            0
        )
    )
        @test selections(pc, source) == (expected, expected)
    end
    # Woven and native runs agree: only the declaration named `var""` gets the advice.
    fixture = (
        init = :(events = Any[]),
        body = Expr(
            :block,
            :(f(::Int) = (push!(events, :anonymous); 1)),
            Meta.parse("f(var\"\"::String) = (push!(events, :empty); 2)"),
            :(f(1) + f("s"))
        ),
        observe = :(copy(events))
    )
    pc = @PCExecFunc(:f, [AAny(E)])
    advice = @AdviceBefore(jp -> :(() -> push!(events, :before)))
    native = run_fixture(fixture)
    woven = run_fixture(fixture; transform = ex -> public_weave(ex, [Aspect(pc, advice)]))
    @test native.exception === woven.exception === nothing
    @test woven.value === native.value === 3
    @test native.observation == [:anonymous, :empty]
    @test woven.observation == [:anonymous, :before, :empty]
end

@testset "Signature specialization annotations are parsed and kept" begin
    cases = [
        ([AAny(:x)], "f(@nospecialize(x))", true),
        ([AAny(:x)], "f(@nospecialize x)", true),
        ([AAny(:y)], "f(@nospecialize(x))", false),
        ([AType(:Real, :z)], "f(@nospecialize(z::Real))", true),
        ([AType(:Int, :z)], "f(@nospecialize(z::Real))", false),
        ([VAAny(:ws)], "f(Base.@nospecialize(ws...))", true),
        ([AAny(:ws)], "f(Base.@nospecialize(ws...))", false),
        ([AAny(:x; hasdefault = true)], "f(@nospecialize(x = 1))", true),
        ([AAny(:x; hasdefault = true)], "f(@nospecialize(x) = 1)", true),
        ([AAny(:x)], "f(@nospecialize(x = 1))", false),
        ([KAAny(:k; hasdefault = true)], "f(; @nospecialize(k = 1))", true),
        ([KAAny(:k)], "f(; Core.@nospecialize(k))", true),
        ([AAny(:x)], "f(@specialize(x))", true),
        ([AType(:Int)], "f(@nospecialize(::Int))", true),
        ([AAny(:x), AAny(:y)], "f(@nospecialize(x), y)", true),
        # Other signature macros are not expanded, and a two-name form is not an
        # argument declaration Julia accepts.
        ([AAny(:x)], "f(@other(x))", false),
        ([AAny(:x)], "f(@nospecialize(x, y))", false)
    ]
    for (conditions, signature, expected) in cases
        pc = @PointcutExecutionFunction(:f, conditions)
        hits = Ref(0)
        advice = @AdviceBefore(jp -> (hits[] += 1; :(() -> nothing)))
        input = Expr(:block, Meta.parse(signature * " = 1"))
        public_weave(input, [Aspect(pc, advice)])
        @test (signature, conditions, hits[]) == (signature, conditions, Int(expected))
    end

    # The parsed declaration keeps the annotated syntax as its expression.
    declared = :(@nospecialize(z::Real))
    spec = only(AspectWeaver.Weaving.parse_arguments(Any[declared]))
    @test (spec.kind, spec.symbol, spec.type, spec.isvariadic, spec.hasdefault) ==
          (:normal, :z, :Real, false, false)
    @test spec.expression === declared
    # A call argument is a value expression, not a declaration.
    call = only(
        AspectWeaver.Weaving.parse_arguments(Any[:(@nospecialize(x))]; context = :call)
    )
    @test isnothing(call.symbol)

    index = AspectWeaver.Weaving.structure_index(
        Expr(:block, :(f(@nospecialize(x), @nospecialize(xs::Int...); k = 1) = 1))
    )
    E = AspectWeaver.Weaving.EzXML
    node = only(E.findall("//function[@name='f']", index.doc))
    @test (
        node["arg1_name"],
        node["arg2_name"],
        node["arg2_type"],
        node["arg2_variadic"]
    ) == ("x", "xs", "s:Int", "true")
end

@testset "Type keys retain integer literal types" begin
    W = AspectWeaver.Weaving
    narrow = Expr(:curly, :Val, Int8(1))
    wide = Expr(:curly, :Val, Int64(1))
    @test W.syntax_key(narrow) != W.syntax_key(wide)
    code = Expr(
        :toplevel,
        Expr(:(=), Expr(:call, :f, Expr(:(::), :x, narrow)), 1),
        Expr(:(=), Expr(:call, :f, Expr(:(::), :x, wide)), 2)
    )
    pc = PC(:execution_function; pattern = :f, args = [AType(narrow)])
    for detail in (:full, :generated, :summary)
        @test preview_weave(code, [Aspect(pc, @AdviceNothing())]; detail).summary.selected_count ==
              1
    end
end

@testset "Keyword count matching preserves named reservations and type demands" begin
    W = AspectWeaver.Weaving
    for names in ((nothing, :x), (Symbol(""), nothing), (:x, :x), (:x, :y)),
        flags in ((false, false), (true, false), (false, true)),
        types in ((nothing, nothing), (:Int, nothing), (:Int, :String))

        args = [ArgumentSpec(:kw, names[i], types[i], flags..., nothing) for i = 1:2]
        for declared_names in ((:x, :y), (Symbol(""), :x), (:x, :x)),
            declared_types in ((:Int, :Int), (:Int, :String), (nothing, :String))

            specs = [
                ArgumentSpec(:kw, declared_names[i], declared_types[i], flags..., nothing) for i = 1:2
            ]
            keys = W.signature_type_key.(specs)
            @test W.keywords_match(args, specs, keys) ==
                  all(W.keyword_matching(args, specs, keys).placed)
        end
    end
    args = [KAAny(nothing) for _ = 1:64]
    specs = [KAAny(Symbol(:key, i)) for i = 1:64]
    @test W.keywords_match(args, specs, W.signature_type_key.(specs))
    @test !W.keywords_match(args[2:end], specs, W.signature_type_key.(specs))
end

@testset "Empty argument names are readable bindings" begin
    for advice in (
        @AdviceBeforeWithArgs(
            :typed,
            jp -> :(info -> push!(events, (Tuple(info.args), Dict(pairs(info.kargs)))))
        ),
        @AdviceBeforeWithArgs(
            :mutable,
            jp -> :(info -> push!(events, (Tuple(info.args), Dict(pairs(info.kargs)))))
        )
    )
        for shadow in (:(var"" = 100), nothing), typed in (false, true)
            argument = typed ? :(var""::Int) : Symbol("")
            source = Expr(
                :block,
                shadow,
                Expr(:(=), Expr(:call, :target, argument), Symbol("")),
                :(target(7))
            )
            fixture = (init = :(events=Any[]), body = source, observe = :(events))
            original = run_fixture(fixture)
            woven = run_fixture(
                fixture;
                transform = ex -> public_weave(
                    ex,
                    [Aspect(PC(:execution_function; pattern = :target), advice)]
                )
            )
            @test original.value == woven.value == 7
            @test isnothing(woven.exception)
            @test woven.observation == [((7,), Dict())]
        end
        source = quote
            target(; var""::Int = 9) = var""
            (target(), target(; var"" = 12))
        end
        woven = run_fixture(
            (init = :(events=Any[]), body = source, observe = :(events));
            transform = ex -> public_weave(
                ex,
                [Aspect(PC(:execution_function; pattern = :target), advice)]
            )
        )
        @test isnothing(woven.exception)
        @test woven.value == (9, 12)
        @test woven.observation == [((), Dict(Symbol("")=>9)), ((), Dict(Symbol("")=>12))]
    end
    @test !AspectWeaver.Weaving.write_only_name(Symbol(""))
    @test AspectWeaver.Weaving.write_only_name(:_)
    @test AspectWeaver.Weaving.write_only_name(:___)
end

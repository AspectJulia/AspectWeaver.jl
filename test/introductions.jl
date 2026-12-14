@testset "Introduction API and copied syntax" begin
    calls = Any[]
    method = :(introduced(x::Widget) = identity(x.value))
    saved_method = deepcopy(method)
    intro = Introduction(
        @PointcutStruct(:Widget),
        target -> begin
            push!(calls, (target.name, target.typeexpr, target.modulepath))
            empty!(target.originalstruct.args) # The generator owns only copies.
            method
        end
    )
    input = quote
        struct Widget
            value::Int
        end
        after_struct = 7
        (introduced(Widget(4)), after_struct)
    end
    saved = deepcopy(input)
    for _ = 1:2
        output = weave(input; introductions = [intro])
        @test Core.eval(Module(gensym(:Introduced)), output) == (4, 7)
        @test input == saved
        @test method == saved_method
    end
    @test calls == [(:Widget, :Widget, ()), (:Widget, :Widget, ())]
    @test weave(input) == weave(input; introductions = Introduction[])
    @test_throws ArgumentError Introduction(@PointcutModule(:Widget), _ -> method)
    @test_throws ArgumentError weave(input; introductions = [method])
    scope = Module(gensym(:InvalidIntroduction))
    @test_throws ArgumentError setupasp(Aspect[]; scope, introductions = [method])
    @test !isdefined(scope, :asp_code_nr)

    selected = Any[]
    selector = Introduction(
        @PointcutStruct("Widget"),
        target -> (push!(selected, target.name); Expr[])
    )
    mutable_selector = Introduction(
        @PointcutStruct(:MutableWidget, true),
        target -> (push!(selected, target.name); Expr[])
    )
    weave(
        quote
            struct Widget end
            struct OtherWidget end
            mutable struct MutableWidget end
            struct Other end
        end;
        introductions = [selector, mutable_selector]
    )
    @test selected == [:Widget, :OtherWidget, :MutableWidget]
end

@testset "Introduction methods, type parameters and ordinary advice" begin
    # Without these parentheses `where` binds to the return type, leaving the
    # argument's T free. Keep both parse and native evaluation as causal proof.
    invalid_signature = :(payload(x::Box{T})::T where {T} = identity(x.value))
    @test Meta.isexpr(invalid_signature.args[1], :(::))
    @test Meta.isexpr(invalid_signature.args[1].args[2], :where)
    invalid_scope = Module(gensym(:InvalidReturnFixture))
    Core.eval(invalid_scope, :(struct Box{T}
        ;value::T;
    end))
    @test_throws UndefVarError Core.eval(invalid_scope, invalid_signature)
    intro = Introduction(
        @PointcutStruct(:Box),
        target -> begin
            @test target.typeexpr == :(Box{T})
            quote
                (payload(x::Box{T})::T) where {T} = identity(x.value)
                payloadtype(::Type{Box{T}}) where {T} = T
                Box() = Box(12)
                Box{T}() where {T} = Box{T}(zero(T))
                function withkeyword(x::Box; scale = 2)
                    x.value * scale
                end
                Base.length(x::Box) = 1
            end
        end
    )
    ex = quote
        events = Symbol[]
        struct Box{T}
            value::T
        end
        box = Box()
        (
            payload(box),
            payloadtype(Box{Int}),
            Box{Int}().value,
            withkeyword(box; scale = 3),
            length(box),
            events
        )
    end
    before(label) = @AdviceBefore(jp -> :(() -> push!(events, $(QuoteNode(label)))))
    aspects = [
        Aspect(@PointcutExecutionFunction(:payload), before(:execution)),
        Aspect(@PointcutCallFunction(:identity), before(:call))
    ]
    native = deepcopy(ex)
    struct_position = findfirst(statement -> Meta.isexpr(statement, :struct), native.args)
    declaration = native.args[struct_position]
    target = IntroductionTarget(:Box, :(Box{T}), (), deepcopy(declaration))
    methods = intro.generator(target)
    payload_method = first(
        filter(
            statement ->
                Meta.isexpr(statement, :(=)) && Meta.isexpr(statement.args[1], :where),
            methods.args
        )
    )
    @test Meta.isexpr(payload_method.args[1].args[1], :(::))
    insert!(native.args, struct_position + 1, methods)
    @test Core.eval(Module(gensym(:NativeParametricIntroduction)), native) ==
          (12, Int, 0, 36, 1, Symbol[])
    @test Core.eval(
        Module(gensym(:ParametricIntroduction)),
        weave(ex, aspects; introductions = [intro])
    ) == (12, Int, 0, 36, 1, [:execution, :call])
end

@testset "Introduction collision boundary" begin
    input = :(struct Box{T}
        ;value::T;
    end)
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    alpha = [
        make(:(getvalue(x::Box{T}) where {T <: Real} = x.value)),
        make(:(getvalue(y::Box{S}) where {S <: Real} = y.value))
    ]
    @test_throws ArgumentError weave(input; introductions = alpha)
    @test_throws ArgumentError weave(
        input;
        introductions = [make(quote
            getvalue(x::Box; a = 1) = x.value
            getvalue(y::Box; b = 2) = y.value
        end)]
    )
    @test_throws ArgumentError weave(
        input;
        introductions = [make(quote
            getvalue(x::Box)::Int = x.value
            getvalue(y::Box) = y.value
        end)]
    )
    @test_throws ArgumentError weave(
        input;
        introductions = [make(quote
            getvalue(x::Box, other) = x.value
            getvalue(y::Box, other::Any) = y.value
        end)]
    )
    # Scan source declarations after the struct, not just those already visited.
    source = quote
        struct Box{T}
            value::T
        end
        getvalue(y::Box{S}) where {S <: Real} = y.value
    end
    @test_throws ArgumentError weave(source; introductions = alpha[1:1])
    overloads = make(quote
        getvalue(x::Box) = x.value
        getvalue(x::Box, y::Int) = x.value + y
    end)
    @test weave(input; introductions = [overloads]) isa Expr
    # Unknown source signatures are deliberately outside finite syntax checking.
    unknown_source = quote
        struct Box{T}
            value::T
        end
        unrelated(x...) = x
    end
    @test weave(unknown_source; introductions = [overloads]) isa Expr
    for method in (
        :(getvalue(y = Box(1)) = y.value),
        :(getvalue(xs::Box...) = xs),
        :(getvalue(x::Vector{Box}) = x),
        :(unrelated(x::Int) = x),
        :(Other{T}(x::Box) where {T} = x),
        :(const forbidden = 1),
        :(struct Forbidden end)
    )
        @test_throws ArgumentError weave(input; introductions = [make(method)])
    end
    for method in (:(forbidden = 1), :(getvalue(x::Box, (y,)) = x.value))
        err = try
            weave(input; introductions = [make(method)])
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("registration 1", sprint(showerror, err))
        @test occursin("Box", sprint(showerror, err))
    end
end

@testset "Introduction defaults and varargs expand into collision keys" begin
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    box = :(struct Box
        ;value::Int;
    end)
    run(methods, calls) = Core.eval(
        Module(gensym(:DefaultIntroduction)),
        weave(Expr(:block, box, calls); introductions = [make(methods)])
    )
    @test run(
        :(shift(x::Box, y::Int = 1, zs::Int...) = x.value + y + sum(zs; init = 0)),
        :((shift(Box(1)), shift(Box(1), 2), shift(Box(1), 2, 3, 4)))
    ) == (2, 3, 10)
    @test run(
        :(Box(a::Int, b::Int, c::Int = 0) = Box(a + b + c)),
        :((Box(1, 2).value, Box(1, 2, 3).value))
    ) == (3, 6)
    @test run(
        :(count(x::Box, ys::Vararg{String}) = length(ys)),
        :(count(Box(1), "a", "b"))
    ) == 2
    collision(source, method) =
        try
            weave(Expr(:block, box, source); introductions = [make(method)])
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    rejected = (
        # A default creates the shorter arity, also after dropping an unused binder.
        (:(get(x::Box) = 0), :(get(x::Box, y::Int = 1) = y)),
        (:(get(x::Box) = 0), :(get(x::Box, y::T = 1) where {T} = y)),
        (:(get(x::Box, y::Int = 1) = y), :(get(x::Box) = 0)),
        # A vararg overlaps every fixed arity it accepts with the same syntax.
        (:(get(x::Box, y::Int) = y), :(get(x::Box, ys::Int...) = ys)),
        (:(get(x::Box) = 0), :(get(x::Box, ys...) = ys)),
        (:(get(x::Box, ys::String...) = ys), :(get(x::Box, ys::Int...) = ys)),
        (:(get(x::Box, ys::Vararg{Int}) = ys), :(get(x::Box, zs::Int...) = zs))
    )
    for (source, method) in rejected
        @test occursin(
            "collides with supported source signature",
            collision(source, method)
        )
    end
    accepted = (
        (:(get(x::Box, y::Int) = y), :(get(x::Box, ys::String...) = ys)),
        (:(get(x::Box, y::Int, z::Int) = y), :(get(x::Box, y::Int = 1) = y)),
        (:(get(x::Box, y::String) = y), :(get(x::Box, y::Int, zs::Int...) = zs))
    )
    for (source, method) in accepted
        @test isnothing(collision(source, method))
    end
    # Two introductions overlap in the same way.
    @test_throws ArgumentError weave(
        box;
        introductions = [make(:(get(x::Box, ys::Int...) = ys)), make(:(get(x::Box) = 0))]
    )
    # Constructors must not accept the automatic arity through a default or vararg.
    for method in
        (:(Box(x::Int, y::Int = 0) = Box(x + y)), :(Box(xs::Int...) = Box(sum(xs))))
        @test occursin("may overwrite automatic constructors", collision(nothing, method))
    end
    for method in (
        :(get(x::Box, y = 1, z) = y),
        :(get(x::Box, ys..., z) = ys),
        :(get(x::Box, ys::Int... = 1) = ys)
    )
        @test_throws ArgumentError weave(box; introductions = [make(method)])
    end
end

@testset "Introduction constructor safeguards" begin
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    automatic = :(struct Box{T}
        ;value::T;
    end)
    @test_throws ArgumentError weave(
        automatic;
        introductions = [make(:(Box(x::Int) = Box{Int}(x)))]
    )
    @test_throws ArgumentError weave(
        automatic;
        introductions = [make(:(Box{T}(x::Int) where {T} = Box{T}(convert(T, x))))]
    )
    @test_throws ArgumentError weave(
        :(struct Box end);
        introductions = [make(:(Box() = nothing))]
    )
    explicit = quote
        struct Box
            value::Int
            Box(x::Int) = new(x)
        end
    end
    output = weave(
        Expr(:block, explicit, :((Box().value, Box(5).value)));
        introductions = [make(:(Box() = Box(3)))]
    )
    @test Core.eval(Module(gensym(:ExplicitConstructor)), output) == (3, 5)
    unclassified = quote
        struct Box
            value::Int
            Box((x,)) = new(x)
        end
    end
    @test_throws ArgumentError weave(
        unclassified;
        introductions = [make(:(Box() = Box(2)))]
    )
    @test weave(unclassified; introductions = [make(:(getvalue(x::Box) = x.value))]) isa
          Expr
end

@testset "Introductions reject dynamic pointcut conditions" begin
    calls = Ref(0)
    generator = _ -> (calls[] += 1; IntroducedField(:(added = 1)))
    box = PC(:struct; pattern = :Box)
    other = PC(:struct; pattern = :Other)
    entry = @PointcutExecutionFunction(:f)
    message = "Introduction pointcuts are selected statically and must not contain dynamic conditions"
    for dynamic in (
        box & RuntimeIf(:never),
        box & RuntimeArgs(Int),
        box & CFlow(entry),
        box & CFlowBelow(entry),
        (box & RuntimeIf(:never)) | other,
        other | (box & CFlow(entry)),
        (box & RuntimeArgs(Int)) & other,
        @PointcutCallFunction(:g) & RuntimeIf(:never) & box
    )
        @test_throws ArgumentError(message) Introduction(dynamic, generator)
    end
    @test calls[] == 0

    # Static pointcuts keep introducing; the shared check keeps each context's message.
    output = weave(:(struct Box end); introductions = [Introduction(box, generator)])
    @test calls[] == 1
    @test fieldnames(
        Core.eval(Module(gensym(:StaticIntroduction)), Expr(:block, output, :Box))
    ) == (:added,)
    @test_throws ArgumentError(
        "Within scopes are lexical and must not contain dynamic conditions"
    ) Within(box & RuntimeIf(:never))
    for condition in (CFlow, CFlowBelow)
        @test_throws ArgumentError(
            "cflow entry pointcuts must not contain dynamic conditions"
        ) condition(entry & RuntimeIf(:never))
    end
end

@testset "Introduction module mapping and quoted boundaries" begin
    seen = Any[]
    intro = Introduction(@PointcutStruct(:Box), target -> begin
        push!(seen, target.modulepath)
        :(getvalue(x::Box) = x.value)
    end)
    ex = quote
        before = 1
        module Left
        struct Box
            value::Int
        end
        module Nested
        struct Box
            value::Int
        end
        value = getvalue(Box(3))
        end
        value = getvalue(Box(2))
        end
        between = 4
        module Right
        struct Box
            value::Int
        end
        value = getvalue(Box(5))
        end
        after = 6
        (before, Left.value, Left.Nested.value, between, Right.value, after)
    end
    output = weave(ex; introductions = [intro])
    @test seen == [(:Left,), (:Left, :Nested), (:Right,)]
    @test Core.eval(Module(gensym(:SeparateModules)), output) == (1, 2, 3, 4, 5, 6)
    empty!(seen)
    quoted = Expr(
        :toplevel,
        Expr(:quote, :(struct Box end)),
        Expr(:inert, :(struct Box end)),
        QuoteNode(:(struct Box end))
    )
    @test weave(quoted; introductions = [intro]) isa Expr
    @test isempty(seen)
    # Preserve the raw original module even though its body cannot call the new method.
    preserved = quote
        marker = 1
        module Original
        struct Box
            value::Int
        end
        module Nested
        struct Box
            value::Int
        end
        end
        end
        tail = 9
    end
    config = AspConfig(preserve_module = true, newname_prefix = :Woven)
    scope = Module(gensym(:PreservedIntroduction))
    Core.eval(scope, weave(preserved; config, introductions = [intro]))
    @test getfield(scope, :marker) == 1
    @test getfield(scope, :tail) == 9
    raw, woven = getfield(scope, :Original), getfield(scope, :WovenOriginal)
    @test !isdefined(raw, :getvalue)
    @test !isdefined(getfield(raw, :Nested), :getvalue)
    @test Core.eval(woven, :(getvalue(Box(7)))) == 7
    @test Core.eval(getfield(woven, :Nested), :(getvalue(Box(8)))) == 8
    @test !isdefined(woven, :WovenNested)
end

@testset "Introduction registration routes and module ownership" begin
    intro = Introduction(@PointcutStruct(:Box), _ -> :(getvalue(x::Box) = x.value))
    code = quote
        struct Box
            value::Int
        end
        getvalue(Box(8))
    end
    for route in (:asp_code, :asp_code_nr, :asp_src, :asp_src_nr, :asp, :asp_nr)
        scope = Module(gensym(:IntroductionRoute))
        setupasp(Aspect[]; scope, introductions = [intro])
        if route in (:asp_src, :asp_src_nr)
            result = mktempdir() do dir
                path = joinpath(dir, "introduction.jl")
                write(path, "struct Box; value::Int; end\ngetvalue(Box(8))\n")
                Base.invokelatest(Base.invokelatest(getfield, scope, route), path)
            end
        elseif route in (:asp, :asp_nr)
            result = Core.eval(
                scope,
                Expr(:macrocall, Symbol("@", route), LineNumberNode(1), deepcopy(code))
            )
        else
            result =
                Base.invokelatest(Base.invokelatest(getfield, scope, route), deepcopy(code))
        end
        @test route in (:asp_code_nr, :asp_src_nr, :asp_nr) ?
              Core.eval(scope, result) == 8 : result == 8
    end
    # Inspect roots and replacement through the live registration vector without
    # subprocesses, forced collections or GC stress.
    defining = Module(gensym(:IntroductionDefiner))
    generator = Core.eval(defining, :(make(target) = :(getvalue(x::Box) = 2)))
    owned = Introduction(@PointcutStruct(:Box), generator)
    @test defining in owned.module_roots
    entries = Introduction[owned]
    scope = Module(gensym(:LiveIntroductions))
    setupasp(Aspect[]; scope, introductions = entries)
    entries[1] = Introduction(@PointcutStruct(:Box), _ -> :(getvalue(x::Box) = 3))
    output = Base.invokelatest(Base.invokelatest(getfield, scope, :asp_code_nr), code)
    @test Core.eval(scope, output) == 3
end
@testset "Introduction constructor policies govern generated constructors" begin
    policy(declaration) =
        AspectWeaver.Weaving.introduction_struct_analysis(declaration, :Box).policy
    empty = policy(:(struct Box end))
    automatic = policy(:(struct Box
        ;first::Int;
        second;
    end))
    explicit = policy(:(struct Box
        ;value::Int;
        Box(x::Int) = new(x);
    end))
    hidden = policy(:(struct Box
        ;@hidden_fields;
    end))
    unknown = policy(:(struct Box
        ;value::Int;
        Box((x,)) = new(x);
    end))
    @test empty isa AspectWeaver.Weaving.AutomaticIntroductionConstructors
    @test empty.fields == 0
    @test automatic isa AspectWeaver.Weaving.AutomaticIntroductionConstructors
    @test automatic.fields == 2
    @test explicit isa AspectWeaver.Weaving.ExplicitIntroductionConstructors
    @test hidden isa AspectWeaver.Weaving.UnknownIntroductionConstructors
    @test unknown isa AspectWeaver.Weaving.UnknownIntroductionConstructors
    @test_throws ArgumentError AspectWeaver.Weaving.AutomaticIntroductionConstructors(-1)
    @test AspectWeaver.Weaving.validate_introduction_constructor(automatic, (), :Box) ===
          nothing
    @test AspectWeaver.Weaving.validate_introduction_constructor(
        explicit,
        ((:name, :Any),),
        :Box
    ) === nothing
    @test_throws ArgumentError AspectWeaver.Weaving.validate_introduction_constructor(
        empty,
        (),
        :Box
    )
    @test_throws ArgumentError AspectWeaver.Weaving.validate_introduction_constructor(
        automatic,
        ((:name, :Any), (:name, :Any)),
        :Box
    )
    @test_throws ArgumentError AspectWeaver.Weaving.validate_introduction_constructor(
        hidden,
        (),
        :Box
    )

    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    source = quote
        struct Box
            value::Int
            Box(x::Int) = new(x)
        end
        Box(x::Int, (y,)) = Box(x)
    end
    # Unknown outer constructors reject constructors, while ordinary methods stay legal.
    @test weave(source; introductions = [make(:(payload(x::Box) = x.value))]) isa Expr
    err = try
        weave(source; introductions = [make(:(Box() = Box(3)))])
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("cannot classify existing constructors for Box", sprint(showerror, err))
    @test occursin("registration 1", sprint(showerror, err))
    # Constructor safeguards retain precedence over a supported source collision.
    collision = quote
        struct Box
            value::Int
        end
        Box(x::Int) = nothing
    end
    err = try
        weave(collision; introductions = [make(:(Box(x::Int) = nothing))])
        nothing
    catch caught
        caught
    end
    @test err isa ArgumentError
    @test occursin("may overwrite automatic constructors", sprint(showerror, err))
end

@testset "Introductions reject structs nested in unsupported syntax" begin
    method = :(describe(x::Nested) = x.value)
    nested = [quote
        if true
            struct Nested
                value::Int
            end
        end
    end]
    for code in nested,
        pointcut in (@PointcutStruct(:Nested), PC(:struct; pattern = :Nested))

        err = try
            weave(code; introductions = [Introduction(pointcut, _ -> method)])
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("nested in unsupported syntax", err.msg)
        # Unmatched registrations keep weaving these sources.
        other = Introduction(@PointcutStruct(:Other), _ -> method)
        @test weave(code; introductions = [other]) isa Expr
    end
    # A struct wrapped by `@kwdef` is a supported target; methods go beside the macro.
    kwdef = quote
        Base.@kwdef struct Nested
            value::Int = 1
        end
        describe(Nested(value = 5))
    end
    for pointcut in (@PointcutStruct(:Nested), PC(:struct; pattern = :Nested))
        output = weave(kwdef; introductions = [Introduction(pointcut, _ -> method)])
        @test Core.eval(Module(gensym(:KwdefIntroduction)), output) == 5
    end
end

@testset "Introductions select documented structs and keep their docstrings" begin
    docstring(m, name) = join(
        (join(d.text) for d in values(Base.Docs.meta(m)[Base.Docs.Binding(m, name)].docs)),
        "\n"
    )
    plain = quote
        "Documented plain."
        struct Documented
            value::Int
        end
        (describe(Documented(5)), Documented(5).extra)
    end
    kwdef = quote
        "Documented kwdef."
        Base.@kwdef struct Documented
            value::Int = 1
        end
        (describe(Documented(value = 5)), Documented(value = 5).extra)
    end
    method = :(describe(x::Documented) = x.value)
    generator = target -> begin
        @test Meta.isexpr(target.originalstruct, :struct)
        [method, IntroducedField(:(extra::Int = value + 1))]
    end
    for (code, text) in ((plain, "Documented plain."), (kwdef, "Documented kwdef.")),
        pointcut in (@PointcutStruct(:Documented), PC(:struct; pattern = :Documented))

        saved = deepcopy(code)
        output = weave(code; introductions = [Introduction(pointcut, generator)])
        @test code == saved
        m = Module(gensym(:DocumentedIntroduction))
        @test Core.eval(m, output) == (5, 6)
        @test occursin(text, docstring(m, :Documented))
        @test fieldnames(Core.eval(m, :Documented)) == (:value, :extra)
    end
    # Unselected documented structs and weaving without introductions are unchanged.
    other = Introduction(@PointcutStruct(:Other), _ -> method)
    for code in (plain, kwdef)
        @test weave(code; introductions = [other]) == weave(code)
    end
end

@testset "Introductions keep attribute tags on rebuilt modules and structs" begin
    selected(code, pc, introductions) =
        preview_weave(code, [Aspect(pc, @AdviceNothing())]; introductions).summary.selected_count
    tagged_module = quote
        @attr tracked module M
        struct S
            x::Int
        end
        identity(1)
        end
    end
    unmatched = [Introduction(PC(:struct; pattern = :Missing), _ -> Expr[])]
    module_pc = PC(:module; pattern = :M) & Tagged(:tracked)
    inner_pc = @PointcutCallFunction(:identity) & Within(module_pc)
    for pc in (module_pc, inner_pc)
        @test selected(tagged_module, pc, Introduction[]) == 1
        @test selected(tagged_module, pc, unmatched) == 1
    end
    # Rewriting the selected struct inside the tagged module keeps both tags.
    field =
        [Introduction(PC(:struct; pattern = :S), _ -> [IntroducedField(:(extra::Int = 0))])]
    @test selected(tagged_module, inner_pc, field) == 1
    tagged_struct = quote
        @attr tracked struct T
            x::Int
        end
    end
    struct_pc = PC(:struct; pattern = :T) & Tagged(:tracked)
    @test selected(tagged_struct, struct_pc, Introduction[]) == 1
    for output in (
        [IntroducedField(:(extra::Int = 0))],
        [IntroducedSupertype(:Number)],
        [IntroducedSupertype(:Number), IntroducedField(:(extra::Int = 0))]
    )
        intro = [Introduction(PC(:struct; pattern = :T), _ -> output)]
        @test selected(tagged_struct, struct_pc, intro) == 1
    end
end

@testset "Introductions check inner constructors of kwdef structs" begin
    outcome(code, method) =
        try
            output = weave(
                code,
                Aspect[];
                introductions = [Introduction(PC(:struct; pattern = :S4), _ -> method)]
            )
            Core.eval(Module(gensym(:KwdefInner)), output)
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    for kwdef in (true, false)
        definition =
            kwdef ? :(Base.@kwdef struct S4
                x::Int = 1
                S4(x::Int) = new(x)
            end) : :(struct S4
                x::Int
                S4(x::Int) = new(x)
            end)
        same = outcome(Expr(:block, definition, :(S4(5))), :(S4(x::Int) = nothing))
        @test same isa String
        @test occursin("method collides with supported source signature", same)
        other = outcome(
            Expr(:block, definition, :((S4("ab").x, S4(5).x))),
            :(S4(s::String) = S4(length(s)))
        )
        @test other == (2, 5)
    end
end

@testset "Introductions protect keyword constructors of kwdef structs" begin
    outcome(code, output; pattern = :S9) =
        try
            result = weave(
                code,
                Aspect[];
                introductions = [Introduction(PC(:struct; pattern), _ -> output)]
            )
            Core.eval(Module(gensym(:KwdefKeyword)), result)
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    rejected(result) =
        result isa String && occursin("keyword constructor of Base.@kwdef struct", result)
    plain = :(struct S9
        x::Int
    end)
    kwdef = :(Base.@kwdef struct S9
        x::Int = 1
    end)
    inner = :(Base.@kwdef struct S9
        x::Int = 1
        S9(x::Int) = new(x)
    end)
    # Each method creates a constructor that takes no positional arguments, which
    # would overwrite the method that `S9(; x = 1)` defines for `S9()`.
    zero_arity = [
        :(S9() = S9(2)),
        :(S9(s::String = "ab") = S9(length(s))),
        :(S9(xs::Int...) = S9(sum(xs; init = 2))),
        :(S9(xs::T...) where {T} = S9(2))
    ]
    # Without `@kwdef`, `S9()` is a new arity.
    @test outcome(Expr(:block, plain, :(S9().x)), first(zero_arity)) == 2
    for method in zero_arity
        for definition in (kwdef, inner)
            result = outcome(Expr(:block, definition, :(S9().x)), method)
            @test rejected(result)
            @test occursin("Introduction registration 1", result)
        end
    end
    # Other arities and ordinary methods keep the keyword constructor working.
    for definition in (kwdef, inner)
        other = :(S9(s::String, n::Int) = S9(x = length(s) + n))
        @test outcome(Expr(:block, definition, :((S9().x, S9("abc", 1).x))), other) ==
              (1, 4)
        reader = :(read_x(s::S9) = s.x)
        @test outcome(Expr(:block, definition, :(read_x(S9(x = 4)))), reader) == 4
    end
    # The constructor named with its module is the same keyword constructor.
    nested = quote
        module KwdefModule
        Base.@kwdef struct S9
            x::Int = 1
        end
        end
    end
    @test rejected(outcome(nested, :(KwdefModule.S9() = KwdefModule.S9(2))))
    # A parametric struct also has `P{T}(; x) where {T <: Real}`; another bound
    # gives a different method, as in Julia.
    parametric = :(Base.@kwdef struct P9{T <: Real}
        x::T = 1
    end)
    for method in (
        :(P9() = P9(2)),
        :(P9{T}() where {T <: Real} = P9{T}(2)),
        :(P9{T}(xs::T...) where {T <: Real} = P9{T}(2))
    )
        @test rejected(outcome(Expr(:block, parametric, :(P9().x)), method; pattern = :P9))
    end
    @test outcome(
        Expr(:block, parametric, :((P9{Int}().x, P9{Float64}().x))),
        :(P9{T}() where {T <: Integer} = P9{T}(2));
        pattern = :P9
    ) == (2, 1.0)
    for definition in (kwdef, inner)
        reader = :(read_x(s::S9) = s.x)
        callable = :((s::S9)() = s.x)
        @test outcome(
            Expr(:block, definition, :((read_x(S9()), S9()()))),
            [reader, callable]
        ) == (1, 1)
        @test outcome(Expr(:block, definition, :(S9().x)), []) == 1
        @test rejected(outcome(definition, [reader, :(S9() = S9(2))]))
        @test rejected(outcome(definition, [callable, :(S9() = S9(2))]))
    end
    @test rejected(
        outcome(
            parametric,
            [:(read_x(s::P9) = s.x), :(P9{T}() where {T <: Real} = P9{T}(2))];
            pattern = :P9
        )
    )
    # A kwdef struct without fields has no keyword constructor until one is introduced.
    empty = :(Base.@kwdef struct S9 end)
    field = IntroducedField(:(n::Int = 3))
    @test outcome(Expr(:block, empty, :(S9().n)), [field]) == 3
    @test rejected(outcome(Expr(:block, empty, :(S9().n)), [field, :(S9() = S9(4))]))
    @test occursin(
        "may overwrite automatic constructors",
        outcome(Expr(:block, empty, :(S9())), :(S9() = S9()))
    )
end

@testset "Introductions parse tagged source methods" begin
    outcome(code, intro) =
        try
            output = weave(code, Aspect[]; introductions = [intro])
            Core.eval(Module(gensym(:TaggedMethod)), output)
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    selected(code, pc, intro) =
        preview_weave(code, [Aspect(pc, @AdviceNothing())]; introductions = [intro]).summary.selected_count
    tagged = PC(:execution_function; pattern = :read_tagged) & Tagged(:audited)
    for tag in (identity, d -> :(@attr audited $d), d -> :(@attr audited @attr traced $d))
        code = Expr(
            :block,
            :(struct TaggedBox end),
            tag(:(read_tagged(x::TaggedBox) = :source)),
            :(read_tagged(TaggedBox()))
        )
        introduce(method) = Introduction(PC(:struct; pattern = :TaggedBox), _ -> method)
        same = outcome(code, introduce(:(read_tagged(x::TaggedBox) = :introduced)))
        @test same isa String
        @test occursin("method collides with supported source signature", same)
        other = introduce(:(read_tagged(x::TaggedBox, y) = y))
        @test outcome(code, other) === :source
        @test selected(code, tagged, other) == (tag === identity ? 0 : 1)
    end
end

@testset "Introductions read tagged fields and tagged kwdef structs" begin
    introduce(output) = [Introduction(PC(:struct; pattern = :S8), _ -> output)]
    outcome(code, output) =
        try
            result = weave(code, Aspect[]; introductions = introduce(output))
            Core.eval(Module(gensym(:TaggedStruct)), result)
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    # Each output with a probe of its effect; the last one is rejected.
    cases = (
        ([IntroducedField(:(extra::Int = 3))], :((S8(4).x, S8(4).extra, S8(4, 5).extra))),
        (:(S8(a::String, b::String) = S8(length(a * b))), :(S8("ab", "c").x)),
        ([IntroducedSupertype(:Number)], :(S8(4) isa Number)),
        (:(S8(x::Int) = nothing), :(S8(4)))
    )
    # Preprocessing expands `@attr` around `@kwdef` together with the macro it
    # wraps, so a tagged macrocall is built with the tags already attached.
    source_tag(names, d) = foldr((name, d) -> :(@attr $name $d), names; init = d)
    attached(names, d) =
        foldl((d, name) -> AspectWeaver.Weaving.appendmeta(name, d), names; init = d)
    meta(ex) = AspectWeaver.Weaving.ex_meta(ex)
    function rebuilt_parts(definition, output)
        out = only(AspectWeaver.Weaving.introduce(Any[definition], introduce(output)))
        Meta.isexpr(out, :block) && (out = out.args[1])
        st = Meta.isexpr(out, :macrocall) ? AspectWeaver.Weaving.ex_args(out)[end] : out
        out, first(filter(s -> !(s isa LineNumberNode), st.args[3].args))
    end
    struct_of(kwdef, field) = kwdef ? :(Base.@kwdef struct S8
        $field
    end) : :(struct S8
        $field
    end)
    for kwdef in (false, true)
        field = kwdef ? :(x::Int = 1) : :(x::Int)
        plain = struct_of(kwdef, field)
        expected =
            [outcome(Expr(:block, plain, probe), output) for (output, probe) in cases]
        @test expected[1:3] == [(4, 3, 5), 3, true]
        @test expected[4] isa String
        for names in ((:marked,), (:marked, :traced))
            definitions = [struct_of(kwdef, source_tag(names, field))]
            kwdef && push!(definitions, attached(names, plain))
            for definition in definitions, ((output, probe), result) in zip(cases, expected)
                @test outcome(Expr(:block, definition, probe), output) == result
            end
            for (output, _) in cases[1:3]
                _, rebuilt = rebuilt_parts(struct_of(kwdef, attached(names, field)), output)
                @test meta(rebuilt) == collect(names)
                if kwdef
                    macrocall, _ = rebuilt_parts(attached(names, plain), output)
                    @test meta(macrocall) == collect(names)
                end
            end
        end
    end
end

@testset "Introduction collisions in groups with many methods" begin
    box = :(struct Box
        ;value::Int;
    end)
    fillers = [:(get(x::Box, ::Val{$i}) = $i) for i = 1:12]
    function collision(source, methods)
        intro = Introduction(@PointcutStruct(:Box), _ -> methods)
        try
            weave(Expr(:block, box, source...); introductions = [intro])
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    end
    pairs = (
        (:(get(x::Box) = 0), :(get(x::Box, y::Int = 1) = y)),
        (:(get(x::Box, y::Int = 1) = y), :(get(x::Box) = 0)),
        (:(get(x::Box, y::Int) = y), :(get(x::Box, ys::Int...) = ys)),
        (:(get(x::Box, ys::Int...) = ys), :(get(x::Box, y::Int, z::Int) = y)),
        (:(get(x::Box, ys::String...) = ys), :(get(x::Box, ys::Int...) = ys)),
        (:(get(x::Box, y::Int) = y), :(get(x::Box, ys::String...) = ys)),
        (:(get(x::Box, y::String) = y), :(get(x::Box, y::Int, zs::Int...) = zs)),
        (:(get(x::Box, ::Val{13}) = 0), :(get(x::Box, ::Val{13}) = 1)),
        (:(get(x::Box, ::Val{13}) = 0), :(get(x::Box, ::Val{14}) = 0))
    )
    # Many earlier methods of the same generic give the same verdicts and messages.
    for (source, method) in pairs
        few = collision([source], [method])
        @test collision([fillers; source], [method]) == few
        @test collision([source; fillers], [method]) == few
        @test collision([source], [fillers; method]) == few
        @test collision([], [fillers; source; method]) == (
            isnothing(few) ? nothing :
            replace(few, "supported source signature" => "an earlier introduction")
        )
    end
    @test occursin(
        "collides with supported source signature",
        collision(fillers, [:(get(x::Box, ::Val{12}) = 0)])
    )
    @test occursin(
        "collides with an earlier introduction",
        collision([], [fillers; :(get(x::Box, ys::Val{4}...) = ys)])
    )
end

@testset "Introduction varargs collide at the empty tail without their binders" begin
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    box = :(struct Box
        ;value::Int;
    end)
    collision(source, methods...) =
        try
            weave(Expr(:block, box, source); introductions = collect(map(make, methods)))
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    rejected = (
        # The empty tail creates the shorter method without the vararg's binder.
        (:(get(x::Box) = 0), :(get(x::Box, ys::T...) where {T} = ys)),
        (:(get(x::Box, ys::T...) where {T} = ys), :(get(x::Box) = 0)),
        (:(get(x::Box) = 0), :(get(x::Box, ys::Vararg{T}) where {T} = ys)),
        (:(get(x::Box) = 0), :(get(x::Box, ys::T...) where {S, T <: Vector{S}} = ys)),
        (:(get(x::Box, ys::T...) where {T} = ys), :(get(x::Box, zs::Int...) = zs)),
        (:(get(x::Box, zs::Int...) = zs), :(get(x::Box, ys::T...) where {T} = ys)),
        (:(get(x::Box, y::Int) = y), :(get(x::Box, y::Int = 1, zs::T...) where {T} = zs)),
        (:(get(x::Box, ys::Int...) = ys), :(get(x::Box, y::Int, zs::T...) where {T} = zs)),
        (:(get(x::Box, y::Int, zs::T...) where {T} = zs), :(get(x::Box, ys::Int...) = ys)),
        # The binders left by the empty tail are numbered again.
        (
            :(get(x::Box, y::S) where {S} = y),
            :(get(x::Box, y::S, zs::T...) where {T, S} = zs)
        ),
        (
            :(get(x::Box, y::S, zs::T...) where {T, S} = zs),
            :(get(x::Box, y::S) where {S} = y)
        )
    )
    for (source, method) in rejected
        @test occursin(
            "collides with supported source signature",
            collision(source, method)
        )
        @test occursin(
            "collides with an earlier introduction",
            collision(nothing, source, method)
        )
    end
    accepted = (
        # A binder in a required argument still distinguishes the empty tail.
        (:(get(x::Box, y::Int) = y), :(get(x::Box, y::T, zs::S...) where {T, S} = zs)),
        (
            :(get(x::Box, y::T) where {T <: Real} = y),
            :(get(x::Box, y::T, zs::S...) where {T, S} = zs)
        ),
        (:(get(x::Box, y::Int) = y), :(get(x::Box, y::T) where {T} = y)),
        # A longer arity keeps the vararg's binder.
        (:(get(x::Box, y::Int, z::Int) = y), :(get(x::Box, ys::T...) where {T} = ys)),
        (
            :(get(x::Box, y::Int) = y),
            :(get(x::Box, y::Int, z::String, zs::T...) where {T} = zs)
        )
    )
    for (source, method) in accepted
        @test isnothing(collision(source, method))
        @test isnothing(collision(nothing, source, method))
    end
    # Groups with many methods find the empty tail by its own key.
    fixed = [:(get(x::Box, ::Val{$i}) = $i) for i = 1:12]
    tails = [:(get(x::Box, ::Val{$i}, ys::T...) where {T} = ys) for i = 21:32]
    many(methods) =
        try
            weave(box; introductions = [make(methods)])
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    for (source, method) in rejected
        @test occursin(
            "collides with supported source signature",
            collision(Expr(:block, fixed..., tails..., source), method)
        )
        @test occursin(
            "collides with an earlier introduction",
            many([fixed; tails; source; method])
        )
    end
    for (source, method) in accepted
        @test isnothing(collision(Expr(:block, fixed..., tails..., source), method))
        @test isnothing(many([fixed; tails; source; method]))
    end
    @test occursin(
        "collides with an earlier introduction",
        many([fixed; :(get(x::Box, ::Val{5}, ys::T...) where {T} = ys)])
    )
    @test occursin(
        "collides with an earlier introduction",
        many([tails; :(get(x::Box, ::Val{25}) = 0)])
    )
    @test occursin(
        "collides with an earlier introduction",
        many([tails; :(get(x::Box, ::Val{25}, ys::Int...) = ys)])
    )
    @test isnothing(many([fixed; tails; :(get(x::Box, ::Val{13}) = 0)]))
    @test isnothing(many([tails; :(get(x::Box, ::Val{25}, y::Int) = y)]))
    # A constructor keeps the binders of its type arguments.
    parametric = :(struct Cell{T}
        value::Int
        Cell{T}(x::Int) where {T} = new(x)
    end)
    cell(method) =
        try
            weave(
                parametric;
                introductions = [Introduction(@PointcutStruct(:Cell), _ -> method)]
            )
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    @test occursin(
        "collides with supported source signature",
        cell(:(Cell{T}(x::Int, ys::S...) where {T, S} = Cell{T}(x)))
    )
    @test isnothing(cell(:(Cell{Int}(x::Int, ys::S...) where {S} = Cell{Int}(x))))
    # A source vararg constructor does not replace an original-arity constructor.
    fields = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(hits::Int = 0))])
    run(source) = Core.eval(
        Module(gensym(:EmptyTailConstructor)),
        weave(source; introductions = [fields])
    )
    @test run(
        quote
            struct Box
                value::Int
            end
            Box(x::Int, ys::T...) where {T} = Box(x + length(ys))
            (Box(2).value, Box(2).hits, Box(2, "a", "b").value, length(methods(Box)))
        end
    ) == (2, 0, 4, 5)
    @test run(quote
        struct Box
            value::Int
        end
        Box(x::Int) = Box(x, 7)
        (Box(2).value, Box(2).hits, length(methods(Box)))
    end) == (2, 7, 4)
end

@testset "Introductions check destructured and unreadable source signatures" begin
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    run(source, methods...) =
        try
            Core.eval(
                Module(gensym(:DestructuredSource)),
                weave(
                    Expr(:block, :(struct Box end), source...);
                    introductions = collect(map(make, methods))
                )
            )
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    native(source) = Core.eval(
        Module(gensym(:DestructuredNative)),
        Expr(:block, :(struct Box end), source...)
    )
    count = :((probe((1, 2), Box()), length(methods(probe))))
    typed = :(probe((a, b)::Tuple{Int, Int}, x::Box) = :source)
    # A destructured argument dispatches on its annotation, or on Any without one.
    for (source, method) in (
        (typed, :(probe(pair::Tuple{Int, Int}, x::Box) = :introduced)),
        (:(probe((a, b), x::Box) = :source), :(probe(pair, x::Box) = :introduced)),
        (
            :(probe((a, b)::Tuple{Int, Int}, x::Box) = :source),
            :(probe(::Tuple{Int, Int}, ::Box) = 0)
        ),
        (
            :(probe(x::Box, (a, b)::Tuple{Int, Int} = (1, 2)) = :source),
            :(probe(x::Box) = 0)
        ),
        (:(probe(x::Box, (a, b)...) = :source), :(probe(x::Box, y::Any) = 0)),
        (
            :(probe(x::Box, (; a)::NamedTuple{(:a,), Tuple{Int}}) = a),
            :(probe(x::Box, n::NamedTuple{(:a,), Tuple{Int}}) = 0)
        ),
        (
            :(probe((a, b)::Tuple{T, T}, x::Box) where {T} = :source),
            :(probe(p::Tuple{S, S}, x::Box) where {S} = 0)
        )
    )
        result = run([source], method)
        @test result isa String
        @test occursin("method collides with supported source signature", result)
    end
    @test native([typed, count]) == (:source, 1)
    # Other annotations and arities still pass, and both methods run.
    both = :((probe((1, 2), Box()), probe((1, 2, 3), Box()), length(methods(probe))))
    @test run([typed, both], :(probe(p::Tuple{Int, Int, Int}, x::Box) = :introduced)) ==
          (:source, :introduced, 2)
    @test run(
        [:(probe((a, b), x::Box) = :source), :((probe((1, 2), Box()), probe(1, Box())))],
        :(probe(p::Int, x::Box) = :introduced)
    ) == (:source, :introduced)
    # Destructuring stays unsupported in introduced methods.
    @test occursin("unsupported positional argument", run([], :(probe((a, b), x::Box) = 0)))
    # An introduction after the source in a streaming context is checked the same way.
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    AspectWeaver.Weaving.introduce(
        Any[:(struct Box end)],
        [make(:(probe(pair::Tuple{Int, Int}, x::Box) = :introduced))];
        collision_context = context
    )
    err = try
        AspectWeaver.Weaving.introduce(Any[typed], Introduction[]; collision_context = context)
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("source method collides with an earlier introduction", err.msg)
    # An unreadable source signature makes its function unknown, not collision-free.
    unreadable = :(probe(x::Box, ys::Vararg{Int, N}) where {N} = :source)
    result = run([unreadable], :(probe(x::Box, a::Int, b::Int) = :introduced))
    @test result isa String
    @test occursin("probe has a source method whose signature cannot be checked", result)
    @test occursin("registration 1", result)
    @test native([unreadable, :((probe(Box(), 1, 2), length(methods(probe))))]) ==
          (:source, 1)
    qualified = :(Base.show(io::IO, x::Box, ys::Vararg{Int, N}) where {N} = nothing)
    @test occursin(
        "Base.show has a source method",
        run([qualified], :(Base.show(io::IO, x::Box) = print(io, "Box")))
    )
    # Unrelated functions, other modules and callable objects are not affected.
    @test run([unreadable, :(other(Box()))], :(other(x::Box) = :other)) == :other
    @test run(
        [:(module Inner
        probe(x, ys::Vararg{Int, N}) where {N} = :source
        end), :(probe(Box()))],
        :(probe(x::Box) = :introduced)
    ) == :introduced
    @test run(
        [:((b::Box)(ys::Vararg{Int, N}) where {N} = :call), :((Box()(1, 2), probe(Box())))],
        :(probe(x::Box) = :introduced)
    ) == (:call, :introduced)
    err = try
        context = AspectWeaver.Weaving.IntroductionCollisionContext()
        AspectWeaver.Weaving.introduce(
            Any[:(struct Box end)],
            [make(:(probe(x::Box, a::Int, b::Int) = :introduced))];
            collision_context = context
        )
        AspectWeaver.Weaving.introduce(
            Any[unreadable],
            Introduction[];
            collision_context = context
        )
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin(
        "source method of probe cannot be checked against an earlier introduction",
        err.msg
    )
end

@testset "Introduction targets ignore where binders named like the target" begin
    run(struct_ex, method, call) =
        try
            Core.eval(
                Module(gensym(:WhereTarget)),
                weave(
                    Expr(:block, struct_ex, call);
                    introductions = [
                        Introduction(PC(:struct; pattern = :Box), _ -> method)
                    ]
                )
            )
        catch err
            # Other errors are returned so that each case fails on its own.
            err isa ArgumentError ? sprint(showerror, err) : err
        end
    plain = :(struct Box end)
    parametric = :(struct Box{T} end)
    annotate = "method must annotate a positional argument with selected type Box"
    # A binder named Box shadows the target, so these methods do not mention it.
    for method in (
        :(probe(x::Box) where {Box} = :introduced),
        :(probe(::Type{Box}) where {Box} = :introduced),
        :(probe(::Type{Box}) where {Type} = :introduced),
        :(probe(x::Box, y::Box) where {Box} = :introduced),
        :(probe(x::Box{T}) where {T, Box} = :introduced),
        :(probe(x::Box{Box}) where {Box} = :introduced),
        :(probe(x::Box) where {Box <: Integer} = :introduced),
        :(probe(x::Box = 1) where {Box} = :introduced),
        :(Box(x::Int) where {Box} = :introduced)
    )
        result = run(plain, method, :(probe(1)))
        @test result isa String && occursin(annotate, result)
    end
    result = run(parametric, :(Box{T}(x::Int) where {Box, T} = :introduced), :(Box))
    @test result isa String &&
          occursin("curly callee must construct the selected target", result)
    # The target itself, and binders with other names, still count.
    @test run(plain, :(probe(x::Box) = :introduced), :(probe(Box()))) == :introduced
    @test run(plain, :(probe(::Type{Box}) = :introduced), :(probe(Box))) == :introduced
    @test run(
        plain,
        :(probe(x::T, b::Box) where {T} = (:introduced, x)),
        :(probe(1, Box()))
    ) == (:introduced, 1)
    @test run(
        parametric,
        :(probe(x::Box{T}) where {T} = (:introduced, T)),
        :(probe(Box{Int}()))
    ) == (:introduced, Int)
    @test run(parametric, :(Box{T}(x::T) where {T} = (:introduced, x)), :(Box{Int}(2))) ==
          (:introduced, 2)
    # Collision checks keep their wording for methods that name the target.
    @test occursin(
        "method collides with supported source signature",
        run(
            Expr(:block, plain, :(probe(x::Box) = :source)),
            :(probe(y::Box) = :introduced),
            :(probe(Box()))
        )
    )
end

@testset "Introduction arguments keep omitted annotations and qualified Vararg names" begin
    box = :(struct Box end)
    run(source, method, call) =
        try
            Core.eval(
                Module(gensym(:ArgumentKinds)),
                weave(
                    Expr(:block, box, source, call);
                    introductions = [
                        Introduction(PC(:struct; pattern = :Box), _ -> method)
                    ]
                )
            )
        catch err
            # Other errors are returned so that each case fails on its own.
            err isa ArgumentError ? sprint(showerror, err) : err
        end
    native(source, method, call) =
        Core.eval(Module(gensym(:ArgumentKinds)), Expr(:block, box, source, method, call))
    collides(source, method) =
        let result = run(source, method, :(probe(Box())))
            result isa String && occursin("collides", result)
        end
    # An omitted annotation is `Core.Any` and cannot name a where binder `Any`.
    mixed = :(probe(x::Box, y, z::Any) where {Any <: Integer} = :mixed)
    diagonal = :(probe(x::Box, y::T, z::T) where {T <: Integer} = :introduced)
    for call in (:(probe(Box(), 1, 2)), :(probe(Box(), "a", 2)))
        call = :(($call, length(methods(probe))))
        @test run(mixed, diagonal, call) == native(mixed, diagonal, call)
    end
    # A qualified name ending in `Vararg` is an ordinary type name.
    vector = quote
        const Types = (Vararg = Vector,)
        probe(x::Box, y::Types.Vararg{Int}) = :vector
    end
    varargs = :(probe(x::Box, ys::Int...) = :introduced)
    for call in (:(probe(Box(), [1])), :(probe(Box(), 1, 2)), :(probe(Box())))
        call = :(($call, length(methods(probe))))
        @test run(vector, varargs, call) == native(vector, varargs, call)
    end
    # Omitted and unshadowed `Any` annotations still declare the same method, and
    # a shadowed `Any` is still compared as a where binder.
    @test collides(:(probe(x::Box, y) = :source), :(probe(x::Box, y::Any) = :introduced))
    @test collides(:(probe(x::Box, y::Any) = :source), :(probe(x::Box, y) = :introduced))
    @test collides(:(probe(x::Box, ys...) = :source), :(probe(x::Box, ys::Any...) = 1))
    @test collides(
        :(probe(x::Box, z::Any) where {Any <: Integer} = :source),
        :(probe(x::Box, z::T) where {T <: Integer} = :introduced)
    )
    @test collides(
        :(probe(x::Box, y, z::Any) where {Any <: Integer} = :source),
        :(probe(x::Box, a, b::T) where {T <: Integer} = :introduced)
    )
    # `Vararg` and its builtin qualified form still declare varargs.
    for annotation in (:(Vararg{Int}), :(Core.Vararg{Int}), :(Base.Vararg{Int}))
        source = :(probe(x::Box, ys::$annotation) = :source)
        @test collides(source, varargs)
        @test collides(
            :(probe(x::Box, ys::Int...) = :source),
            :(probe(x::Box, ys::$annotation) = 1)
        )
    end
    @test collides(:(probe(x::Box, ys::Core.Vararg) = :source), :(probe(x::Box, ys...) = 1))
end

@testset "Introduction generator failures are recorded once" begin
    function failure(generator)
        records = WeaveDiagnostic[]
        err = try
            weave(
                :(struct Empty30 end);
                introductions = [Introduction(@PointcutStruct(:Empty30), generator)],
                diagnostics = records
            )
            nothing
        catch caught
            Some(caught)
        end
        (; err, records)
    end
    # A thrown `nothing` is still an unrecorded failure.
    (; err, records) = failure(_ -> throw(nothing))
    @test err isa Some && something(err) === nothing
    issue = only(records)
    @test issue.kind == :internal_error
    @test issue.exception === nothing
    original = ErrorException("introduction failure")
    (; err, records) = failure(_ -> throw(original))
    @test something(err) === original
    @test only(records).kind == :internal_error
    @test only(records).exception === original
    # The ArgumentError naming the registration is recorded once as thrown.
    (; err, records) = failure(_ -> 1)
    @test something(err) isa ArgumentError
    @test occursin("Introduction registration 1", something(err).msg)
    @test only(records).kind == :internal_error
    @test only(records).exception === something(err)
end
@testset "Introduction where binders keep their supported forms" begin
    signature = AspectWeaver.Weaving.introduction_signature
    generic = (:generic, (:probe,))
    for (binder, bound) in (
        (:T, (:unbounded,)),
        (:(T <: Number), (:(<:), (:name, :Number))),
        (:(T >: Int), (:(>:), (:name, :Int)))
    )
        s = signature(Expr(:(=), Expr(:where, :(probe(x::T, y::Int = 1)), binder), 0))
        @test s.names == [:T]
        @test s.keys == Any[
            ((generic, (bound,)), ((:variable, 1),)),
            ((generic, (bound,)), ((:variable, 1), (:name, :Int)))
        ]
    end
    # Two-sided bounds stay outside the collision keys.
    for binder in (
        Expr(:comparison, :Int, :(<:), :T, :(<:), :Number),
        Expr(:comparison, :Number, :(>:), :T, :(>:), :Int)
    )
        err = try
            signature(Expr(:(=), Expr(:where, :(probe(x::T)), binder), 0))
        catch caught
            caught
        end
        @test err isa ArgumentError && occursin("unsupported where binder", err.msg)
    end
end
@testset "Introduction collisions explain the overlapping arity" begin
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    box = :(struct Box
        ;value::Int;
    end)
    collision(source, methods...) =
        try
            weave(Expr(:block, box, source); introductions = collect(map(make, methods)))
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    lines(message) = split(message, '\n')
    # The empty tail compares only the required arguments and drops the tail's binder.
    message = collision(:(get(x::Box) = 0), :(get(x::Box, ys::T...) where {T} = ys))
    @test occursin("method collides with supported source signature", first(lines(message)))
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 1",
        "existing declaration: get(x::Box)",
        "  compared argument types: (Box)",
        "new declaration: get(x::Box, ys::T...) where T",
        "  compared argument types: (Box)",
        "  not compared: empty vararg tail ys::T...",
        "  where variables not needed at this arity: T"
    ]
    # A longer fixed arity compares the vararg's element at each extra position.
    message = collision(:(get(x::Box, y::Int, z::Int) = y), :(get(x::Box, ys::Int...) = ys))
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 3",
        "existing declaration: get(x::Box, y::Int, z::Int)",
        "  compared argument types: (Box, Int, Int)",
        "new declaration: get(x::Box, ys::Int...)",
        "  compared argument types: (Box, Int, Int)"
    ]
    # A default that the shorter arity does not pass is not compared.
    message = collision(:(get(x::Box) = 0), :(get(x::Box, y::T = 1) where {T} = y))
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 1",
        "existing declaration: get(x::Box)",
        "  compared argument types: (Box)",
        "new declaration: get(x::Box, y::T = 1) where T",
        "  compared argument types: (Box)",
        "  not compared: default argument y::T = 1",
        "  where variables not needed at this arity: T"
    ]
    # Two varargs overlap at the longer prefix; keywords never take part.
    message = collision(
        :(get(x::Box, ys::String...; k = 1) = ys),
        :(get(x::Box, ys::Int...) = ys)
    )
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 1",
        "existing declaration: get(x::Box, ys::String...; k = 1)",
        "  compared argument types: (Box)",
        "  not compared: empty vararg tail ys::String...; keyword arguments",
        "new declaration: get(x::Box, ys::Int...)",
        "  compared argument types: (Box)",
        "  not compared: empty vararg tail ys::Int..."
    ]
    # An omitted annotation is compared as `Any`; earlier introductions read the same.
    message = collision(nothing, :(get(x::Box, y) = y), :(get(x::Box, ys...) = ys))
    @test occursin("method collides with an earlier introduction", first(lines(message)))
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 2",
        "existing declaration: get(x::Box, y)",
        "  compared argument types: (Box, Any)",
        "new declaration: get(x::Box, ys...)",
        "  compared argument types: (Box, Any)"
    ]
    # The keyword constructor of `@kwdef` takes no positional argument.
    kwdef = :(Base.@kwdef struct Box
        value::Int = 0
    end)
    message = try
        weave(kwdef; introductions = [make(:(Box(xs::Int...) = Box(sum(xs))))])
        nothing
    catch err
        err isa ArgumentError || rethrow()
        sprint(showerror, err)
    end
    @test occursin("may overwrite the keyword constructor", first(lines(message)))
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 0",
        "existing declaration: Box(; kwargs...)",
        "  compared argument types: ()",
        "  not compared: keyword arguments",
        "new declaration: Box(xs::Int...)",
        "  compared argument types: ()",
        "  not compared: empty vararg tail xs::Int..."
    ]
    # A later source method is the new declaration against an earlier introduction.
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    AspectWeaver.Weaving.introduce(
        Any[box],
        [make(:(get(x::Box, y::Int = 1) = y))];
        collision_context = context
    )
    message = try
        AspectWeaver.Weaving.introduce(
            Any[:(get(x::Box) = 0)],
            Introduction[];
            collision_context = context
        )
        nothing
    catch err
        err isa ArgumentError || rethrow()
        err.msg
    end
    @test occursin(
        "source method collides with an earlier introduction",
        first(lines(message))
    )
    @test lines(message)[2:end] == [
        "overlapping positional arguments: 1",
        "existing declaration: get(x::Box, y::Int = 1)",
        "  compared argument types: (Box)",
        "  not compared: default argument y::Int = 1",
        "new declaration: get(x::Box)",
        "  compared argument types: (Box)"
    ]
    # The overlap returns the arity that both keys create, or `nothing`.
    keys(ex) = AspectWeaver.Weaving.introduction_signature(ex).keys
    overlap(a, b) = AspectWeaver.Weaving.introduction_overlap(last(a), last(b))
    vararg = only(keys(:(get(x::Box, ys::Int...) = ys)))
    @test overlap(vararg, only(keys(:(get(x::Box, y::Int, z::Int) = y)))) == 3
    @test overlap(vararg, only(keys(:(get(x::Box) = 0)))) == 1
    @test overlap(vararg, vararg) == 1
    @test overlap(
        only(keys(:(get(x::Box, y::Int) = y))),
        only(keys(:(get(x::Box, y::Int) = 0)))
    ) == 2
    @test isnothing(overlap(vararg, only(keys(:(get(x::Box, y::String) = y)))))
    @test isnothing(
        overlap(only(keys(:(get(x::Box) = 0))), only(keys(:(get(x::Box, y::Int) = y))))
    )
end

@testset "Introduced constructors infer parameters from bounds as Julia does" begin
    # From Julia 1.12 a parameter that occurs only in a lower bound is not inferred,
    # so the original-arity constructor is not defined; 1.10 and 1.11 define it.
    declarations = [
        :(struct Lower{A <: Integer, B >: A}
            v::Vector{B}
        end),
        :(struct Chain{A, B >: A, C <: B}
            v::Vector{C}
        end),
        :(struct Upper{A, B <: AbstractVector{A}}
            v::B
        end)
    ]
    arities(scope, name) = sort!([m.nargs - 1 for m in methods(Core.eval(scope, name))])
    for declaration in declarations
        name = declaration.args[2].args[1]
        native = Module(gensym(:Native))
        Core.eval(native, deepcopy(declaration))
        woven = Module(gensym(:Woven))
        introductions =
            [Introduction(@PointcutStruct(name), _ -> [IntroducedField(:(w::Int = 0))])]
        Core.eval(woven, weave(Expr(:block, declaration), Aspect[]; introductions))
        expected = arities(native, name)
        # The introduced field adds one argument to each constructor Julia defines.
        @test arities(woven, name) == sort!(vcat(expected, expected .+ 1))
        # Julia 1.10 and 1.11 infer from lower bounds too and define every one.
        @test (name === :Upper || VERSION < v"1.12-") == (expected == [1])
    end
end

@testset "Introduction keys read an Any bound as unbounded" begin
    input = :(struct Box{T}
        ;value::T;
    end)
    make(method) = Introduction(@PointcutStruct(:Box), _ -> method)
    # `where {T <: Any}` declares the same method as `where {T}`.
    @test_throws ArgumentError weave(
        input;
        introductions = [
            make(:(getref(x::Box, y::Ref{T}) where {T} = x.value)),
            make(:(getref(x::Box, y::Ref{T}) where {T <: Any} = x.value))
        ]
    )
    @test weave(
        input;
        introductions = [
            make(:(getref(x::Box, y::Ref{T}) where {T} = x.value)),
            make(:(getref(x::Box, y::Ref{T}) where {T <: Real} = x.value))
        ]
    ) isa Expr
end

@testset "Introduced defaults rebind fields in outer and inner constructors alike" begin
    # As with `Base.@kwdef`, a default that assigns an original field name changes
    # the stored field, whichever constructor evaluates it.
    rebinding = [
        Introduction(@PointcutStruct(:Cell), _ -> [IntroducedField(:(w = (a = a * 2; a)))])
    ]
    for declaration in (:(struct Cell
        a::Int
    end), :(struct Cell
        a::Int
        Cell(x) = new(x)
    end))
        scope = Module(gensym(:Rebind))
        Core.eval(scope, weave(Expr(:block, declaration); introductions = rebinding))
        cell = Core.eval(scope, :(Cell(3)))
        @test (cell.a, cell.w) == (6, 6)
    end
end

@testset "Documented modules and doc macros receive introductions" begin
    method = Introduction(PC(:struct; pattern = :S), _ -> :(label(::S) = :introduced))
    documented = Meta.parse("\"module doc\" module Mo\nstruct S\n    a::Int\nend\nend")
    @test Meta.isexpr(documented, :macrocall)
    scope = Module(gensym(:DocModule))
    output = weave(Expr(:block, documented, :(Mo.label(Mo.S(1)))); introductions = [method])
    @test Core.eval(scope, output) == :introduced
    @test string(Core.eval(scope, :(@doc Mo))) |> contains("module doc")
    for form in (
        "@doc \"struct doc\" struct S; a::Int; end",
        "Base.@doc \"struct doc\" struct S; a::Int; end",
        "Core.@doc \"struct doc\" struct S; a::Int; end"
    )
        scope = Module(gensym(:DocStruct))
        output =
            weave(Expr(:block, Meta.parse(form), :(label(S(1)))); introductions = [method])
        @test Core.eval(scope, output) == :introduced
        @test string(Core.eval(scope, :(@doc S))) |> contains("struct doc")
    end
end

@testset "Source methods under generated, if and static if are collisions" begin
    intro = Introduction(PC(:struct; pattern = :Foo), _ -> :(f(x::Foo) = :introduced))
    for source in (
        :(@generated f(x::Foo) = :(:source)),
        :(
            if true
                f(x::Foo) = :source
            end
        ),
        :(
            if false
                nothing
            else
                f(x::Foo) = :source
            end
        ),
        :(@static if true
            f(x::Foo) = :source
        end)
    )
        input = Expr(:block, :(struct Foo end), source, :(f(Foo())))
        @test_throws ArgumentError weave(input; introductions = [intro])
    end
    # Another function in those positions does not block the introduction.
    other = Expr(:block, :(struct Foo end), :(
        if true
            g(x::Foo) = :other
        end
    ), :(f(Foo())))
    @test Core.eval(Module(gensym(:Branch)), weave(other; introductions = [intro])) ==
          :introduced
end

@testset "Fields are introduced beside atomic fields" begin
    field = Introduction(
        PC(:struct; pattern = :S, mutable = true),
        _ -> IntroducedField(:(extra::Int = 5))
    )
    input = Expr(:block, :(mutable struct S
        @atomic a::Int
    end), :(s = S(1)), :((s.a, s.extra, S(2, 3).extra)))
    output = weave(input; introductions = [field])
    @test Core.eval(Module(gensym(:Atomic)), output) == (1, 5, 3)
end

@testset "A kwdef default that declares a local keeps the body readable" begin
    input = Expr(:block, :(Base.@kwdef struct S9
        x::Int = 1
        y::Int = (local t = 3; t)
    end), :(S9("a", 2, 4)))
    intro = Introduction(
        PC(:struct; pattern = :S9),
        _ -> :(S9(s::String, n::Int, z::Int) = S9(; x = n, y = z))
    )
    output = weave(input; introductions = [intro])
    value = Core.eval(Module(gensym(:KwdefLocal)), output)
    @test (value.x, value.y) == (2, 4)
end


@testset "Each introduction generator owns separate type and struct syntax" begin
    W = AspectWeaver.Weaving
    source = quote
        module TargetCopies
        struct Box{T}
            value::T
        end
        end
        (
            TargetCopies.feature_1(TargetCopies.Box(7)),
            TargetCopies.feature_2(TargetCopies.Box(7)),
            TargetCopies.feature_3(TargetCopies.Box(7))
        )
    end
    saved = deepcopy(source)
    seen = IntroductionTarget[]
    introductions = [
        Introduction(
            PC(:struct; pattern = :Box),
            target -> begin
                @test target.name === :Box
                @test target.modulepath == (:TargetCopies,)
                @test target.typeexpr == :(Box{T})
                @test target.originalstruct.args[2] == :(Box{T})
                @test target.typeexpr !== target.originalstruct.args[2]
                push!(seen, target)
                target.typeexpr.args[1] = :Changed
                @test target.originalstruct.args[2] == :(Box{T})
                target.originalstruct.args[2].args[2] = :ChangedParameter
                @test target.typeexpr.args[2] === :T
                Expr(:(=), Expr(:call, Symbol(:feature_, i), :(x::Box)), :(x.value))
            end
        ) for i = 1:3
    ]
    for _ = 1:2
        output = weave(source; introductions)
        @test Core.eval(Module(gensym(:TargetCopiesTest)), output) == (7, 7, 7)
        @test source == saved
    end
    @test length(seen) == 6
    @test length(unique(objectid(t.typeexpr) for t in seen)) == 6
    @test length(unique(objectid(t.originalstruct) for t in seen)) == 6
end

@testset "Exact introduction names merge with generic and positional registrations" begin
    input = quote
        struct Item end
        mutable struct MutableItem end
        struct Other end
        module Nested
        abstract type Root end
        struct Item{T} <: Root
            value::T
        end
        end
    end
    selectors = [
        @PointcutStruct("Item"),
        @PointcutStruct(:Item),
        @PointcutStruct(nothing, true),
        @PointcutStruct(nothing),
        @PointcutStruct(:Item) & Within(PC(:module; pattern = :Nested)),
        @PointcutStruct(:Other),
        @PointcutStruct(:Missing),
        @PointcutStruct(:Item)
    ]
    observed = Any[]
    intros = [
        Introduction(
            pc,
            target -> (push!(observed, (i, target.name, target.modulepath)); Expr[])
        ) for (i, pc) in enumerate(selectors)
    ]
    weave(input; introductions = intros)
    @test observed == [
        (1, :Item, ()),
        (2, :Item, ()),
        (4, :Item, ()),
        (8, :Item, ()),
        (3, :MutableItem, ()),
        (4, :Other, ()),
        (6, :Other, ()),
        (1, :Item, (:Nested,)),
        (2, :Item, (:Nested,)),
        (4, :Item, (:Nested,)),
        (5, :Item, (:Nested,)),
        (8, :Item, (:Nested,))
    ]
    for order in ([1, 2], [2, 1])
        empty!(observed)
        error = try
            weave(:(
                if flag
                    ;struct Item end;
                end
            ); introductions = intros[order])
            nothing
        catch err
            err
        end
        @test error isa ArgumentError
        @test occursin("registration 1", sprint(showerror, error))
        @test isempty(observed)
    end
    names = [Symbol("Item", i) for i = 1:128]
    source =
        Expr(:toplevel, [Expr(:struct, false, name, Expr(:block)) for name in names]...)
    empty!(observed)
    exact = [
        Introduction(
            PC(:struct; pattern = name),
            target -> (push!(observed, target.name); Expr[])
        ) for name in reverse(names)
    ]
    weave(source; introductions = exact)
    @test observed == names
end

@testset "Top-level global methods participate in Introduction collisions" begin
    box = :(struct Box end)
    method = :(probe(x::Box) = :introduced)
    make(ex) = Introduction(PC(:struct; pattern = :Box), _ -> ex)
    attempt(f) =
        try
            f()
            nothing
        catch err
            err
        end
    for definition in (:(probe(x::Box) = :source), :(function probe(x::Box)
        ;:source;
    end))
        wrapped = Expr(:global, definition)
        for in_module in (false, true)
            input = Expr(:block, box, wrapped)
            source = in_module ? Expr(:module, true, :Inner, input) : input
            native = Module(gensym(:GlobalSource))
            Core.eval(native, source)
            call = in_module ? :(Inner.probe(Inner.Box())) : :(probe(Box()))
            @test Core.eval(native, call) === :source
            original = deepcopy(source)
            records = WeaveDiagnostic[]
            err = attempt(
                () -> weave(source; introductions = [make(method)], diagnostics = records)
            )
            @test err isa ArgumentError
            @test occursin("method collides with supported source signature", err.msg)
            @test source == original
            @test length(records) == 1
            bare_records = WeaveDiagnostic[]
            bare_input = Expr(:block, box, definition)
            bare_source = in_module ? Expr(:module, true, :Inner, bare_input) : bare_input
            attempt(
                () -> weave(
                    bare_source;
                    introductions = [make(method)],
                    diagnostics = bare_records
                )
            )
            @test only(records).kind == only(bare_records).kind
            @test only(records).message == only(bare_records).message
        end
        context = AspectWeaver.Weaving.IntroductionCollisionContext()
        AspectWeaver.Weaving.introduce(
            Any[box],
            [make(method)];
            collision_context = context
        )
        err = attempt(
            () -> AspectWeaver.Weaving.introduce(
                Any[wrapped],
                Introduction[];
                collision_context = context
            )
        )
        @test err isa ArgumentError
        @test occursin("source method collides with an earlier introduction", err.msg)
    end
    unknown = :(global probe(x::Box, ys::Vararg{Int, N}) where {N} = :source)
    source = Expr(:block, box, unknown)
    native = Module(gensym(:GlobalVararg))
    Core.eval(native, source)
    @test Core.eval(native, :(probe(Box(), 1, 2))) === :source
    err = attempt(() -> weave(source; introductions = [make(method)]))
    @test err isa ArgumentError
    @test occursin("probe has a source method whose signature cannot be checked", err.msg)
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    AspectWeaver.Weaving.introduce(Any[box], [make(method)]; collision_context = context)
    err = attempt(
        () -> AspectWeaver.Weaving.introduce(
            Any[unknown],
            Introduction[];
            collision_context = context
        )
    )
    @test err isa ArgumentError
    @test occursin(
        "source method of probe cannot be checked against an earlier introduction",
        err.msg
    )
    for declaration in (
        :(global probe),
        :(global count = 1),
        :(global probe, count),
        :(global value::Int = 1)
    )
        output = weave(
            Expr(:block, box, declaration, :(probe(Box())));
            introductions = [make(method)]
        )
        @test Core.eval(Module(gensym(:GlobalNames)), output) === :introduced
    end
    # The same spelling in a nested module is a different function and target type.
    source = quote
        struct Box end
        module Inner
        struct Other end
        global probe(x::Other, ys::Vararg{Int, N}) where {N} = :source
        end
        (probe(Box()), Inner.probe(Inner.Other(), 1, 2))
    end
    @test Core.eval(
        Module(gensym(:GlobalModules)),
        weave(source; introductions = [make(method)])
    ) == (:introduced, :source)
    conditional = Expr(:if, false, :(global probe(x::Box) = :source))
    @test Core.eval(
        Module(gensym(:GlobalInactive)),
        weave(
            Expr(:block, box, conditional, :(probe(Box())));
            introductions = [make(method)]
        )
    ) === :introduced
    conditional = Expr(:if, :flag, :(global probe(x::Box) = :source))
    @test attempt(
        () -> weave(Expr(:block, box, conditional); introductions = [make(method)])
    ) isa ArgumentError
    # Local scopes remain outside the documented static collision scan.
    local_source = :(
        let
            global probe(x::Box) = :source;
        end
    )
    @test weave(Expr(:block, box, local_source); introductions = [make(method)]) isa Expr
end

@testset "Attribute tags do not hide wrapped introduction targets" begin
    documented(ex) = Expr(
        :macrocall,
        GlobalRef(Core, Symbol("@doc")),
        LineNumberNode(1, :tagged_wrapper),
        "Documented.",
        ex
    )
    tagged(ex) = Expr(
        :macrocall,
        GlobalRef(AspectWeaver, Symbol("@attr")),
        LineNumberNode(1, :tagged_wrapper),
        :tracked,
        ex
    )
    plain = :(struct Box
        value::Int
    end)
    kwdef = :(Base.@kwdef struct Box
        value::Int = 1
    end)
    field = Introduction(PC(:struct; pattern = :Box), _ -> IntroducedField(:(extra = 0)))
    method = Introduction(PC(:struct; pattern = :Box), _ -> :(probe(::Box) = :introduced))
    for declaration in (plain, kwdef), wrap in (documented, tagged ∘ documented)
        @testset let wrapped = wrap(declaration)
            scope = Module(gensym(:TaggedWrapper))
            Core.eval(scope, weave(deepcopy(wrapped), Aspect[]; introductions = [field]))
            @test Core.eval(scope, :(fieldnames(Box))) == (:value, :extra)
            scope = Module(gensym(:TaggedWrapper))
            Core.eval(scope, weave(deepcopy(wrapped), Aspect[]; introductions = [method]))
            @test Base.invokelatest(Core.eval, scope, :(probe(Box(1)))) === :introduced
            selected = select_joinpoints(
                Expr(:block, tagged(wrapped), :(1 + 1)),
                PC(:struct; pattern = :Box)
            )
            @test length(selected.occurrences) == 1
        end
    end
    static(condition) = Expr(
        :macrocall,
        GlobalRef(Base, Symbol("@static")),
        LineNumberNode(1, :tagged_wrapper),
        Expr(:if, condition, Expr(:block, :(probe(::Box) = :source)))
    )
    box = :(struct Box end)
    for wrap in (identity, tagged)
        @test_throws ArgumentError weave(
            Expr(:toplevel, box, wrap(static(true)));
            introductions = [method]
        )
        scope = Module(gensym(:TaggedStatic))
        Core.eval(
            scope,
            weave(Expr(:toplevel, box, wrap(static(false))); introductions = [method])
        )
        @test Base.invokelatest(Core.eval, scope, :(probe(Box()))) === :introduced
    end
end

include(joinpath(@__DIR__, "..", "formal", "alloy", "replay.jl"))

@testset "Introduction collision witnesses from Alloy" begin
    @test AlloyReplay.replay() == 4
end

function type_introduction_eval(code, introductions)
    output = weave(code, Aspect[]; introductions)
    Core.eval(Module(gensym(:TypeIntroduction)), output)
end

function type_introduction_error(code, introductions)
    try
        weave(code, Aspect[]; introductions)
        nothing
    catch err
        err isa ArgumentError || rethrow()
        sprint(showerror, err)
    end
end

@testset "Introduced supertypes join existing abstract hierarchies" begin
    shape = Introduction(@PointcutStruct(:Circle), _ -> [IntroducedSupertype(:Shape)])
    @test type_introduction_eval(quote
        abstract type Shape end
        struct Circle
            r::Float64
        end
        area(s::Shape) = 1
        (Circle(1.0) isa Shape, area(Circle(2.0)))
    end, [shape]) == (true, 1)
    parametric = Introduction(
        @PointcutStruct(:Wrapper),
        _ -> [IntroducedSupertype(:(AbstractVector{Int}))]
    )
    @test type_introduction_eval(quote
        struct Wrapper{T}
            data::Vector{T}
        end
        Wrapper([1]) isa AbstractVector{Int}
    end, [parametric])
    # Supertype and methods from one generator; methods see the new hierarchy.
    both = Introduction(
        @PointcutStruct(:Square),
        target -> [IntroducedSupertype(:Shape), :(sides(::$(target.name)) = 4)]
    )
    @test type_introduction_eval(quote
        abstract type Shape end
        struct Square
            a::Int
        end
        (Square(1) isa Shape, sides(Square(1)))
    end, [both]) == (true, 4)
    # A struct that already has a supertype, or two supertype introductions, are rejected.
    message = type_introduction_error(quote
        abstract type Shape end
        struct Circle <: Shape
            r::Float64
        end
    end, [shape])
    @test occursin("already declares a supertype", message)
    message = type_introduction_error(quote
        struct Circle
            r::Float64
        end
    end, [shape, shape])
    @test occursin("supertype collides with registration 1", message)
    @test_throws ArgumentError IntroducedSupertype(:(f(x)))
    @test_throws ArgumentError IntroducedSupertype(:(Shape where T))
    # A literal is a type parameter, not a supertype.
    for literal in (1, true, QuoteNode(:a))
        @test_throws ArgumentError IntroducedSupertype(literal)
    end
    @test IntroducedSupertype(:(AbstractArray{Int, 1})).expr == :(AbstractArray{Int, 1})
end

@testset "Introduced fields extend kwdef structs with defaults" begin
    field = Introduction(@PointcutStruct(:Config), _ -> [IntroducedField(:(hits::Int = 0))])
    for macroname in (:(Base.var"@kwdef"), Symbol("@kwdef"))
        code = Expr(
            :block,
            Expr(:macrocall, macroname, LineNumberNode(1), :(struct Config
                name::String = "a"
            end)),
            :(c = Config(name = "b")),
            :((c.name, c.hits, Config("x", 3).hits))
        )
        @test type_introduction_eval(code, [field]) == ("b", 0, 3)
    end
    # Composite pointcuts select kwdef structs through the same positions.
    composite =
        Introduction(PC(:struct) & NamePrefix("Con"), _ -> [IntroducedField(:(extra = 1))])
    @test type_introduction_eval(quote
        Base.@kwdef struct Config
            name::String = "a"
        end
        Config().extra
    end, [composite]) == 1
    # The constructor collision check uses the field count after introduction.
    with_constructor(arity) = Introduction(
        @PointcutStruct(:Config),
        _ -> [
            IntroducedField(:(hits::Int = 0)),
            arity == 2 ? :(Config(a::String, b::Int) = Config(name = a)) :
            :(Config(a::Int) = Config(name = string(a)))
        ]
    )
    code = quote
        Base.@kwdef struct Config
            name::String = "a"
        end
    end
    @test occursin(
        "constructor arity 2",
        type_introduction_error(code, [with_constructor(2)])
    )
    @test isnothing(type_introduction_error(code, [with_constructor(1)]))
    # The original positional arity keeps working and fills the default.
    @test type_introduction_eval(Expr(:block, code, :(Config("x").hits)), [field]) == 0
    # Without original fields, the keyword constructor already covers `Config()`.
    @test type_introduction_eval(quote
        Base.@kwdef struct Config end
        (Config().hits, Config(4).hits)
    end, [field]) == (0, 4)
    for (source, expected) in (
        (
            quote
                Base.@kwdef struct Config
                    name::String = "a"
                    Config(name) = new(name)
                end
            end,
            "Base.@kwdef struct with inner constructors"
        ),
        (quote
            struct Config
                name::String
                Config((name,)) = new(name)
            end
        end, "unclassified constructors"),
        (quote
            Base.@kwdef struct Config
                hits::Int = 1
            end
        end, "field hits collides")
    )
        @test occursin(expected, type_introduction_error(source, [field]))
    end
    @test occursin("field hits collides", type_introduction_error(code, [field, field]))
    @test_throws ArgumentError IntroducedField(:(hits::Int))
    @test_throws ArgumentError IntroducedField(:(f(x) = 1))
end

@testset "Introduced fields extend plain structs" begin
    fields = Introduction(
        @PointcutStruct(:Point),
        _ -> [IntroducedField(:(hits::Int = 0)), IntroducedField(:(norm = abs(x) + hits))]
    )
    # The automatic constructors gain the fields; the original arity fills the
    # defaults in order, and the defaults may refer to fields.
    @test type_introduction_eval(
        quote
            struct Point
                x::Float64
                y::Int
            end
            # Dispatch to this method keeps working: the typed original-arity
            # constructor still ends the recursion.
            Point(x::Real, y::Real) = Point(float(x), round(Int, y))
            (
                Point(-1, 2.0).norm,
                Point(1.5, 2).hits,
                Point(1.0, 2, 3, 4.0).norm,
                fieldnames(Point),
                length(methods(Point))
            )
        end,
        [fields]
    ) == (1.0, 0, 4.0, (:x, :y, :hits, :norm), 5)
    @test type_introduction_eval(quote
        struct Point
            x
        end
        (Point(-2).norm, length(methods(Point)))
    end, [fields]) == (2, 3)
    # A parametric struct keeps `Point{T}(...)` and the inferring constructor.
    @test type_introduction_eval(
        quote
            struct Point{T <: Real} <: Number
                x::T
            end
            (Point(2).norm, Point{Float64}(3).x, Point(1, 2, 3).norm, Point(1) isa Number)
        end,
        [fields]
    ) == (2, 3.0, 3, true)
    @test type_introduction_eval(quote
        struct Point{T}
            x::Int
        end
        Point{Symbol}(-3).norm
    end, [fields]) == 3
    # A source method with the same key already replaced the automatic one.
    @test type_introduction_eval(quote
        struct Point
            x::Int
        end
        Point(x) = Point(round(Int, x))
        (Point(2.4).x, Point(2.4).hits)
    end, [fields]) == (2, 0)
    # An introduced method with the key of an original-arity constructor collides.
    clash = Introduction(
        @PointcutStruct(:Point),
        _ -> [IntroducedField(:(hits::Int = 0)), :(Point(x) = Point(x, 1))]
    )
    @test occursin(
        "collides with an earlier introduction",
        type_introduction_error(:(struct Point
            x::Int
        end), [clash])
    )
    typed = Introduction(
        @PointcutStruct(:Point),
        _ -> [IntroducedField(:(hits::Int = 0)), :(Point(x::Float64) = Point(1))]
    )
    @test type_introduction_eval(quote
        struct Point
            x::Int
        end
        (Point(2.0).x, Point(2).x)
    end, [typed]) == (1, 2)
end

@testset "Introduced fields extend structs with inner constructors" begin
    field = Introduction(
        @PointcutStruct(:Range),
        _ -> [IntroducedField(:(width::Int = hi - lo))]
    )
    @test type_introduction_eval(
        quote
            struct Range{T}
                lo::T
                hi::T
                function Range{T}(lo, hi) where {T}
                    @assert lo <= hi
                    hi < 0 ? new{T}(hi, lo) : new{T}(lo, hi)
                end
                Range(a::T, b::T) where {T} =
                    (b, a) == (0, 0) ? new{T}(0, 0) : Range{T}(a, b)
                Range(width::Int) = Range(0, width)
            end
            message = :(new(1))
            (Range(2, 5).width, Range{Int}(-5, -2).width, Range(3).width, message)
        end,
        [field]
    ) == (3, -3, 3, :(new(1)))
    # Original arguments are evaluated once, in order, before the defaults.
    log = Introduction(@PointcutStruct(:Pair2), _ -> [IntroducedField(:(sum = a + b))])
    @test type_introduction_eval(
        quote
            seen = Int[]
            struct Pair2
                a::Int
                b::Int
                Pair2(b, a) = new((push!(seen, a); a), (push!(seen, b); b))
            end
            (Pair2(1, 2).sum, seen)
        end,
        [log]
    ) == (3, [2, 1])
    for (body, expected) in (
        (:(Range(xs...) = new(xs...)), "splatted `new` call"),
        (:(Range(lo) = new(lo)), "`new` call with 1 arguments; the struct has 2 fields"),
        (:(Range(lo) = @custom new(lo, lo)), "macro @custom")
    )
        source = Expr(:struct, false, :Range, Expr(:block, :(lo::Int), :(hi::Int), body))
        @test occursin(expected, type_introduction_error(source, [field]))
    end
end

@testset "Original-arity constructors keep the inferred type parameters" begin
    cached = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(cached::T = 0))])
    @test type_introduction_eval(
        quote
            struct Box{T}
                value::T
            end
            b = Box(1.0)
            (typeof(b).parameters[1], b.cached, Box(2).cached, Box{Float32}(3).cached)
        end,
        [cached]
    ) === (Float64, 0.0, 0, 0.0f0)
    second = Introduction(@PointcutStruct(:Duo), _ -> [IntroducedField(:(extra::A = 0))])
    @test type_introduction_eval(quote
        struct Duo{A, B}
            a::A
            b::Vector{B}
        end
        d = Duo(1.5, ["x"])
        (Tuple(typeof(d).parameters), d.extra)
    end, [second]) === ((Float64, String), 0.0)
    constrained =
        Introduction(@PointcutStruct(:Num), _ -> [IntroducedField(:(scale::T = 1))])
    @test type_introduction_eval(
        quote
            struct Num{T <: Real}
                x::T
            end
            n = Num(2.5)
            failed = try
                Num("x")
            catch err
                typeof(err)
            end
            (typeof(n).parameters[1], n.scale, failed)
        end,
        [constrained]
    ) === (Float64, 1.0, MethodError)
end

@testset "Rewritten new calls keep the native evaluation order" begin
    native(code) = Core.eval(Module(gensym(:TypeIntroductionNative)), code)
    # The introduced default records when it runs; native code has no such field.
    extra(name) = Introduction(
        @PointcutStruct(name),
        _ -> [IntroducedField(:(extra::Int = (push!(seen, :extra); 0)))]
    )
    attempt = quote
        function attempt(f)
            empty!(seen)
            result = try
                v = f()
                (nameof(typeof(v)), Tuple(typeof(v).parameters), getfield(v, 1))
            catch err
                typeof(err)
            end
            (result, copy(seen))
        end
    end
    cases = (
        # The type expression reads state that an argument changes.
        :Cell => quote
            struct Cell{T}
                value::T
                Cell(kind) = new{kind[]}((push!(seen, :value); kind[] = Float64; 1))
            end
            attempt(() -> Cell(Ref{DataType}(Int)))
        end,
        # The type expression has its own side effect.
        :Cell => quote
            struct Cell{A, B}
                value::A
                Cell() = new{(push!(seen, :A); Int), (push!(seen, :B); String)}(
                    (push!(seen, :value); 1)
                )
            end
            attempt(() -> Cell())
        end,
        # A type parameter violates its constraint.
        :Cell => quote
            struct Cell{T <: Real}
                value::T
                Cell(kind) = new{(push!(seen, :type); kind)}((push!(seen, :value); 1))
            end
            attempt(() -> Cell(String))
        end,
        # An original field fails to convert, before later arguments run.
        :Cell => quote
            struct Cell
                a::Int
                b::Int
                Cell(a, b) = new((push!(seen, :a); a), (push!(seen, :b); b))
            end
            attempt(() -> Cell(1.5, 2))
        end,
        # Conversion of a non-curly `new` follows the constructed type.
        :Cell => quote
            struct Cell{T}
                a::T
                b::Int
                Cell{T}(a, b) where {T} =
                    new((push!(seen, :a); a), (push!(seen, :b); b))
            end
            attempt(() -> Cell{Float64}(1, 2.0))
        end
    )
    for (name, code) in cases
        source = Expr(:block, :(seen = Symbol[]), attempt, code)
        (result, order) = native(source)
        succeeded = result isa Tuple
        @test type_introduction_eval(source, [extra(name)]) ==
              (result, succeeded ? [order; :extra] : order)
    end
    # Defaults see the converted field values.
    kind = Introduction(@PointcutStruct(:Cell), _ -> [IntroducedField(:(kind = typeof(a)))])
    @test type_introduction_eval(quote
        struct Cell
            a::Int
            Cell(a) = new(a)
        end
        Cell(2.0).kind
    end, [kind]) == Int
end

@testset "Inner constructor macros must be Base macros" begin
    field = Introduction(
        @PointcutStruct(:Span),
        _ -> [IntroducedField(:(width::Int = hi - lo))]
    )
    @test type_introduction_eval(
        quote
            struct Span
                lo::Int
                hi::Int
                Span(lo, hi) = @inline new(lo, hi)
                Span(lo) = Base.@inline new(lo, lo)
                function Span()
                    @assert true
                    Base.@assert true
                    Base.@inbounds new(1, 4)
                end
            end
            (Span(1, 3).width, Span(2).width, Span().width)
        end,
        [field]
    ) == (2, 0, 3)
    message = type_introduction_error(quote
        module Helpers
        macro inline(ex)
            esc(ex)
        end
        end
        struct Span
            lo::Int
            hi::Int
            Span(lo) = Helpers.@inline new(lo, lo)
        end
    end, [field])
    @test message isa String && occursin("Helpers", message)
end

@testset "Original-arity constructors keep the type name visible" begin
    native(code) = Core.eval(Module(gensym(:TypeIntroductionNative)), code)
    extra = Introduction(@PointcutStruct(:S4), _ -> [IntroducedField(:(extra::Int = 0))])
    # A field named like the type shadows nothing in the generated constructors.
    for (code, fallback) in (
        (quote
            struct S4
                S4::Int
            end
            (S4(1).S4, S4(1.0).S4)
        end, nothing),
        (quote
            struct S4{T}
                S4::T
            end
            (S4(1).S4, S4{Float64}(1).S4)
        end, (1, 1.0))
    )
        native_result = try
            (; value = native(code))
        catch err
            (; error = err)
        end
        if haskey(native_result, :value)
            @test type_introduction_eval(code, [extra]) == native_result.value
        else
            # Some Julia versions (1.10) throw natively here: the field `S4`
            # shadows the type name inside the automatic outer constructor of
            # a parametric struct, so `S4(1)` raises a TypeError. The woven
            # constructors do not have that shadowing and return the values,
            # which is the intended product behavior, so the expected value is
            # fixed instead of compared with the native result.
            @test fallback !== nothing
            @test native_result.error isa TypeError
            @test type_introduction_eval(code, [extra]) === fallback
        end
    end
    @test type_introduction_eval(quote
        struct S4
            S4::Int
        end
        S4(2).extra
    end, [extra]) == 0
    # So does an introduced field named like the type.
    named = Introduction(@PointcutStruct(:S6), _ -> [IntroducedField(:(S6::Int = x + 1))])
    @test type_introduction_eval(quote
        struct S6
            x::Int
        end
        s = S6(1)
        (s.x, s.S6, S6(1, 5).S6)
    end, [named]) == (1, 2, 5)
    @test type_introduction_eval(quote
        struct S6
            x::Int
            S6(x) = new(x)
        end
        S6(3).S6
    end, [named]) == 4
    # Defaults still see the original and earlier introduced fields by name.
    chained = Introduction(
        @PointcutStruct(:S7),
        _ -> [IntroducedField(:(a::Int = S7 + x)), IntroducedField(:(b::Int = a * 2))]
    )
    @test type_introduction_eval(quote
        struct S7
            x::Int
            S7::Int
        end
        s = S7(1, 2)
        (s.a, s.b)
    end, [chained]) == (3, 6)
end

@testset "Introduced fields reject source constructors of the new arity" begin
    extra = Introduction(@PointcutStruct(:S5), _ -> [IntroducedField(:(extra::Int = 0))])
    for method in (
        :(S5(x::Int, y::Int) = S5(x + y)),
        :(S5(x, y) = S5(x + y)),
        :(S5(x::Int, y::Int, zs::Int...) = S5(x + y + sum(zs))),
        :(function S5(x::Int, y::Int, z::Int = 1)
            S5(x + y + z)
        end)
    )
        code = Expr(:block, :(struct S5
            x::Int
        end), method, :(S5(1).x))
        @test Core.eval(Module(gensym(:TypeIntroductionNative)), code) == 1
        message = type_introduction_error(code, [extra])
        @test !isnothing(message)
        @test occursin("Introduction registration 1", message)
        @test occursin("S5", message)
        @test occursin("source constructor", message)
    end
    # Two introduced fields make the arity 3; a two-argument constructor stays.
    two = Introduction(
        @PointcutStruct(:S5),
        _ -> [IntroducedField(:(a::Int = 0)), IntroducedField(:(b::Int = 0))]
    )
    @test type_introduction_eval(quote
        struct S5
            x::Int
        end
        S5(x::Int, y::Int) = S5(x + y)
        (S5(1, 2).x, S5(1).a)
    end, [two]) == (3, 0)
    # A parametric struct compares the where-bound automatic signature.
    param = Introduction(@PointcutStruct(:P5), _ -> [IntroducedField(:(extra::Int = 0))])
    message = type_introduction_error(quote
        struct P5{T}
            x::T
        end
        P5(x::T, y::Int) where {T} = P5(x)
    end, [param])
    @test occursin("source constructor", message)
    # Constructors of other types, or with other syntax, do not collide.
    @test type_introduction_eval(quote
        struct S5
            x::Int
        end
        S5(x::String, y::String) = S5(length(x))
        (S5("ab", "c").x, S5(1).extra)
    end, [extra]) == (2, 0)
end

@testset "Introduced defaults read globals named like their own or later fields" begin
    self = Introduction(@PointcutStruct(:S8), _ -> [IntroducedField(:(a::Int = a + 1))])
    later = Introduction(
        @PointcutStruct(:S8),
        _ -> [IntroducedField(:(a::Int = b + 1)), IntroducedField(:(b::Int = 0))]
    )
    earlier = Introduction(
        @PointcutStruct(:S8),
        _ -> [IntroducedField(:(b::Int = 0)), IntroducedField(:(a::Int = b + x))]
    )
    builtin = Introduction(
        @PointcutStruct(:S8),
        _ -> [
            IntroducedField(:(n::Int = length("abc"))),
            IntroducedField(:(length::Int = 0))
        ]
    )
    # Globals named like the fields exist in the evaluation module.
    for definition in (:(struct S8
        x::Int
    end), :(struct S8
        x::Int
        S8(x) = new(x)
    end))
        code(field) = quote
            a = 100
            b = 200
            $definition
            S8(1).$field
        end
        @test type_introduction_eval(code(:a), [self]) == 101
        @test type_introduction_eval(code(:a), [later]) == 201
        @test type_introduction_eval(code(:a), [earlier]) == 1
        @test type_introduction_eval(code(:n), [builtin]) == 3
    end
end

@testset "Introduced defaults bind in Base.@kwdef order" begin
    defaults = [
        :(n::Int = (push!(seen, :n); length("abc") + x)),
        :(length::Int = (push!(seen, :length); n + x)),
        :(m::Int = (push!(seen, :m); length + n + b)),
        :(b::Int = (push!(seen, :b); b + 1))
    ]
    native = Core.eval(
        Module(gensym(:TypeIntroductionNative)),
        quote
            seen = Symbol[]
            b = 10
            Base.@kwdef struct S10
                x::Int
                $(defaults...)
            end
            v = S10(x = 1)
            (Tuple(getfield(v, i) for i = 1:fieldcount(S10)), seen)
        end
    )
    @test native == ((1, 4, 5, 19, 11), [:n, :length, :m, :b])
    field = Introduction(@PointcutStruct(:S10), _ -> map(IntroducedField, defaults))
    for definition in (:(struct S10
        x::Int
    end), :(struct S10
        x::Int
        S10(x) = new(x)
    end), :(Base.@kwdef struct S10
        x::Int
    end))
        @test type_introduction_eval(
            quote
                seen = Symbol[]
                b = 10
                $definition
                v = S10(1)
                (Tuple(getfield(v, i) for i = 1:fieldcount(S10)), seen)
            end,
            [field]
        ) == native
    end
end

@testset "Original-arity constructors infer parameters through bounds" begin
    extra(name) =
        Introduction(PC(:struct; pattern = name), _ -> [IntroducedField(:(extra::Int = 0))])
    native(code) = Core.eval(Module(gensym(:NativeBounds)), code)
    outcome(f) =
        try
            f()
        catch err
            typeof(err)
        end
    for (name, definition, call) in (
        (:S5, :(struct S5{T, V <: AbstractVector{T}}
            x::V
        end), :(S5([1]))),
        (
            :S7,
            :(struct S7{T, E <: AbstractVector{T}, V <: AbstractVector{E}}
                x::V
            end),
            :(S7([[1]]))
        ),
        (:S8, :(struct S8{T, V <: AbstractVector}
            x::V
        end), :(S8([1]))),
        (:S9, :(struct S9{T, V <: AbstractVector{T}}
            x::T
        end), :(S9(1)))
    )
        # Types from different modules differ, so compare names and parameters.
        code = Expr(:block, definition, :(
            try
                t = typeof($call)
                (nameof(t), Tuple(t.parameters))
            catch err
                typeof(err)
            end
        ))
        expected = native(code)
        @test type_introduction_eval(code, [extra(name)]) == expected
        expected isa Tuple || continue
        @test outcome(
            () -> type_introduction_eval(
                Expr(:block, definition, :($call.extra)),
                [extra(name)]
            )
        ) === 0
    end
end

@testset "Introduced defaults keep interpolated objects" begin
    state = Ref(0)
    items = [1]
    field = IntroducedField(:(state = $state))
    saved = copy(field.expr.args)
    intro(name) = Introduction(
        PC(:struct; pattern = name),
        _ -> [field, IntroducedField(:(items::Vector{Int} = $items))]
    )
    for (definition, call) in (
        (:(struct S6
            x::Int
        end), :(S6(1))),
        (:(struct S6
            x::Int
            S6(x::Int) = new(x)
        end), :(S6(1))),
        (:(Base.@kwdef struct S6
            x::Int = 1
        end), :(S6(1))),
        (:(Base.@kwdef struct S6
            x::Int = 1
        end), :(S6()))
    )
        obj = type_introduction_eval(Expr(:block, definition, call), [intro(:S6)])
        @test obj.state === state
        @test obj.items === items
    end
    @test field.expr.args == saved
    @test field.expr.args[2] === state
    # A default written as syntax still builds a new object per construction.
    fresh =
        Introduction(PC(:struct; pattern = :S6), _ -> [IntroducedField(:(state = Ref(0)))])
    for definition in (:(struct S6
        x::Int
    end), :(struct S6
        x::Int
        S6(x::Int) = new(x)
    end), :(Base.@kwdef struct S6
        x::Int = 1
    end))
        a, b = type_introduction_eval(Expr(:block, definition, :((S6(1), S6(2)))), [fresh])
        @test a.state !== b.state
        @test a.state[] == b.state[] == 0
    end
end

@testset "Introductions parse tagged inner constructors and new calls" begin
    selected(code, pc, introductions) =
        preview_weave(code, [Aspect(pc, @AdviceNothing())]; introductions).summary.selected_count
    intro(output) = [Introduction(PC(:struct; pattern = :S7), _ -> output)]
    tags = (identity, d -> :(@attr audited $d), d -> :(@attr audited @attr traced $d))
    for tag in tags, tagged_new in (false, true)
        constructor = tagged_new ? :(S7(x) = $(tag(:(new(x))))) : tag(:(S7(x) = new(x)))
        definition = :(struct S7
            x::Int
            $constructor
        end)
        field = intro([IntroducedField(:(extra::Int = 0))])
        code = Expr(:block, definition, :((S7(4).x, S7(4).extra)))
        @test type_introduction_eval(code, field) == (4, 0)
        tagged =
            tagged_new ? PC(:call_function; pattern = :new) & Tagged(:audited) :
            PC(:execution_function; pattern = :S7) & Tagged(:audited)
        @test selected(code, tagged, field) == (tag === identity ? 0 : 1)
        other = intro(:(S7(a, b) = S7(a + b)))
        @test type_introduction_eval(Expr(:block, definition, :(S7(1, 2).x)), other) == 3
        same = type_introduction_error(definition, intro(:(S7(x) = nothing)))
        @test occursin("method collides with supported source signature", same)
    end
end

@testset "Introduced fields keep underscore fields write-only" begin
    field(expr) = [Introduction(PC(:struct; pattern = :S9), _ -> [IntroducedField(expr)])]
    @test type_introduction_eval(
        quote
            struct S9
                _::Int
            end
            (fieldnames(S9), getfield(S9(4), 1), S9(4).extra, S9(4, 5).extra)
        end,
        field(:(extra::Int = 2))
    ) == ((:_, :extra), 4, 2, 5)
    @test type_introduction_eval(
        quote
            struct S9{T}
                _::T
                y::Int
            end
            (getfield(S9(1.5, 2), 1), S9(1.5, 2).extra, S9{Int}(1, 2).extra)
        end,
        field(:(extra::Int = y + 1))
    ) == (1.5, 3, 3)
    @test type_introduction_eval(
        quote
            struct S9
                x::Int
            end
            (fieldnames(S9), S9(4).x, getfield(S9(4), 2), getfield(S9(4, 5), 2))
        end,
        field(:(_::Int = x + 1))
    ) == ((:x, :_), 4, 5, 5)
    @test type_introduction_eval(
        quote
            struct S9
                _::Int
                x::Int
                S9(x) = new(x, 2x)
            end
            (getfield(S9(3), 1), S9(3).x, getfield(S9(3), 3))
        end,
        field(:(_extra::Int = x + 1))
    ) == (3, 6, 7)
    @test type_introduction_eval(
        quote
            struct S9
                x::Int
                S9(x) = new(x)
            end
            (S9(3).x, getfield(S9(3), 2))
        end,
        field(:(_::Int = x + 1))
    ) == (3, 4)
    @test occursin(
        "field _ collides",
        type_introduction_error(:(struct S9
            _::Int
        end), field(:(_::Int = 0)))
    )
end

@testset "Introduced fields keep kwdef field defaults" begin
    for statement in (:(count::Int = 1), :(count = 1))
        definition = :(Base.@kwdef struct S10
            $statement
        end)
        field = [
            Introduction(
                PC(:struct; pattern = :S10),
                _ -> [IntroducedField(:(total::Int = count + 1))]
            )
        ]
        @test type_introduction_eval(
            Expr(:block, definition, :((S10().total, S10(count = 4).total, S10(5).total))),
            field
        ) == (2, 5, 6)
        @test occursin(
            "field count collides",
            type_introduction_error(
                definition,
                [
                    Introduction(
                        PC(:struct; pattern = :S10),
                        _ -> [IntroducedField(:(count = 0))]
                    )
                ]
            )
        )
    end
end

@testset "Original-arity constructors rename fields named like type parameters" begin
    native(code) = Core.eval(Module(gensym(:TypeIntroductionNative)), code)
    field(expr) = [Introduction(PC(:struct; pattern = :S11), _ -> [IntroducedField(expr)])]
    # The original fields and constructors behave as without the introduction.
    for code in (
        quote
            struct S11{T}
                T::T
            end
            failed = try
                S11{Int}("x")
            catch err
                typeof(err)
            end
            (S11{Int}(1).T, S11(1.5).T, S11{Float64}(1).T, failed)
        end,
        quote
            struct S11{T <: Real}
                T::T
            end
            failed = try
                S11("x")
            catch err
                typeof(err)
            end
            (S11(1).T, S11{Float64}(1).T, failed)
        end,
        quote
            struct S11{T, N}
                N::N
                T::T
                x::Int
            end
            s = S11(1, 2.5, 3)
            (s.N, s.T, s.x, typeof(s.T), S11{Float64, Int}(1, 2, 3.0).T)
        end,
        quote
            struct S11{T}
                T::Int
                y::T
            end
            (S11(1, 2.5).T, S11(1, 2.5).y, S11{Int}(1.0, 2).T)
        end,
        quote
            struct S11{T}
                T::T
                S11{T}(x) where {T} = new(x)
                S11(x::T) where {T} = new{T}(x + 1)
            end
            (S11(1).T, S11{Float64}(1).T)
        end
    )
        @test type_introduction_eval(code, field(:(extra::Int = 0))) == native(code)
    end
    # Like the keyword constructor of `Base.@kwdef`, defaults read the field values.
    @test native(quote
        Base.@kwdef struct S11
            T::Int
            extra = T
        end
        S11(T = 3).extra
    end) == 3
    @test type_introduction_eval(
        quote
            struct S11{T}
                T::T
            end
            (S11(1).extra, S11(1.5).extra, S11{Float64}(2).extra, S11(1, :e).extra)
        end,
        field(:(extra = T))
    ) == (1, 1.5, 2.0, :e)
    @test type_introduction_eval(
        quote
            struct S11{T <: Real, N}
                N::N
                T::T
            end
            (S11(1, 2.5).extra, S11{Int, Int}(1, 2.0).extra)
        end,
        field(:(extra = (N, T)))
    ) == ((1, 2.5), (1, 2))
    @test type_introduction_eval(
        quote
            struct S11{T}
                T::T
                S11{T}(x) where {T} = new(x)
                S11(x::T) where {T} = new{T}(x + 1)
            end
            (S11(1).extra, S11{Float64}(1).extra)
        end,
        field(:(extra = T))
    ) == (2, 1.0)
    # An introduced field named like a type parameter reads earlier fields.
    @test type_introduction_eval(
        quote
            struct S11{T}
                x::T
            end
            s = S11(2)
            (typeof(s.x), s.T, S11{Float64}(1).T, S11(1, 7).T)
        end,
        field(:(T::Int = x + 1))
    ) == (Int, 3, 2, 7)
end

@testset "Introduced fields skip field documentation strings" begin
    field = [
        Introduction(
            PC(:struct; pattern = :Box),
            _ -> [IntroducedField(:(tag::String = "ready"))]
        )
    ]
    probe = :((
        Box(7).value,
        Box(7).tag,
        Box(7, "set").tag,
        fieldnames(Box),
        length(methods(Box))
    ))
    hidden_probe = :((getfield(Box(7), 1), Box(7).tag, Box(7, "set").tag, fieldnames(Box)))
    inner_probe = :((Box(7).value, Box(7).tag, fieldnames(Box), length(methods(Box))))
    definition(kwdef, statements...) =
        let ex = Expr(:struct, false, :Box, Expr(:block, statements...))
            kwdef ? :(Base.@kwdef $ex) : ex
        end
    # Each body is compared with the same body without its documentation strings.
    for (kwdef, docs, statements, result) in (
        (false, Any["Stored value."], Any[:(value::Int)], probe),
        (false, Any["First.", "Second."], Any[:(value::Int)], probe),
        (false, Any[:("Stored $(1 + 1).")], Any[:(value::Int)], probe),
        (false, Any[:(doc"Stored value.")], Any[:(value::Int)], probe),
        (false, Any["Stored value."], Any[:(@attr audited value::Int)], probe),
        (false, Any["Write-only."], Any[:(_::Int)], hidden_probe),
        (
            false,
            Any["Stored value."],
            Any[:(value::Int), :(Box(value) = new(value + 1))],
            inner_probe
        ),
        (true, Any["Stored value."], Any[:(value::Int = 7)], probe)
    )
        code(body) = Expr(:block, :(macro doc_str(text)
            text
        end), definition(kwdef, body...), result)
        expected = type_introduction_eval(code(statements), field)
        @test type_introduction_eval(code([docs; statements]), field) == expected
    end
    @test type_introduction_eval(
        Expr(
            :block,
            definition(false, "Stored value.", :(value::Int)),
            :((Box(7).value, Box(7).tag))
        ),
        field
    ) == (7, "ready")
    # The woven struct keeps the field docs that `@doc` records for it.
    output = weave(
        definition(false, "Stored value.", :(value::Int)),
        Aspect[];
        introductions = field
    )
    found = Ref{Any}(nothing)
    walk(ex) =
        Meta.isexpr(ex, :struct) ? (found[] = ex) : ex isa Expr && foreach(walk, ex.args)
    walk(output)
    documented = Module(gensym(:TypeIntroduction))
    Core.eval(
        documented,
        Expr(
            :macrocall,
            GlobalRef(Core, Symbol("@doc")),
            LineNumberNode(1),
            "Box.",
            found[]
        )
    )
    binding = Base.Docs.Binding(documented, :Box)
    @test Base.Docs.meta(documented)[binding].docs[Union{}].data[:fields] ==
          Dict{Symbol, Any}(:value => "Stored value.")
    @test fieldnames(getfield(documented, :Box)) == (:value, :tag)
    # A macro may still hide fields or constructors, and `raw` is not a field doc.
    for hidden in (:(@custom_field), :(raw"Stored value."))
        source = definition(false, hidden, :(value::Int))
        @test occursin("unclassified constructors", type_introduction_error(source, field))
    end
end

@testset "Original-arity constructors follow evaluated Any field types" begin
    tag = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(tag::Int = 0))])
    # Julia defines the typed automatic constructor only when some field type
    # evaluates to something other than `Any`, whatever the syntax says.
    cases = [
        (:(struct Box
            value
        end), (1,)),
        (:(struct Box
            value::Any
        end), (1,)),
        (:(struct Box
            value::Core.Any
        end), (1,)),
        (:(struct Box
            value::Alias
        end), (1,)),
        (:(struct Box
            value::Int
        end), (1,)),
        (:(struct Box
            a::Alias
            b::Core.Any
        end), (1, 2.0)),
        (:(struct Box
            a::Int
            b::Core.Any
        end), (1, 2.0)),
        (:(Base.@kwdef struct Box
            value::Core.Any = 1
        end), (1,))
    ]
    for (definition, args) in cases
        probe = quote
            const Alias = Any
            $definition
            arity = $(length(args))
            # The signatures without `Type{Box}`, which differs between modules.
            original = [
                Base.tuple_type_tail(m.sig) for m in methods(Box) if m.nargs == arity + 1
            ]
            box = Box($(args...))
            result = (
                Set(original),
                length(original),
                [(getfield(box, i), typeof(getfield(box, i))) for i = 1:arity],
                Base.tuple_type_tail(which(Box, Tuple{map(typeof, ($(args...),))...}).sig),
                (
                    try
                        Box($(args...), 1, 2, 3)
                    catch err
                        typeof(err)
                    end
                )
            )
        end
        native = Core.eval(Module(gensym(:Native)), probe)
        woven =
            type_introduction_eval(Expr(:block, probe.args..., :((result, box.tag))), [tag])
        @test woven == (native, 0)
        # Evaluated one statement at a time, no method of `Box` replaces another.
        output = weave(Expr(:block, probe.args[1:4]...), Aspect[]; introductions = [tag])
        target = Module(gensym(:TypeIntroduction))
        seen = Set{Method}()
        replaced = Ref(false)
        function run!(ex)
            if Meta.isexpr(ex, (:block, :toplevel))
                foreach(run!, ex.args)
            else
                Core.eval(target, ex)
                isdefined(target, :Box) || return
                current = Set(
                    Base.invokelatest(methods, Base.invokelatest(getfield, target, :Box))
                )
                isempty(setdiff(seen, current)) || (replaced[] = true)
                union!(seen, current)
            end
        end
        run!(output)
        @test !replaced[]
    end
end

@testset "Precompiled original-arity constructors of Any fields are not overwritten" begin
    mktempdir() do dir
        package = joinpath(dir, "packages", "AnyArityProbe")
        mkpath(joinpath(package, "src"))
        write(
            joinpath(package, "src", "AnyArityProbe.jl"),
            """
            module AnyArityProbe
            using AspectWeaver
            tag(_) = [IntroducedField(:(tag::Int = 0))]
            intros = [
                Introduction(@PointcutStruct(:BoxCore), tag),
                Introduction(@PointcutStruct(:BoxAlias), tag),
                Introduction(@PointcutStruct(:BoxMixed), tag)
            ]
            setupasp(Aspect[]; scope=@__MODULE__, introductions=intros)
            include_weaved(@__MODULE__, "woven.jl")
            end
            """
        )
        write(
            joinpath(package, "src", "woven.jl"),
            """
            @useasp
            const Alias = Any
            struct BoxCore; value::Core.Any; end
            struct BoxAlias; value::Alias; end
            struct BoxMixed; a::Alias; b::Int; end
            const RESULT = (BoxCore(1).tag, BoxAlias(:a).value, BoxMixed(1, 2.0).b)
            """
        )
        depots = join([joinpath(dir, "depot"); DEPOT_PATH], Sys.iswindows() ? ';' : ':')
        loads = join(
            [joinpath(dir, "packages"), pkgdir(AspectWeaver), "@stdlib"],
            Sys.iswindows() ? ';' : ':'
        )
        command = addenv(
            `$(Base.julia_cmd()) --startup-file=no --compiled-modules=yes --warn-overwrite=yes -e "using AnyArityProbe; print(repr(AnyArityProbe.RESULT), \" \", Base.isprecompiled(Base.PkgId(\"AnyArityProbe\")))"`,
            "JULIA_DEPOT_PATH" => depots,
            "JULIA_LOAD_PATH" => loads,
            "JULIA_PROJECT" => nothing,
            "JULIA_PKG_OFFLINE" => "true"
        )
        result = run_child(command)
        log = result.stdout * result.stderr
        @test child_succeeded(result)
        @test result.stdout == "(0, :a, 2) true"
        @test !occursin("overwrit", log)
    end
end

@testset "Original-arity constructors evaluate field types as often as native" begin
    tag = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(tag = 0))])
    for field in (:(value::field_type()), :(value::field_type(Core.Any)))
        probe = quote
            const type_evaluations = Ref(0)
            field_type(type = Int) = (type_evaluations[] += 1; type)
            struct Box
                $field
            end
            (type_evaluations[], Box(1).value, length(methods(Box)))
        end
        native = Core.eval(Module(gensym(:Native)), probe)
        woven = type_introduction_eval(probe, [tag])
        # The introduced field adds one automatic constructor per native one.
        @test woven == (native[1], native[2], 2 * native[3])
    end
end

@testset "Introduction keys resolve where bounds in declaration order" begin
    prelude = quote
        const S = Int
        const V = Float64
        struct Box end
    end
    make(method) = Introduction(PC(:struct; pattern = :Box), _ -> method)
    woven(source, method, call) =
        try
            Core.eval(
                Module(gensym(:BoundOrder)),
                weave(Expr(:block, prelude, source, call); introductions = [make(method)])
            )
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    native(source, method, call) =
        Core.eval(Module(gensym(:BoundOrder)), Expr(:block, prelude, source, method, call))
    collision(source, methods...) =
        try
            weave(
                Expr(:block, prelude, source);
                introductions = collect(map(make, methods))
            )
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    collides(source, method) =
        occursin(
            "collides with supported source signature",
            something(collision(source, method), "")
        ) && occursin(
            "collides with an earlier introduction",
            something(collision(nothing, source, method), "")
        )
    # A bound sees only the binders declared before it, so `S` in `T <: S` is the
    # outer `S` and these are different methods.
    call = :((probe(Box(), 1, "a"), probe(Box(), 1.0, "a"), length(methods(probe))))
    for (source, method, call) in (
        (
            :(probe(::Box, x::T, y::S) where {T <: S, S} = :integer),
            :(probe(::Box, x::U, y::V) where {U <: V, V} = :float),
            call
        ),
        (
            :(probe(::Box, x::T, y::S) where {T <: S} where {S} = :source),
            :(probe(::Box, x::U, y::V) where {U <: V, V} = :introduced),
            call
        ),
        (
            :(probe(::Box, x::T, y::S) where {S, T <: S} = :source),
            :(probe(::Box, x::U, y::V) where {U <: V, V} = :introduced),
            call
        ),
        (
            :(
                probe(::Box, x::T, y::AbstractVector{S}) where {T <: AbstractVector{S}, S} =
                    1
            ),
            :(
                probe(::Box, x::U, y::AbstractVector{V}) where {U <: AbstractVector{V}, V} =
                    2
            ),
            :((probe(Box(), [1], [1.0]), probe(Box(), [1.0], [1]), length(methods(probe))))
        )
    )
        result = native(source, method, call)
        @test woven(source, method, call) === result
        @test isnothing(collision(nothing, source, method))
    end
    # A bound that names an earlier binder still declares the same method when
    # the binders are renamed, also across nested `where`.
    for source in (
        :(probe(::Box, x::T, y::S) where {S, T <: S} = :source),
        :(probe(::Box, x::T, y::S) where {T <: S} where {S} = :source)
    )
        @test collides(source, :(probe(::Box, x::U, y::V) where {V, U <: V} = 1))
        @test collides(source, :(probe(::Box, x::U, y::V) where {U <: V} where {V} = 1))
    end
    @test collides(
        :(probe(::Box, x::T, y::S) where {T <: S, S} = :source),
        :(probe(::Box, x::U, y::W) where {U <: S, W} = :introduced)
    )
    # Binders that only an outer name in a bound mentions are dropped like any
    # other unused binder: by a positional default and by a vararg's empty tail.
    shorter = :(probe(::Box, x::U) where {U <: S} = :introduced)
    @test collides(:(probe(::Box, x::T, y::S = 1) where {T <: S, S} = :source), shorter)
    @test collides(:(probe(::Box, x::T, ys::S...) where {T <: S, S} = :source), shorter)
    # A binder that an earlier bound names is still kept.
    @test !collides(:(probe(::Box, x::T, y::S = 1) where {S, T <: S} = :source), shorter)
    @test isnothing(
        collision(:(probe(::Box, x::T, ys::S...) where {S, T <: S} = :source), shorter)
    )
end

@testset "Introduction keys number independent where binders by first use" begin
    prelude = :(struct Box31{T} end)
    make(method) = Introduction(PC(:struct; pattern = :Box31), _ -> method)
    collision(source, methods...) =
        try
            weave(
                Expr(:block, prelude, source);
                introductions = collect(map(make, methods))
            )
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    collides(source, method) =
        occursin(
            "collides with supported source signature",
            something(collision(source, method), "")
        ) && occursin(
            "collides with an earlier introduction",
            something(collision(nothing, source, method), "")
        )
    # Whether Julia replaces the source method: the method count is unchanged.
    function overwrites(source, method, f)
        count(definitions...) = Core.eval(
            Module(gensym(:FirstUse)),
            Expr(:block, prelude, definitions..., :(length(methods($f))))
        )
        count(source) == count(source, method)
    end
    tagged = :tag31
    built = :(Box31{Int})
    for (source, method, f, same) in (
        # Only the declaration order differs.
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T, S} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}, z::T) where {S, T} = :source),
            :(tag31(x::Box31{A}, y::Vector{B}, z::A) where {A, B} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::Tuple{S, T}, zs::S...) where {S, T} = :source),
            :(tag31(x::Box31{T}, y::Tuple{S, T}, zs::S...) where {T, S} = :b),
            tagged,
            true
        ),
        (
            :(Box31{T}(x::S, y::T) where {S, T} = :source),
            :(Box31{A}(x::B, y::A) where {A, B} = :b),
            built,
            true
        ),
        # A different sharing of the binders declares another method.
        (
            :(tag31(x::Box31{T}, y::Vector{T}) where {T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T, S} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{T}) where {T} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}, z::S) where {S, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}, z::T) where {T, S} = :b),
            tagged,
            false
        ),
        (
            :(Box31{T}(x::S, y::S) where {S, T} = :source),
            :(Box31{T}(x::S, y::T) where {T, S} = :b),
            built,
            false
        ),
        # A bound that names no earlier binder is part of its binder's key, and
        # such binders are numbered by first use too.
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {T, S <: Integer} = :source),
            :(tag31(x::Box31{A}, y::Vector{B}) where {A, B <: Integer} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S <: Integer, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T, S <: Integer} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S <: Integer, T <: Real} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T <: Real, S <: Integer} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S >: Int, T} = :source),
            :(tag31(x::Box31{A}, y::Vector{B}) where {A, B >: Int} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {S <: AbstractVector{Int}, T} = :source),
            :(tag31(x::Box31{T}, y::S) where {T, S <: AbstractVector{Int}} = :b),
            tagged,
            true
        ),
        (
            :(
                tag31(x::Box31{T}, y::S = 1, z::U = 2) where {U <: Real, S <: Integer, T} =
                    :source
            ),
            :(
                tag31(x::Box31{T}, y::S = 1, z::U = 2) where {T, S <: Integer, U <: Real} =
                    :b
            ),
            tagged,
            true
        ),
        (
            :(Box31{T}(x::S) where {S <: Integer, T} = :source),
            :(Box31{T}(x::S) where {T, S <: Integer} = :b),
            built,
            true
        ),
        # `Real` in the bound of `T` is the outer name, not the later binder.
        (
            :(tag31(x::Box31{T}, y::Real) where {T <: Real, Real} = :source),
            :(tag31(x::Box31{U}, y::W) where {W, U <: Real} = :b),
            tagged,
            true
        ),
        # A different bound, or the bound on another binder, declares another method.
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S <: Integer, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T, S <: Real} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S <: Integer, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T <: Integer, S} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{T}) where {T <: Integer} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {S <: Integer, T <: Integer} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::Vector{S}) where {S <: Integer, T} = :source),
            :(tag31(x::Box31{T}, y::Vector{S}) where {T <: Real, S} = :b),
            tagged,
            false
        ),
        # A bound that names an earlier binder is part of the same order-free key:
        # the binders are numbered by first use, and `S <: T` is `T >: S`.
        (
            :(tag31(x::Box31{T}, y::S) where {T, S <: T} = :source),
            :(tag31(x::Box31{A}, y::B) where {A, B <: A} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S) where {S, T >: S} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {T, S >: T} = :source),
            :(tag31(x::Box31{A}, y::B) where {B, A <: B} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S, z::U) where {U, T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S, z::U) where {T, S <: T, U} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S, z::U) where {U <: Real, T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S, z::U) where {S, U <: Real, T >: S} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{A}, y::B, z::C) where {A, B <: A, C <: B} = :source),
            :(tag31(x::Box31{P}, y::Q, z::R) where {R, Q >: R, P >: Q} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{A}, y::B, z::C) where {A, B <: A, C <: B} = :source),
            :(tag31(x::Box31{A}, y::B, z::C) where {B, A >: B, C <: B} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S, z::U) where {U, T, S <: Vector{T}} = :source),
            :(tag31(x::Box31{T}, y::S, z::U) where {T, S <: Vector{T}, U} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S, z::U) where {U, S <: Integer, T >: S} = :source),
            :(tag31(x::Box31{T}, y::S, z::U) where {S <: Integer, T >: S, U} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::Box31{S}) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::Box31{S}) where {S, T >: S} = :b),
            tagged,
            true
        ),
        (
            :(tag31(b::Box31, x::Tuple{T, S}) where {T, S <: T} = :source),
            :(tag31(b::Box31, x::Tuple{T, S}) where {S, T >: S} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S = 1) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S = 1) where {S, T >: S} = :b),
            tagged,
            true
        ),
        (
            :(tag31(x::Box31{T}, y::S, zs::U...) where {U, T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S, zs::U...) where {S, T >: S, U} = :b),
            tagged,
            true
        ),
        (
            :(Box31{T}(x::S) where {T, S <: T} = :source),
            :(Box31{T}(x::S) where {S, T >: S} = :b),
            built,
            true
        ),
        # The direction, the bounds, the sharing or the first use still differ.
        (
            :(tag31(x::Box31{T}, y::S) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S) where {S, T <: S} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{S}, y::T) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S) where {S, T >: S} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {T <: Real, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S) where {S, T >: S} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {T <: Real, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S) where {T <: Integer, S <: T} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {T <: Real, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S) where {S <: Real, T >: S} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::S, z::S) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, y::S, z::T) where {T, S <: T} = :b),
            tagged,
            false
        ),
        (
            :(tag31(x::Box31{T}, y::S) where {T, S <: Vector{T}} = :source),
            :(tag31(x::Box31{T}, y::S) where {T, S <: T} = :b),
            tagged,
            false
        ),
        # `Real` in the bound of `S` is the outer name, not the later binder.
        (
            :(tag31(x::Box31{Real}, y::S) where {S <: Real, Real} = :source),
            :(tag31(x::Box31{Real}, y::S) where {Real, S <: Real} = :b),
            tagged,
            false
        ),
        # A binder that occurs twice can be diagonal, which the side of the bound
        # changes, so such binders keep the declaration-order key.
        (
            :(tag31(b::Box31, x::T, y::T, z::S) where {T, S <: T} = :source),
            :(tag31(b::Box31, x::T, y::T, z::S) where {S, T >: S} = :b),
            tagged,
            false
        )
    )
        @test overwrites(source, method, f) == same
        @test collides(source, method) == same
        same || @test isnothing(collision(nothing, source, method))
    end
    # Julia also replaces these, but a binder named by a bound that occurs twice
    # (a vararg counts twice) keeps the declaration-order key, which does not
    # detect them.
    for (source, method) in (
        (
            :(tag31(b::Box31, x::T, y::S, z::S) where {T, S <: T} = :source),
            :(tag31(b::Box31, x::T, y::S, z::S) where {S, T >: S} = :b)
        ),
        (
            :(tag31(x::Box31{T}, ys::S...) where {T, S <: T} = :source),
            :(tag31(x::Box31{T}, ys::S...) where {S, T >: S} = :b)
        )
    )
        @test overwrites(source, method, tagged)
        @test isnothing(collision(source, method))
        @test isnothing(collision(nothing, source, method))
    end
end

# Printed signatures with the generated module of each evaluation (`Main.var"##Native#12".`)
# written as `M.`; every other generated name, literal and number is kept.
type_unmodule(text) = replace(text, r"(?<![\w#\"])var\"##\w+#\d+\"\." => "M.")

@testset "Signature normalizer replaces only generated module qualifiers" begin
    for (label, a, b, same) in (
        (
            "module qualifier",
            "Tuple{Type{Main.var\"##Native#12\".Box}, T} where T",
            "Tuple{Type{Main.var\"##TypeIntroduction#34\".Box}, T} where T",
            true
        ),
        (
            "generated type parameter",
            "Tuple{Type{M.Box}, var\"##T#12\"} where var\"##T#12\"",
            "Tuple{Type{M.Box}, var\"##T#34\"} where var\"##T#34\"",
            false
        ),
        (
            "generated type name",
            "Tuple{Type{var\"##Box#12\"}, T} where T",
            "Tuple{Type{var\"##Box#34\"}, T} where T",
            false
        ),
        ("quoted Symbol", "Val{Symbol(\"##x#12\")}", "Val{Symbol(\"##x#34\")}", false),
        ("source name", "Val{var\"x#1\"}", "Val{var\"x#2\"}", false)
    )
        @testset "$label" begin
            @test (type_unmodule(a) == type_unmodule(b)) == same
        end
    end
end

@testset "Parametric original-arity constructors evaluate type expressions as often as native" begin
    tag = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(tag = 0))])
    unmodule(sigs) = map(s -> type_unmodule(repr(s)), sigs)
    for (head, fields, names, args) in (
        (:(Box{T}), [:(value::field_type(:value, T))], (:value,), (1,)),
        (:(Box{T}), [:(value::Vector{field_type(:value, T)})], (:value,), ([1],)),
        (:(Box{T <: bound(:T)}), [:(value::field_type(:value, T))], (:value,), (1,)),
        (
            :(Box{T <: bound(:T), S <: Vector{field_type(:S, T)}}),
            [:(a::field_type(:a, T)), :(b::field_type(:b, S))],
            (:a, :b),
            (1, [2])
        ),
        (:(Box{T}), [:(n::Int), :(value::field_type(:value, T))], (:n, :value), (1, 2.0))
    )
        probe = quote
            const type_evaluations = Any[]
            field_type(tag, type) = (push!(type_evaluations, (tag, type)); type)
            bound(tag) = (push!(type_evaluations, (tag, :bound)); Real)
            struct $head
                $(fields...)
            end
            evaluations = map(e -> (e[1], repr(e[2])), type_evaluations)
            box = Box($(args...))
            (
                evaluations,
                typeof(box).parameters,
                map(f -> getfield(box, f), $names),
                map(f -> typeof(getfield(box, f)), $names),
                [m.sig for m in methods(Box)],
                [m.sig for m in methods(Box{Int})]
            )
        end
        native = Core.eval(Module(gensym(:Native)), probe)
        woven = type_introduction_eval(probe, [tag])
        @test woven[1] == native[1]
        @test woven[2:4] == native[2:4]
        # The introduced field adds one automatic constructor per native one.
        # Julia writes the parameter of an inner constructor's signature in
        # the `Type`, which the woven method cannot, so only outer ones match.
        n, w = unmodule(native[5]), unmodule(woven[5])
        @test issubset(n, w) && length(w) == 2 * length(n)
        @test length(woven[6]) == 2 * length(native[6])
    end
end

@testset "Parametric original-arity constructors use the evaluated field types" begin
    tag = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(tag = 0))])
    # A type expression that gives a different type each time it is evaluated.
    probe = quote
        const type_evaluations = Ref(0)
        field_type(type) =
            (type_evaluations[] += 1; isone(type_evaluations[]) ? Vector{type} : type)
        struct Box{T}
            value::field_type(T)
        end
        (
            type_evaluations[],
            fieldtype(Box{Int}, 1),
            [Base.unwrap_unionall(m.sig).parameters[2:end] for m in methods(Box)]
        )
    end
    native = Core.eval(Module(gensym(:Native)), probe)
    woven = type_introduction_eval(probe, [tag])
    @test woven[1:2] == native[1:2]
    # Julia versions whose lowering evaluates the field type again for the
    # automatic outer constructor annotate it with the later type.
    original = only(only(filter(p -> length(p) == 1, woven[3])))
    @test original isa DataType && original.name === Array.body.body.name
    isdefined(Core, :_defaultctors) && @test repr(original) == repr(only(only(native[3])))
end

@testset "Parametric original-arity constructors write bounds that name earlier parameters" begin
    tag = Introduction(@PointcutStruct(:Chain), _ -> [IntroducedField(:(tag = 0))])
    source(params...) = Expr(
        :struct,
        false,
        Expr(:curly, :Chain, params...),
        Expr(:block, :(a::P2), :(b::P4), :(c::P3))
    )
    # The constructors with the original arity have the bounds of the automatic
    # constructors of the struct without the introduced field. Julia writes the
    # where variables of its automatic inner constructor inside `Type`.
    probe = quote
        $(source(:P1, :(P2 <: P1), :(P3 <: Real), :(P4 <: Vector{P1})))
        sigs(T) = sort([
            replace(string(m.sig), r"[\w.#\"]*\.Chain" => "Chain") for
            m in methods(T) if length(Base.unwrap_unionall(m.sig).parameters) == 4
        ])
        (
            sigs(Chain{Integer, Int, Real, Vector{Integer}}),
            sigs(Chain),
            Chain{Integer, Int, Real, Vector{Integer}}(1, Integer[2], 3),
            Chain(1, [2], 3)
        )
    end
    native = Core.eval(Module(gensym(:Native)), probe)
    woven = type_introduction_eval(probe, [tag])
    @test woven[1] == native[1]
    @test native[1] == [
        "Tuple{Type{Chain{P1, P2, P3, P4}} where {P1, P2<:P1, P3<:Real, P4<:Vector{P1}}, Any, Any, Any}"
    ]
    @test woven[2] == native[2] && length(native[2]) == 1
    for (w, n) in zip(woven[3:4], native[3:4])
        @test typeof(w).parameters == typeof(n).parameters
        @test (w.a, w.b, w.c, w.tag) == (n.a, n.b, n.c, 0)
    end
    # Omitted bounds and names of earlier parameters are written; other bounds
    # are read from the struct.
    lower = source(:P1, :(P2 <: P1), :(P3 >: P2), :(P4 <: Vector{P1}))
    text = string(weave(Expr(:toplevel, lower), Aspect[]; introductions = [tag]))
    @test occursin("where {P1, P2 <: P1, P3 >: P2, P4 <: Core.getfield(", text)
    # The emitted code of a long chain grows linearly with its length.
    chain(b) = Expr(
        :struct,
        false,
        Expr(
            :curly,
            :Chain,
            :P1,
            (Expr(:(<:), Symbol(:P, i), Symbol(:P, i - 1)) for i = 2:b)...
        ),
        Expr(:block, Expr(:(::), :a, Symbol(:P, b)))
    )
    size(b) =
        length(string(weave(Expr(:toplevel, chain(b)), Aspect[]; introductions = [tag])))
    @test size(32) < 4 * size(8)
end

@testset "Parametric original-arity constructors match native for lower bounds" begin
    # Julia cannot match a where variable that only has a lower bound as a static
    # parameter of `S{P...}(fields...)`; its automatic inner constructor
    # constructs the type it was called as.
    tag = Introduction(@PointcutStruct(:S), _ -> [IntroducedField(:(tag = 0))])
    outcome(f, n) =
        try
            r = Base.invokelatest(f)
            (Tuple(typeof(r).parameters), ntuple(i -> getfield(r, i), n))
        catch err
            typeof(err)
        end
    for (params, fields, applied, calls) in (
        # Only a lower bound, naming an earlier parameter.
        (
            (:P1, :(P2 <: P1), :(P3 >: P2)),
            (:(a::P2), :(c::P3)),
            (Integer, Int, Real),
            ((1, 3), (1, 3.0))
        ),
        # Only a lower bound that is a type, first in the where clause.
        ((:(A >: Int), :(B <: A)), (:(a::A), :(b::B)), (Integer, Int), ((1, 2), (1.0, 2))),
        # Upper and lower bounds in one struct.
        (
            (:(A <: Real), :(B >: A), :(C <: Integer)),
            (:(a::A), :(b::B), :(c::C)),
            (Int, Real, Int),
            ((1, 2.5, 3), (1, 2, 3.5))
        ),
        # A chain of lower bounds.
        (
            (:P1, :(P2 >: P1), :(P3 >: P2)),
            (:(a::P1), :(b::P2), :(c::P3)),
            (Int, Integer, Real),
            ((1, 2, 3), (1, 2, 2.5))
        ),
        # A lower-bounded parameter in the middle that bounds a later one.
        (
            (:A, :(B >: A), :(C <: B)),
            (:(a::A), :(b::B), :(c::C)),
            (Int, Real, Float64),
            ((1, 2, 3.0), (1, 2, 3))
        )
    )
        source = Expr(:struct, false, Expr(:curly, :S, params...), Expr(:block, fields...))
        probe = quote
            $source
            S
        end
        native = Core.eval(Module(gensym(:Native)), probe)
        woven = type_introduction_eval(probe, [tag])
        for args in calls
            n = length(fields)
            @test outcome(() -> woven{applied...}(args...), n) ==
                  outcome(() -> native{applied...}(args...), n)
            @test outcome(() -> woven(args...), n) == outcome(() -> native(args...), n)
        end
        @test Base.invokelatest(woven{applied...}, calls[1]...).tag == 0
    end
end

@testset "Parametric original-arity constructors give defaults the type parameters" begin
    # The where variables of the constructor `S{P...}(fields...)` are written in
    # `Type`, like Julia's automatic inner constructor, and its defaults still see
    # the parameters of the type it constructs.
    kind = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(kind = (T, N)))])
    @test type_introduction_eval(
        quote
            struct Box{T <: Real, N}
                x::T
                n::NTuple{N, Int}
            end
            (Box{Float64, 2}(1, (1, 2)).kind, Box(1, (3,)).kind, Box{Int, 0}(2, ()).kind)
        end,
        [kind]
    ) === ((Float64, 2), (Int, 1), (Int, 0))
    # A field named like a parameter is the field value, and a later default sees it.
    named = Introduction(
        @PointcutStruct(:Box),
        _ -> [IntroducedField(:(first = T)), IntroducedField(:(second = (first, N)))]
    )
    @test type_introduction_eval(quote
        struct Box{T, N}
            T::T
        end
        b = Box{Int, 3}(5)
        (b.first, b.second)
    end, [named]) === (5, (5, 3))
    # Defining the woven constructors of a long chain takes about as long as the
    # struct without the field; the inner constructor no longer has the where
    # variables outside `Type`.
    tag = Introduction(@PointcutStruct(:Chain), _ -> [IntroducedField(:(tag = 0))])
    chain = Any[:P1; [Expr(:(<:), Symbol(:P, i), Symbol(:P, i - 1)) for i = 2:42]]
    woven = type_introduction_eval(
        quote
            $(Expr(:struct, false, Expr(:curly, :Chain, chain...), Expr(:block, :(a::P42))))
            Chain
        end,
        [tag]
    )
    # Both the automatic inner constructor and the one with the original arity.
    sigs = [string(m.sig) for m in methods(woven{fill(Int, 42)...})]
    @test count(
        s -> occursin(r"^Tuple\{Type\{.*\} where \{P1, .*\}, Any(, Any)?\}$", s),
        sigs
    ) == 2
    @test Base.invokelatest(woven{fill(Int, 42)...}, 1).tag == 0
end

@testset "Introduced members written without a body block select their calls" begin
    # Julia lowers a bare body into a block; an introduced member is selected and
    # woven as the block it lowers to, as a source definition is.
    forms = (
        body -> Expr(:function, :(h(x::W)), body),
        body -> Expr(:function, :(h(x::W)::Int), body),
        body -> Expr(:function, Expr(:where, :(h(x::W, y::T)), :T), body),
        body -> Expr(:(=), :(h(x::W)), body)
    )
    source = Base.remove_linenums!(quote
        struct W
            x::Int
        end
        g(x) = x.x + 1
    end)
    calls = PC(:call_function; pattern = :g)
    executions = PC(:execution_function; pattern = :h)
    member_calls = calls & Within(executions)
    nothing_aspects(pc) = [Aspect(pc, @AdviceNothing())]
    intro(member) = [Introduction(PC(:struct; pattern = :W), _ -> member)]
    positions(selected) = [o.location.position for o in selected.occurrences]
    at(node, position) =
        foldl((n, i) -> AspectWeaver.Weaving.ex_args(n)[i], position; init = node)
    # `select_joinpoints` splices the block of a struct and its members into the
    # top level again, so its positions are compared through the nodes they name.
    nodes(input, selected) = [at(input, p) for p in positions(selected)]
    # A bare body, and one whose nested anonymous function has a bare body, each with
    # the blocks Julia lowers them to.
    nested(body) = Expr(:call, :only, Expr(:call, :map, Expr(:(->), :y, body), :([x])))
    bodies = (
        (:(g(x)), Expr(:block, :(g(x)))),
        (nested(:(g(y))), Expr(:block, nested(Expr(:block, :(g(y))))))
    )
    for form in forms, (body, blocked) in bodies
        member = form(body)
        saved = deepcopy(member)
        reference = preview_weave(
            source,
            nothing_aspects(calls);
            introductions = intro(form(blocked))
        )
        expected = positions(only(reference.selections))
        @test length(expected) == 1
        for pc in (calls, member_calls)
            preview =
                preview_weave(source, nothing_aspects(pc); introductions = intro(member))
            @test member == saved
            @test preview.summary.selected_count == 1
            selected = positions(only(preview.selections))
            @test selected == expected
            again = select_joinpoints(preview.selection_input, pc)
            @test nodes(again.selection_input, again) ==
                  nodes(preview.selection_input, only(preview.selections)) ==
                  [body == :(g(x)) ? body : :(g(y))]
        end
        # Collision checks still read the signature.
        same = type_introduction_error(
            Expr(:block, source, form(Expr(:block, :(g(x))))),
            intro(member)
        )
        @test occursin("method collides with supported source signature", same)
    end

    # Native and woven members agree; the call advice runs once per call.
    member = Expr(:function, :(h(x::W)), :(g(x)))
    fixture = Expr(
        :block,
        source,
        :(events = Any[]),
        :(g(x::W) = (push!(events, (:g, x.x)); x.x > 0 ? x.x + 1 : error("bad")))
    )
    outcome(code, introductions, aspects) = begin
        scope = Module(gensym(:Member))
        output = weave(code, aspects; introductions, call_scope = :complete)
        value = try
            Core.eval(scope, output)
        catch err
            err
        end
        (value, copy(Core.eval(scope, :events)))
    end
    advice = [
        Aspect(
            member_calls,
            @AdviceBeforeWithArgs(
                jp -> :((refs, info) -> push!(events, (:call, info.args[1].x)))
            )
        )
    ]
    calling = Expr(:block, fixture, :((h(W(1)), h(W(2)))))
    native = outcome(
        Expr(:block, fixture, member, :((h(W(1)), h(W(2))))),
        Introduction[],
        Aspect[]
    )
    @test native == ((2, 3), Any[(:g, 1), (:g, 2)])
    woven = outcome(calling, intro(member), advice)
    @test woven[1] === native[1]
    @test woven[2] == Any[(:call, 1), (:g, 1), (:call, 2), (:g, 2)]
    failing = Expr(:block, fixture, :(h(W(0))))
    native_failure =
        outcome(Expr(:block, fixture, member, :(h(W(0)))), Introduction[], Aspect[])
    woven_failure = outcome(failing, intro(member), advice)
    @test typeof(native_failure[1]) === typeof(woven_failure[1]) === ErrorException
    @test native_failure[2] == Any[(:g, 0)]
    @test woven_failure[2] == Any[(:call, 0), (:g, 0)]
end

@testset "Rewritten new calls include active quote interpolations" begin
    native(code) = Core.eval(Module(gensym(:TypeIntroductionNative)), code)
    extra(name) = Introduction(
        @PointcutStruct(name),
        _ -> [IntroducedField(:(extra = (push!(seen, :extra); :initialized)))]
    )
    observe = quote
        seen = Symbol[]
        observe(v) = (
            nameof(typeof(v)),
            Tuple(typeof(v).parameters),
            v.value,
            typeof(v.value),
            isdefined(v, :extra) ? v.extra : :undefined
        )
    end
    # Each case returns a tuple whose first entry is the constructed object.
    cases = (
        # The primary case: `new` in a `$` interpolation runs at construction.
        :Box => quote
            struct Box
                value
                Box(x) = :($(new((push!(seen, :value); x))))
            end
            (observe(Box(7)), seen)
        end,
        :Cell => quote
            struct Cell{T}
                value::T
                Cell(x::T) where {T} = :($(new{(push!(seen, :type); T)}(x)))
            end
            (observe(Cell(2.5)), seen)
        end,
        # `$$` in a doubly quoted expression is back at the code level.
        :Box => quote
            struct Box
                value
                Box(x) = :(:($$(new(x))))
            end
            q = Box(:v)
            (observe(q.args[1].args[1]), seen)
        end,
        # Quoted data next to an active interpolation is left unchanged.
        :Box => quote
            struct Box
                value
                Box(x) =
                    (:(new(x, y, z)), :($(new(x)) + new(x...)), :(:($(new(x, y)))))
            end
            data, sum, nested = Box(1)
            (observe(sum.args[2]), data, sum.args[3], nested, seen)
        end
    )
    for (name, code) in cases
        source = Expr(:block, observe, code)
        result = native(source)
        @test result[1][end] === :undefined
        woven = type_introduction_eval(source, [extra(name)])
        @test woven[1] === (result[1][1:(end-1)]..., :initialized)
        @test woven[2:(end-1)] == result[2:(end-1)]
        @test woven[end] == [result[end]; :extra]
    end
    # Quoted data, QuoteNode and `:inert` keep `new` calls of any shape.
    field = Introduction(@PointcutStruct(:Span), _ -> [IntroducedField(:(width = hi - lo))])
    data = (
        :(:(new(xs...))),
        :(:(@custom new(lo))),
        :(:(:($(new(lo))))),
        QuoteNode(Expr(:$, :(new(lo)))),
        Expr(:inert, Expr(:$, :(new(lo))))
    )
    for quoted in data
        source = Expr(
            :struct,
            false,
            :Span,
            Expr(:block, :(lo::Int), :(hi::Int), :(Span(lo, hi) = (new(lo, hi), $quoted)))
        )
        code = Expr(:block, source, :(((s, q) = Span(1, 4); (s.width, q))))
        expected = Core.eval(
            Module(gensym(:TypeIntroductionNative)),
            Expr(:block, source, :(Span(1, 4)[2]))
        )
        @test type_introduction_eval(code, [field]) == (3, expected)
    end
    # Active interpolations follow the rules of other `new` calls.
    for (body, expected) in (
        (:(Span(xs...) = :($(new(xs...)))), "splatted `new` call"),
        (
            :(Span(lo) = :(:($$(new(lo))))),
            "`new` call with 1 arguments; the struct has 2 fields"
        ),
        (:(Span(lo) = :($(@custom new(lo, lo)))), "macro @custom")
    )
        source = Expr(:struct, false, :Span, Expr(:block, :(lo::Int), :(hi::Int), body))
        message = type_introduction_error(source, [field])
        @test message isa String && occursin(expected, message)
    end
end

@testset "Locals assigned in rewritten new arguments stay in the constructor scope" begin
    native(code) = Core.eval(Module(gensym(:TypeIntroductionNative)), code)
    extra = Introduction(
        @PointcutStruct(:Pair2),
        _ -> [IntroducedField(:(extra = (push!(seen, :extra); 0)))]
    )
    # Reads the local after construction, or the type of the error it throws.
    observe = :(
        try
            (probe, typeof(probe))
        catch err
            typeof(err)
        end
    )
    # Each case is the struct head and its inner constructor.
    cases = (
        # The first or the second argument assigns the local.
        :Pair2 => quote
            function Pair2()
                obj = new(begin
                    probe = 2
                end, (push!(seen, :b); 3))
                (obj, $observe)
            end
        end,
        :Pair2 => quote
            function Pair2()
                obj = new((push!(seen, :a); 1), begin
                    probe = 2
                end)
                (obj, $observe)
            end
        end,
        # The second argument reads what the first assigned.
        :Pair2 => quote
            function Pair2()
                obj = new(begin
                    probe = 1.5
                end, begin
                    probe = probe + 1
                end)
                (obj, $observe)
            end
        end,
        # A type parameter assigns the local.
        :(Pair2{T}) => quote
            function Pair2()
                obj = new{begin
                    probe = Int
                end}(1, 2)
                (obj, $observe)
            end
        end,
        # The assignment runs before a later argument throws.
        :Pair2 => quote
            function Pair2()
                probe = 0
                try
                    new(begin
                        probe = 2
                    end, error("late"))
                catch
                    push!(seen, :caught)
                end
                (nothing, $observe)
            end
        end
    )
    for (head, constructor) in cases, global_probe in (true, false)
        source = Expr(
            :block,
            :(seen = Symbol[]),
            global_probe ? :(probe = :global) : nothing,
            # A global named like a field is not shadowed after construction.
            :(a = :outer),
            Expr(:struct, false, head, Expr(:block, :a, :b, constructor)),
            :((obj, probe) = Pair2()),
            :((
                isnothing(obj) ? nothing :
                (typeof(obj).name.name, obj.a, typeof(obj.a), obj.b, typeof(obj.b)),
                probe,
                a,
                copy(seen)
            ))
        )
        result = native(source)
        woven = type_introduction_eval(source, [extra])
        @test woven[1:3] === result[1:3]
        @test woven[4] == (isnothing(result[1]) ? result[4] : [result[4]; :extra])
    end
end

@testset "Introductions read specialization annotations in signatures" begin
    # A field introduction rewrites an inner constructor with annotated arguments.
    field = Introduction(@PointcutStruct(:Box), _ -> [IntroducedField(:(hits::Int = 0))])
    annotated = 0
    for constructor in (
        :(Box(@nospecialize(a), b::Int = 2) = new(a, b)),
        :(Box(@nospecialize(a), @nospecialize(b::Int = 2)) = new(a, b)),
        :(Box(a, @nospecialize(b::Int) = 2) = new(a, b)),
        :(Box(@specialize(a), Base.@nospecialize(b)) = new(a, b))
    )
        source(hits) = quote
            struct Box
                a::Any
                b::Int
                $constructor
            end
            masks = sort!([(m.nargs, m.nospecialize) for m in methods(Box)])
            (Box(1, 3).a, Box(1, 3).b, $hits, masks)
        end
        native = Core.eval(Module(gensym(:Native)), source(0))
        woven = type_introduction_eval(source(:(Box(1, 3).hits)), [field])
        @test woven[1:3] == native[1:3]
        # Specialization control is kept on every created constructor method.
        @test woven[4] == native[4]
        any(((_, mask),) -> mask != 0, native[4]) && (annotated += 1)
    end
    @test annotated == 3
    # An introduced method may annotate its arguments, also the owned one.
    methods_intro = Introduction(
        @PointcutStruct(:Item),
        t -> [
            :(g(@nospecialize(i::$(t.name)), @nospecialize(y)) = 2),
            :(
                h(
                    @nospecialize(i::$(t.name)),
                    @nospecialize(j = 0),
                    Core.@nospecialize(ys...)
                ) = 3
            )
        ]
    )
    woven = type_introduction_eval(
        quote
            struct Item
                a::Int
            end
            (
                g(Item(1), 3),
                h(Item(1)),
                h(Item(1), 2, 3),
                only(methods(g)).nospecialize,
                [m.nospecialize for m in methods(h)]
            )
        end,
        [methods_intro]
    )
    native = Core.eval(
        Module(gensym(:Native)),
        quote
            struct Item
                a::Int
            end
            g(@nospecialize(i::Item), @nospecialize(y)) = 2
            h(@nospecialize(i::Item), @nospecialize(j = 0), Core.@nospecialize(ys...)) =
                3
            (
                g(Item(1), 3),
                h(Item(1)),
                h(Item(1), 2, 3),
                only(methods(g)).nospecialize,
                [m.nospecialize for m in methods(h)]
            )
        end
    )
    @test woven[1:3] == native[1:3] == (2, 3, 3)
    @test woven[4] == native[4] != 0
    @test sort(woven[5]) == sort(native[5])
    # Annotated source methods are checked against introductions like plain ones.
    plain = Introduction(@PointcutStruct(:Item), t -> [:(f(::$(t.name)) = 2)])
    for source in (
        :(f(@nospecialize(i::Item)) = 1),
        :(f(@nospecialize(i::Item) = Item(0)) = 1),
        :(f(@nospecialize(i::Item = Item(0))) = 1)
    )
        message = type_introduction_error(quote
            struct Item
                a::Int
            end
            $source
        end, [plain])
        @test occursin("collides", message)
    end
    @test type_introduction_eval(quote
        struct Item
            a::Int
        end
        f(@nospecialize(i::Int)) = 1
        (f(1), f(Item(1)))
    end, [plain]) == (1, 2)
end

@testset "Introductions that select nothing leave the source unchanged" begin
    introduce = AspectWeaver.Weaving.introduce
    statements(code) = AspectWeaver.Weaving.top_statements(code; value = true)
    field = _ -> [IntroducedField(:(extra::Int = 0))]
    describe = t -> [:(describe(::$(t.name)) = $(QuoteNode(t.name)))]
    code = quote
        struct Alpha
            x::Int
        end
        Base.@kwdef struct Gamma
            z::Int = 1
        end
        module Inner
        struct Delta
            a
        end
        f(::Delta) = 1
        end
        if true
            struct Nested
                q::Int
            end
        end
        g(a::Alpha) = 1
        g(a::Alpha) = 2
        Alpha(x::Float64) = Alpha(1)
    end
    none = Introduction(PC(:struct) & NamePrefix("Tracked29"), field)
    # Returned as given, without rebuilding its blocks and modules.
    original = statements(deepcopy(code))
    @test introduce(original, [none]) === original
    @test weave(code, Aspect[]; introductions = [none]) ==
          weave(code, Aspect[]; introductions = Introduction[])
    # A single-object pointcut that selects nothing leaves the source as given too.
    object = Introduction(@PointcutStruct(:Tracked29), field)
    @test introduce(original, [none, object]) === original
    @test introduce(original, [object]) === original
    # One selecting registration still introduces, beside one that selects nothing.
    alpha = Introduction(PC(:struct; pattern = :Alpha), describe)
    mixed = Introduction(@PointcutStruct(:Alpha), describe)
    for intros in ([none, alpha], [mixed, none])
        result = Core.eval(
            Module(gensym(:NoSelection)),
            weave(:($code; describe(Alpha(1))), Aspect[]; introductions = intros)
        )
        @test result == :Alpha
    end
    # Errors of the selected path are kept.
    nested = Introduction(PC(:struct; pattern = :Nested), field)
    message = type_introduction_error(code, [none, nested])
    @test occursin("nested in unsupported syntax", message)
    collide = Introduction(PC(:struct; pattern = :Alpha), t -> [:(g(::$(t.name)) = 3)])
    @test occursin("collides", type_introduction_error(code, [none, collide]))
    # A streaming context records the source even where nothing is selected, so a
    # later introduction still collides with it.
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    earlier = statements(quote
        h(x::Late) = 1
        struct Alpha
            x::Int
        end
    end)
    @test introduce(earlier, [none]; collision_context = context) == earlier
    later = statements(quote
        struct Late
            v::Int
        end
    end)
    clash = Introduction(PC(:struct; pattern = :Late), t -> [:(h(::$(t.name)) = 2)])
    err = try
        introduce(later, [clash]; collision_context = context)
        nothing
    catch err
        err
    end
    @test err isa ArgumentError && occursin("collides", sprint(showerror, err))
    @test isnothing(try
        introduce(later, [clash])
        nothing
    catch err
        err
    end)
end

@testset "Introductions keep const fields of mutable structs" begin
    consts(T) = Tuple(isconst(T, f) for f in fieldnames(T))
    hits =
        Introduction(@PointcutStruct(:Cell, true), _ -> [IntroducedField(:(hits::Int = 0))])
    # The automatic constructors gain the field, the original arity fills its
    # default, and the const fields stay const as in the native definition.
    @test type_introduction_eval(
        quote
            mutable struct Cell
                const id::Int
                const tag
                value::Float64
            end
            c = Cell(1, :a, 2)
            c.value = 3
            c.hits += 1
            frozen = try
                c.id = 2
                false
            catch err
                err isa ErrorException
            end
            (
                (c.id, c.tag, c.value, c.hits),
                Cell(1, :b, 2.0, 5).hits,
                fieldnames(Cell),
                $consts(Cell),
                frozen,
                length(methods(Cell))
            )
        end,
        [hits]
    ) == (
        (1, :a, 3.0, 1),
        5,
        (:id, :tag, :value, :hits),
        (true, true, false, false),
        true,
        4
    )
    # A parametric struct keeps `Cell{T}(...)` and the inferring constructor.
    @test type_introduction_eval(
        quote
            mutable struct Cell{T}
                const id::T
                value::T
            end
            (Cell(1, 2).hits, Cell{Float64}(1, 2).id, $consts(Cell{Int}))
        end,
        [hits]
    ) == (0, 1.0, (true, false, false))
    # Inner constructors receive the default in their `new` calls.
    @test type_introduction_eval(quote
        mutable struct Cell
            const id::Int
            value::Int
            Cell(id) = new(id, 2id)
        end
        c = Cell(3)
        (c.value, c.hits, $consts(Cell))
    end, [hits]) == (6, 0, (true, false, false))
    # `Base.@kwdef` keeps the const field default and its keyword constructor.
    @test type_introduction_eval(
        quote
            Base.@kwdef mutable struct Cell
                const id::Int = 7
                value = id + 1
            end
            (Cell().id, Cell(; id = 2).value, Cell(1, 2).hits, Cell().hits, $consts(Cell))
        end,
        [hits]
    ) == (7, 3, 0, 0, (true, false, false))
    # Constructors and methods are introduced as into any classified struct.
    methods_ = Introduction(
        @PointcutStruct(:Cell, true),
        t -> [
            :($(t.name)(s::String) = $(t.name)(length(s), s)),
            :(label(c::$(t.name)) = c.id)
        ]
    )
    @test type_introduction_eval(quote
        mutable struct Cell
            const id
            value
        end
        (Cell("abc").id, label(Cell(4, 0)))
    end, [methods_]) == (3, 4)
    clash = Introduction(@PointcutStruct(:Cell, true), t -> [:($(t.name)(a, b) = 1)])
    @test occursin(
        "may overwrite automatic constructors",
        type_introduction_error(:(mutable struct Cell
            const id
            value
        end), [clash])
    )
    # Julia rejects const fields in an immutable struct; introductions still
    # leave such a struct unclassified.
    immutable =
        Introduction(@PointcutStruct(:Cell), _ -> [IntroducedField(:(hits::Int = 0))])
    @test occursin(
        "unclassified constructors",
        type_introduction_error(quote
            struct Cell
                const id::Int
            end
        end, [immutable])
    )
end

@testset "Source methods in known definition wrappers collide with introductions" begin
    introduce = AspectWeaver.Weaving.introduce
    make(method) = Introduction(PC(:struct; pattern = :Box29), _ -> method)
    introduced = :(label29(x::Box29) = :introduced)
    source(def) = Expr(:block, :(struct Box29 end), def, :(label29(Box29())))
    native(def) = Core.eval(
        Module(gensym(:Wrapped)),
        Expr(:block, :(struct Box29 end), introduced, def, :(label29(Box29())))
    )
    doc(def) =
        Expr(:macrocall, GlobalRef(Core, Symbol("@doc")), LineNumberNode(1), "d", def)
    wrapped = (
        :(label29(x::Box29) = :source),
        :(Base.@inline label29(x::Box29) = :source),
        :(@inline label29(x::Box29) = :source),
        :(@noinline function label29(x::Box29)
            :source
        end),
        :(Base.@noinline label29(x::Box29) = :source),
        :(Base.@propagate_inbounds label29(x::Box29) = :source),
        :(Base.@constprop :aggressive label29(x::Box29) = :source),
        :(Base.@assume_effects :foldable label29(x::Box29) = :source),
        doc(:(label29(x::Box29) = :source)),
        doc(:(Base.@inline label29(x::Box29) = :source)),
        :(@inline @noinline label29(x::Box29) = :source)
    )
    for def in wrapped
        # Natively the later source method replaces the introduced one.
        @test native(def) == :source
        err = type_introduction_error(source(def), [make(introduced)])
        @test !isnothing(err) &&
              occursin("method collides with supported source signature", err)
        # A source method read after the introduction collides with it too.
        context = AspectWeaver.Weaving.IntroductionCollisionContext()
        introduce(Any[:(struct Box29 end)], [make(introduced)]; collision_context = context)
        later = try
            introduce(Any[def], [make(introduced)]; collision_context = context)
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
        @test !isnothing(later) &&
              occursin("source method collides with an earlier introduction", later)
    end

    # Different argument types coexist, and the wrapper is kept.
    other = :(Base.@inline label29(x::Int) = :source)
    code = Expr(:block, :(struct Box29 end), other, :((label29(Box29()), label29(1))))
    output = weave(code, Aspect[]; introductions = [make(introduced)])
    @test occursin("@inline", string(output))
    @test Core.eval(Module(gensym(:Wrapped)), output) == (:introduced, :source)

    # A macro of the same name from another module is not Base's.
    fake = quote
        module Fake
        macro inline(ex)
            nothing
        end
        macro doc(text, ex)
            nothing
        end
        end
    end
    for def in (
        :(Fake.@inline label29(x::Box29) = :source),
        :(Fake.@doc "d" label29(x::Box29) = :source)
    )
        code = Expr(:block, fake, :(struct Box29 end), def, :(label29(Box29())))
        @test isnothing(type_introduction_error(code, [make(introduced)]))
        @test type_introduction_eval(code, [make(introduced)]) == :introduced
    end

    # A wrapper ending in a call or a block is a callsite annotation, not a definition.
    for use in (:(@inline label29(Box29())), :(Base.@inline begin
        label29(Box29())
    end))
        code = Expr(:block, :(struct Box29 end), use)
        @test isnothing(type_introduction_error(code, [make(introduced)]))
        @test type_introduction_eval(code, [make(introduced)]) == :introduced
    end
end

@testset "Method-only introductions leave fields and field collisions unchanged" begin
    method(n) =
        Introduction(@PointcutStruct(:Point56), t -> :($n(x::$(t.name)) = $(QuoteNode(n))))
    field(f) = Introduction(@PointcutStruct(:Point56), _ -> IntroducedField(f))
    plain = :(struct Point56
        x::Int
        y
    end)
    # Only methods: the struct keeps its fields and automatic constructors.
    @test type_introduction_eval(
        Expr(
            :block,
            plain,
            :((fieldnames(Point56), m1(Point56(1, 2)), length(methods(Point56))))
        ),
        [method(:m1), method(:m2)]
    ) == ((:x, :y), :m1, 2)
    # A method-only registration followed by one that adds a field.
    @test type_introduction_eval(
        Expr(
            :block,
            plain,
            :((fieldnames(Point56), Point56(1, 2).z, m1(Point56(1, 2, 4))))
        ),
        [method(:m1), field(:(z::Int = 3))]
    ) == ((:x, :y, :z), 3, :m1)
    # Collisions name the colliding registration, after any method-only one.
    collision(f) = "Introduction: field $f collides with an existing or introduced field"
    err = type_introduction_error(plain, [method(:m1), field(:(y = 1))])
    @test occursin("Introduction registration 2 (", err) && endswith(err, collision(:y))
    err = type_introduction_error(plain, [field(:(z = 1)), method(:m1), field(:(z = 2))])
    @test occursin("Introduction registration 3 (", err) && endswith(err, collision(:z))
    both = Introduction(
        @PointcutStruct(:Point56),
        _ -> [IntroducedField(:(z = 1)), IntroducedField(:(z = 2))]
    )
    err = type_introduction_error(plain, [both])
    @test occursin("Introduction registration 1 (", err) && endswith(err, collision(:z))
    # The constructor classification is reported before a name collision.
    macroed = :(struct Point56
        x::Int
        @something y
    end)
    @test endswith(
        type_introduction_error(macroed, [method(:m1), field(:(x = 3))]),
        "fields cannot be introduced into a struct with unclassified constructors"
    )
    @test isnothing(type_introduction_error(macroed, [method(:m1)]))
end

"""Whether `ex` contains a call of the macro named `name`."""
has_macrocall(ex, name) =
    ex isa Expr && (
        Meta.isexpr(ex, :macrocall) && ex.args[1] == name ||
        any(a -> has_macrocall(a, name), ex.args)
    )

@testset "Generated methods in known definition wrappers are read as the bare ones" begin
    make(methods...) = Introduction(PC(:struct; pattern = :Box30), _ -> collect(methods))
    doc(def) =
        Expr(:macrocall, GlobalRef(Core, Symbol("@doc")), LineNumberNode(1), "d", def)
    bare = :(label30(x::Box30) = :introduced)
    wrapped = (
        :(Base.@inline label30(x::Box30) = :introduced),
        :(@inline label30(x::Box30) = :introduced),
        :(@noinline function label30(x::Box30)
            :introduced
        end),
        :(Base.@propagate_inbounds label30(x::Box30) = :introduced),
        :(Base.@constprop :aggressive label30(x::Box30) = :introduced),
        :(Base.@assume_effects :foldable label30(x::Box30) = :introduced),
        doc(:(label30(x::Box30) = :introduced)),
        doc(:(Base.@inline label30(x::Box30) = :introduced)),
        :(@inline @noinline label30(x::Box30) = :introduced)
    )
    use = Expr(:block, :(struct Box30 end), :(label30(Box30())))
    clash = Expr(:block, :(struct Box30 end), :(label30(x::Box30) = :source))
    for def in wrapped
        # Natively the wrapper defines the method it wraps.
        @test Core.eval(
            Module(gensym(:Wrapped)),
            Expr(:block, :(struct Box30 end), def, :(label30(Box30())))
        ) == :introduced
        output = weave(use, Aspect[]; introductions = [make(def)])
        @test Core.eval(Module(gensym(:Wrapped)), output) == :introduced
        @test has_macrocall(output, def.args[1])
        # The collision keys come from the inner signature, as for the bare form.
        for (code, intros, message) in (
            (clash, [make(def)], "method collides with supported source signature"),
            (use, [make(bare), make(def)], "method collides with an earlier introduction"),
            (use, [make(def), make(bare)], "method collides with an earlier introduction")
        )
            err = type_introduction_error(code, intros)
            @test !isnothing(err) && occursin(message, err)
        end
    end

    # A macro of the same name from another module and a callsite annotation are
    # still not method declarations.
    for def in
        (:(Fake.@inline label30(x::Box30) = :introduced), :(@inline label30(Box30())))
        err = type_introduction_error(use, [make(def)])
        @test !isnothing(err) &&
              occursin("generator must return only method declarations", err)
    end
end

@testset "Inner constructors in known definition wrappers are classified" begin
    make(output) = Introduction(PC(:struct; pattern = :Box31), _ -> output)
    box(inner) = Expr(:struct, false, :Box31, Expr(:block, :(x::Int), inner))
    inners = (
        :(Box31(x) = new(x)),
        :(Base.@inline Box31(x) = new(x)),
        :(@inline Box31(x) = new(x)),
        :(@noinline function Box31(x)
            new(x)
        end),
        :(Base.@constprop :aggressive Box31(x) = new(x)),
        :(@inline @noinline Box31(x) = new(x))
    )
    for inner in inners
        # Native Julia defines the wrapped inner constructor.
        @test Core.eval(
            Module(gensym(:Wrapped)),
            Expr(:block, box(inner), :(Box31(1).x))
        ) == 1
        # A colliding constructor is rejected as for the bare inner constructor.
        err = type_introduction_error(box(inner), [make([:(Box31(y) = Box31(y, 0))])])
        @test !isnothing(err) &&
              occursin("method collides with supported source signature", err)
        # Another arity is accepted beside the explicit constructor.
        code = Expr(:block, box(inner), :(Box31(1, 2).x))
        @test type_introduction_eval(code, [make([:(Box31(a, b) = Box31(a + b))])]) == 3
        # Introduced fields are appended to its `new` calls; the wrapper is kept.
        field = make([IntroducedField(:(hits::Int = 7))])
        code = Expr(:block, box(inner), :((Box31(1).x, Box31(1).hits)))
        @test type_introduction_eval(code, [field]) == (1, 7)
        Meta.isexpr(inner, :macrocall) && @test has_macrocall(
            weave(code, Aspect[]; introductions = [field]),
            inner.args[1]
        )
    end

    # A macro of the same name from another module still hides the constructor.
    fake = quote
        module Fake
        macro inline(ex)
            esc(ex)
        end
        end
    end
    for output in ([:(Box31(a, b) = Box31(a + b))], [IntroducedField(:(hits::Int = 7))])
        code = Expr(:block, fake, box(:(Fake.@inline Box31(x) = new(x))))
        err = type_introduction_error(code, [make(output)])
        @test !isnothing(err) && (
            occursin("unclassified constructors", err) ||
            occursin("cannot classify existing constructors", err)
        )
    end
end

@testset "Introductions that select nothing share their index with the Aspects" begin
    W = AspectWeaver.Weaving
    statements(code) = W.top_statements(code; value = true)
    field = _ -> [IntroducedField(:(extra::Int = 0))]
    code = quote
        struct Alpha
            x::Int
        end
        g(a::Alpha) = a.x
        h(r, a, b) = (r[], a && b, g(Alpha(1)))
    end
    none = Introduction(PC(:struct) & NamePrefix("Tracked29"), field)
    alpha = Introduction(PC(:struct; pattern = :Alpha), field)
    advice = @AdviceBefore(jp -> :(() -> push!(seen, 1)))
    calls = Aspect(@PointcutCallFunction(:g), advice)
    reads = Aspect(PC(:reference_array; index_count = 0), advice)
    shared(intros, aspects) = begin
        original = statements(deepcopy(code))
        s = W.SharedSelection(aspects)
        result = W.introduce(original, intros; shared = s)
        (; unchanged = result === original, s.index, s.queries)
    end
    # A plan covering the Aspects' pointcuts is kept for them, and an XML index for
    # Aspects that need XML.
    macros = Aspect(PC(:macro_call; pattern = Symbol("@show")), advice)
    kept = shared([none], [calls])
    @test kept.unchanged && !isnothing(kept.index) && !isnothing(kept.queries)
    @test isnothing(kept.index.doc)
    tagged = Introduction(PC(:struct) & PC(:macro_call), field)
    xml = shared([tagged], [macros])
    @test xml.unchanged && !isnothing(xml.index) && !isnothing(xml.index.doc)
    @test isnothing(shared([tagged], [calls]).index)
    # Not when the input changes, nor when opt-in occurrences differ.
    @test !shared([alpha], [calls]).unchanged
    @test isnothing(shared([alpha], [calls]).index)
    @test isnothing(shared([none], [reads]).index)
    # Not when a plan would have to grow into XML or extract more than named nodes.
    @test isnothing(shared([none], [macros]).index)
    executions = Aspect(PC(:execution_function; pattern = :g), advice)
    @test isnothing(shared([none], [executions]).index)
    @test isnothing(shared([none], [Aspect(PC(:call_function), advice)]).index)
    # The woven result is the one without introductions.
    for aspects in ([calls], [reads], [calls, reads], [macros])
        for intros in ([none], [tagged])
            @test weave(code, aspects; introductions = intros, sym_prefix = :same) ==
                  weave(code, aspects; sym_prefix = :same)
        end
    end
    seen = Int[]
    m = Module(gensym(:SharedIndex))
    Core.eval(m, :(seen = $seen))
    Core.eval(m, weave(:($code; h(Ref(1), true, false)), [calls]; introductions = [none]))
    @test seen == [1]
end

@testset "Introductions accept literal fixed-length Vararg" begin
    W = AspectWeaver.Weaving
    box = :(struct Box end)
    make(method) = Introduction(PC(:struct; pattern = :Box), _ -> method)
    woven(source, method, call) =
        try
            Core.eval(
                Module(gensym(:FixedVararg)),
                weave(Expr(:block, box, source, call); introductions = [make(method)])
            )
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    native(source, method, call) =
        Core.eval(Module(gensym(:FixedVararg)), Expr(:block, box, source, method, call))
    collision(source, methods...) =
        try
            weave(Expr(:block, box, source); introductions = collect(map(make, methods)))
            nothing
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    # A collision is found against the source and against an earlier introduction,
    # whichever of the two is written first.
    collides(a, b) = all(
        message -> !isnothing(message) && occursin("collides", message),
        (
            collision(a, b),
            collision(b, a),
            collision(nothing, a, b),
            collision(nothing, b, a)
        )
    )
    separate(a, b) = all(
        isnothing,
        (
            collision(a, b),
            collision(b, a),
            collision(nothing, a, b),
            collision(nothing, b, a)
        )
    )
    nmethods(a, b) = native(a, b, :(length(methods(probe))))
    # A fixed count is the same positional sequence as the explicit arguments, which
    # Julia replaces; other sequences are separate methods.
    pairs = (
        (:(probe(x::Box, a::Int, b::Int) = 1), :(probe(x::Box, ys::Vararg{Int, 2}) = 2)),
        (:(probe(x::Box) = 1), :(probe(x::Box, ys::Vararg{Int, 0}) = 2)),
        (:(probe(x::Box, y::Int) = 1), :(probe(x::Box, ys::Vararg{Int, 1}) = 2)),
        (:(probe(x::Box, a, b) = 1), :(probe(x::Box, ys::Vararg{Any, 2}) = 2)),
        (
            :(probe(x::Box, a::Int, b::Int) = 1),
            :(probe(x::Box, ys::Core.Vararg{Int, 2}) = 2)
        ),
        (
            :(probe(x::Box, a::S, b::S) where {S} = 1),
            :(probe(x::Box, ys::Vararg{T, 2}) where {T} = 2)
        ),
        (
            :(probe(x::Box, a::S, b::S) where {S <: Integer} = 1),
            :(probe(x::Box, ys::Vararg{T, 2}) where {T <: Integer} = 2)
        ),
        (
            :(probe(x::Box, a::Int, b::Int, c::Int) = 1),
            :(probe(x::Box, a::Int, ys::Vararg{Int, 2}) = 2)
        ),
        (
            :(probe(x::Box, ys::Vararg{Int, 2}) = 1),
            :(probe(x::Box, zs::Vararg{Int, 2}) = 2)
        )
    )
    for (a, b) in pairs
        @test nmethods(a, b) == 1
        @test collides(a, b)
    end
    # A where variable that only a zero count uses is unused, as in Julia.
    zero = :(probe(x::Box, ys::Vararg{T, 0}) where {T} = 2)
    @test nmethods(:(probe(x::Box) = 1), zero) == 1
    @test collides(:(probe(x::Box) = 1), zero)
    others = (
        (:(probe(x::Box, a::Int, b::String) = 1), :(probe(x::Box, ys::Vararg{Int, 2}) = 2)),
        (:(probe(x::Box, a::Int) = 1), :(probe(x::Box, ys::Vararg{Int, 2}) = 2)),
        (
            :(probe(x::Box, ys::Vararg{Int, 3}) = 1),
            :(probe(x::Box, ys::Vararg{Int, 2}) = 2)
        ),
        (:(probe(x::Box) = 1), :(probe(x::Box, ys::Vararg{Int, 1}) = 2)),
        (
            :(probe(x::Box, a::S, b::U) where {S, U} = 1),
            :(probe(x::Box, ys::Vararg{T, 2}) where {T} = 2)
        )
    )
    for (a, b) in others
        @test nmethods(a, b) == 2
        @test separate(a, b)
    end
    # With a vararg tail, they overlap at the arity that both accept, as explicit
    # arguments do.
    @test collides(
        :(probe(x::Box, ys::Int...) = 1),
        :(probe(x::Box, ys::Vararg{Int, 2}) = 2)
    )
    @test collides(:(probe(x::Box, ys...) = 1), :(probe(x::Box, ys::Vararg{Int, 0}) = 2))
    @test separate(
        :(probe(x::Box, ys::String...) = 1),
        :(probe(x::Box, ys::Vararg{Int, 2}) = 2)
    )
    lines(message) = split(message, "\n")[2:end]
    @test lines(
        collision(
            :(probe(x::Box, ys::Int...) = 1),
            :(probe(x::Box, ys::Vararg{Int, 2}) = 2)
        )
    ) == [
        "overlapping positional arguments: 3",
        "existing declaration: probe(x::Box, ys::Int...)",
        "  compared argument types: (Box, Int, Int)",
        "new declaration: probe(x::Box, ys::Vararg{Int, 2})",
        "  compared argument types: (Box, Int, Int)"
    ]
    # The introduced method keeps its syntax and dispatches as natively.
    method = :(probe(x::Box, ys::Vararg{Int, 2}) = sum(ys))
    output = weave(box; introductions = [make(method)])
    @test occursin("ys::Vararg{Int, 2}", string(output))
    for call in (:(probe(Box(), 1, 2)), :(probe(Box(), 1)), :(length(methods(probe))))
        call = :(
            try
                $call
            catch err
                typeof(err)
            end
        )
        @test woven(nothing, method, call) == native(nothing, method, call)
    end
    # A large count builds no long key and still overlaps a tail or an equal count.
    large = :(probe(x::Box, ys::Vararg{Int, 100000}) = 2)
    keys = W.introduction_signature(large).keys
    @test length(last(only(keys))) <= 4
    @test collides(:(probe(x::Box, ys::Int...) = 1), large)
    @test collides(:(probe(x::Box, ys::Vararg{Int, 100000}) = 1), large)
    @test separate(:(probe(x::Box, ys::Vararg{Int, 99999}) = 1), large)
    @test lines(collision(:(probe(x::Box, ys::Int...) = 1), large)) == [
        "overlapping positional arguments: 100001",
        "existing declaration: probe(x::Box, ys::Int...)",
        "  compared argument types: (Box, Vararg{Int, 100000})",
        "new declaration: probe(x::Box, ys::Vararg{Int, 100000})",
        "  compared argument types: (Box, Vararg{Int, 100000})"
    ]
    # Long explicit runs and long counts share one key.
    explicit = Expr(
        :(=),
        Expr(:call, :probe, :(x::Box), (:($(Symbol(:a, i))::Int) for i = 1:70)...),
        1
    )
    @test collides(explicit, :(probe(x::Box, ys::Vararg{Int, 70}) = 2))
    @test collides(explicit, :(probe(x::Box, a::Int, ys::Vararg{Int, 69}) = 2))
    @test separate(explicit, :(probe(x::Box, ys::Vararg{Int, 69}) = 2))
    # Counts that are not a nonnegative `Int` literal, and where-bound counts, stay
    # unsupported; so do a fixed count with a default or before another argument.
    for method in (
        :(probe(x::Box, ys::Vararg{Int, N}) where {N} = 1),
        :(probe(x::Box, ys::Vararg{Int, -1}) = 1),
        :(probe(x::Box, ys::Vararg{Int, 0x02}) = 1),
        :(probe(x::Box, ys::Vararg{Int, true}) = 1),
        :(probe(x::Box, ys::Vararg{Int, 1 + 1}) = 1),
        :(probe(x::Box, ys::Vararg{Int, 2, 3}) = 1),
        :(probe(x::Box, ys::Vararg{Int, 2} = (1, 2)) = 1),
        :(probe(x::Box, ys::Vararg{Int, 2}, z) = 1),
        :(probe(x::Box, ys::Vararg{Int, 0}, z) = 1)
    )
        message = collision(nothing, method)
        @test !isnothing(message) && occursin("Introduction", message)
    end
    @test occursin(
        "Vararg count",
        collision(nothing, :(probe(x::Box, ys::Vararg{Int, N}) where {N} = 1))
    )
    # A where-bound count in the source still leaves its function unchecked.
    @test occursin(
        "cannot be checked",
        collision(
            :(probe(x::Box, ys::Vararg{Int, N}) where {N} = 1),
            :(probe(x::Box, a::Int) = 2)
        )
    )
    # A qualified name ending in `Vararg` stays an ordinary type.
    @test separate(
        :(probe(x::Box, y::Types.Vararg{Int, 2}) = 1),
        :(probe(x::Box, ys::Vararg{Int, 1}) = 2)
    )
    # Constructors keep the automatic arity protected.
    pair = :(struct Pair2
        a::Int
        b::Int
    end)
    ctor(method) = Introduction(PC(:struct; pattern = :Pair2), _ -> method)
    @test occursin(
        "may overwrite automatic constructors",
        type_introduction_error(pair, [ctor(:(Pair2(ys::Vararg{Int, 2}) = Pair2(0, 0)))])
    )
    one = :(Pair2(ys::Vararg{Int, 1}) = Pair2(ys[1], 0))
    @test type_introduction_eval(Expr(:block, pair, :(Pair2(5).a)), [ctor(one)]) == 5
    extra = Introduction(@PointcutStruct(:S5), _ -> [IntroducedField(:(extra::Int = 0))])
    code = Expr(:block, :(struct S5
        x::Int
    end), :(S5(xs::Vararg{Int, 2}) = S5(sum(xs))), :(S5(1).x))
    @test Core.eval(Module(gensym(:TypeIntroductionNative)), code) == 1
    @test occursin("source constructor", type_introduction_error(code, [extra]))
end

@testset "Repeated module declarations are separate collision spaces" begin
    native(code) = Core.eval(Module(gensym(:RepeatedNative)), Expr(:toplevel, code.args...))
    label = Introduction(PC(:struct; pattern = :Box), _ -> [:(label23(::Box) = 1)])
    # Julia replaces the first module by the second; each has its own generic function.
    result = :((
        first_label(first_box),
        Repeated23.label23(Repeated23.Box()),
        first_label === Repeated23.label23
    ))
    capture = :((first_box, first_label) = (Repeated23.Box(), Repeated23.label23))
    repeated(first, second) = quote
        module Repeated23
        struct Box end
        $(first...)
        end
        $capture
        module Repeated23
        struct Box end
        $(second...)
        end
        $result
    end
    source = :(label23(::Box) = 1)
    @test native(repeated([source], [source])) == (1, 1, false)
    @test type_introduction_eval(repeated([], []), [label]) == (1, 1, false)
    # A source method of the other declaration does not collide either. The first
    # declaration names an unselected struct `Box`.
    other = quote
        module Repeated23
        struct Crate end
        const Box = Crate
        label23(::Box) = 1
        end
        $capture
        module Repeated23
        struct Box end
        end
        $result
    end
    expected = native(quote
        module Repeated23
        struct Crate end
        const Box = Crate
        label23(::Box) = 1
        end
        $capture
        module Repeated23
        struct Box end
        label23(::Box) = 1
        end
        $result
    end)
    @test expected == (1, 1, false)
    @test type_introduction_eval(other, [label]) == expected
    # Within one declaration the collision is still rejected.
    @test occursin(
        "supported source signature",
        type_introduction_error(repeated([], [source]), [label])
    )
    twice = Introduction(@PointcutStruct(:Box), _ -> [:(label23(::Box) = 2)])
    @test occursin("collides", type_introduction_error(repeated([], []), [label, twice]))
    # Matching by name still sees one module path for both declarations.
    paths = Any[]
    record = Introduction(
        PC(:struct; pattern = :Box) & WithinModule((:Repeated23,)),
        t -> (push!(paths, t.modulepath); [:(label23(::Box) = 1)])
    )
    @test type_introduction_eval(repeated([], []), [record]) == (1, 1, false)
    @test paths == [(:Repeated23,), (:Repeated23,)]
    # Nested and sibling declarations are counted per enclosing declaration.
    nested = quote
        module Outer23
        module Repeated23
        struct Box end
        end
        first_label = Repeated23.label23
        module Repeated23
        struct Box end
        end
        labels = (first_label, Repeated23.label23)
        end
        outer_labels = Outer23.labels
        module Outer23
        module Repeated23
        struct Box end
        end
        end
        (
            outer_labels[1] === outer_labels[2],
            Outer23.Repeated23.label23(Outer23.Repeated23.Box()),
            Outer23.Repeated23.label23 === outer_labels[2]
        )
    end
    @test type_introduction_eval(nested, [label]) == (false, 1, false)
    # The same syntax object at two positions is two declarations.
    shared = :(module Repeated23
    struct Box end
    end)
    @test type_introduction_eval(Expr(:block, shared, capture, shared, result), [label]) ==
          (1, 1, false)
    # An original-arity constructor yields only to a source constructor of its own
    # declaration.
    hits = Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])
    points = quote
        module Points23
        struct Point
            x::Int
        end
        Point(x::Int) = Point(x, 7)
        end
        first_hits = Points23.Point(2).hits
        module Points23
        struct Point
            x::Int
        end
        end
        (first_hits, try
            Points23.Point(2).hits
        catch err
            typeof(err)
        end)
    end
    @test type_introduction_eval(points, [hits]) == (7, 0)
end

@testset "Streaming rules separate repeated module declarations" begin
    introduce = AspectWeaver.Weaving.introduce
    statements(code) = AspectWeaver.Weaving.top_statements(code; value = true)
    label = Introduction(PC(:struct; pattern = :Box), _ -> [:(label23(::Box) = 1)])
    declaration(body...) = statements(quote
        module Repeated23
        struct Box end
        $(body...)
        end
    end)
    # A later statement declares a new module, whose source method is its own.
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    introduce(declaration(), [label]; collision_context = context)
    @test introduce(
        declaration(:(label23(::Box) = 2)),
        Introduction[];
        collision_context = context
    ) isa Vector
    # The source method of a later statement in one declaration still collides.
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    introduce(statements(quote
        struct Box end
    end), [label]; collision_context = context)
    @test_throws ArgumentError introduce(
        statements(:(label23(::Box) = 2)),
        Introduction[];
        collision_context = context
    )
    # Read-ahead keeps an original-arity constructor that only a later declaration
    # replaces, counting the declarations before the marker.
    mktempdir() do dir
        prefix = """
            setupasp(Aspect[]; scope=@__MODULE__, introductions=[Introduction(@PointcutStruct(:Point), _ -> [IntroducedField(:(hits = 0))])])
            module Points23 end
            @useasp
            module Points23
            struct Point; x::Int; end
            end
            first_methods = length(methods(Points23.Point))
            """
        function load(name, rest)
            path = joinpath(dir, name)
            write(path, prefix * rest)
            scope = Module(gensym(:RepeatedStream))
            Core.eval(scope, :(using AspectWeaver))
            Core.eval(scope, :(include(path) = Base.include(@__MODULE__, path)))
            include_weaved(scope, path)
        end
        alone = load(
            "alone.jl",
            "first_methods
"
        )
        @test load(
            "repeated.jl",
            """
            module Points23
            struct Point; x::Int; end
            Point(x::Int) = Point(x, 7)
            end
            (first_methods, Points23.Point(2).hits)
            """
        ) == (alone, 7)
    end
end

@testset "Introductions add callable object methods" begin
    prelude = quote
        struct Scale27
            factor::Int
        end
        struct Box40{T}
            value::T
        end
        Base.@kwdef struct Config40
            name::String = "default"
        end
        probe40(x) = :probe
    end
    make(methods...) = Introduction(PC(:struct; pattern = :Box40), _ -> collect(methods))
    on(name, methods...) = Introduction(PC(:struct; pattern = name), _ -> collect(methods))
    function woven(source, introductions, call)
        try
            Core.eval(
                Module(gensym(:Callable40)),
                weave(Expr(:block, prelude, source, call); introductions)
            )
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    end
    native(source, methods, call) = Core.eval(
        Module(gensym(:Callable40)),
        Expr(:block, prelude, source, methods..., call)
    )
    # `(self::T)(...)` and `(::T)(...)` define calls of the selected struct's
    # objects, with the dispatch of the same native definitions.
    scale = [
        :((self::Scale27)(x::Number) = self.factor * x),
        :((::Scale27)(x::AbstractString) = string(x, "!")),
        :((self::Scale27)(x, y = 1; z = 0) = (self.factor, x, y, z))
    ]
    call = :((
        Scale27(3)(2),
        Scale27(3)(2.5),
        Scale27(3)("a"),
        Scale27(3)(:s),
        Scale27(3)(:s, 2; z = 1),
        length(methods(Scale27(3)))
    ))
    expected = native(nothing, scale, call)
    @test expected == (6, 7.5, "a!", (3, :s, 1, 0), (3, :s, 2, 1), 4)
    @test woven(nothing, [on(:Scale27, scale...)], call) == expected
    # The receiver's arity is not a constructor arity, and the zero-argument call of
    # a `Base.@kwdef` struct object is not its keyword constructor.
    @test woven(
        nothing,
        [
            on(:Scale27, :((s::Scale27)(x::Int) = x + 1)),
            on(:Config40, :((c::Config40)() = c.name))
        ],
        :((Scale27(1)(1), Config40()(), Config40(name = "a")()))
    ) == (2, "default", "a")
    # A parametric receiver keeps its where variables, as natively.
    boxes = [
        :((self::Box40{T})(x::T) where {T} = (:same, x)),
        :((::Box40{Int})(x::Int) = :int),
        :((self::Box40)(x) = :any)
    ]
    call = :((
        Box40(1)(2),
        Box40(1.0)(2.0),
        Box40(1)("a"),
        Box40("a")("b"),
        length(methods(Box40(1)))
    ))
    expected = native(nothing, boxes, call)
    @test woven(nothing, [make(boxes...)], call) == expected
    # A receiver qualified with the struct's module path is the selected type.
    qualified = Introduction(
        PC(:struct; pattern = :Inner40),
        _ -> :((self::M40.Inner40)(x) = (:inner, x))
    )
    @test woven(:(module M40
    struct Inner40 end
    end), [qualified], :(M40.Inner40()(1))) == (:inner, 1)

    # Collisions compare the receiver's type and not the receiver's name, like the
    # native replacement of `(self::Scale27)(x::Int)` by `(obj::Scale27)(y::Int)`.
    collision(source, introductions...) = woven(source, collect(introductions), nothing)
    replaced = :((Scale27(1)(1), length(methods(Scale27(1)))))
    @test native(
        nothing,
        [:((self::Scale27)(x::Int) = 1), :((obj::Scale27)(y::Int) = 2)],
        replaced
    ) == (2, 1)
    message = collision(
        nothing,
        on(:Scale27, :((self::Scale27)(x::Int) = 1)),
        on(:Scale27, :((obj::Scale27)(y::Int) = 2))
    )
    @test message isa String
    @test occursin("method collides with an earlier introduction", message)
    @test occursin("existing declaration: (self::Scale27)(x::Int)", message)
    @test occursin("new declaration: (obj::Scale27)(y::Int)", message)
    message =
        collision(:((obj::Scale27)(y::Int) = 2), on(:Scale27, :((::Scale27)(x::Int) = 1)))
    @test message isa String
    @test occursin("method collides with supported source signature", message)
    # A source method after an earlier introduction in a streaming context.
    context = AspectWeaver.Weaving.IntroductionCollisionContext()
    AspectWeaver.Weaving.introduce(
        Any[:(struct Scale27
            factor::Int
        end)],
        [on(:Scale27, :((self::Scale27)(x::Int) = 1))];
        collision_context = context
    )
    err = try
        AspectWeaver.Weaving.introduce(
            Any[:((obj::Scale27)(y::Int) = 2)],
            Introduction[];
            collision_context = context
        )
        nothing
    catch e
        e
    end
    @test err isa ArgumentError
    @test occursin("source method collides with an earlier introduction", err.msg)
    # Where variables in the receiver's type are kept and normalized: renamed and
    # reordered binders declare the same method, as the native method count shows.
    for (first_method, second_method, count) in (
        (:((s::Box40{T})(x::T) where {T} = 1), :((o::Box40{U})(y::U) where {U} = 2), 1),
        (
            :((s::Box40{T})(x::V) where {T, V} = 1),
            :((s::Box40{V})(x::T) where {T, V} = 2),
            1
        ),
        (
            :((s::Box40{T})(x::T, y = 1) where {T} = 1),
            :((o::Box40{U})(x::U) where {U} = 2),
            2
        )
    )
        @test native(
            nothing,
            [first_method, second_method],
            :((Box40(1)(1), length(methods(Box40(1)))))
        ) == (2, count)
        message = collision(nothing, make(first_method), make(second_method))
        @test message isa String
        @test occursin("method collides with an earlier introduction", message)
    end
    # Different receiver types, or a function with the struct as an argument, are
    # different methods, and both run as natively.
    for (first_method, second_method, call) in (
        (
            :((s::Box40{T})(x::T) where {T} = :parametric),
            :((s::Box40{Int})(x::Int) = :int),
            :((Box40(1)(1), Box40(1.0)(1.0)))
        ),
        (
            :((s::Box40)(x::Int) = :call),
            :(probe40(s::Box40, x::Int) = :probe),
            :((Box40(1)(1), probe40(Box40(1), 1)))
        ),
        (
            :((s::Box40{T})(x) where {T} = :call),
            :((s::Box40)(x) = :unparameterized),
            :(Box40(1)(1))
        )
    )
        call = Expr(:tuple, call, :(length(methods(Box40(1)))))
        expected = native(nothing, [first_method, second_method], call)
        @test woven(nothing, [make(first_method, second_method)], call) == expected
    end
    # A source method of the receiver's calls whose signature cannot be read makes
    # them unknown, not collision-free; other functions are not affected.
    unreadable = :((b::Box40)(ys::Vararg{Int, N}) where {N} = :source)
    message = collision(unreadable, make(:((b::Box40)(x::Int, y::Int) = :introduced)))
    @test message isa String
    @test occursin(
        "(::Box40) has a source method whose signature cannot be checked",
        message
    )
    @test woven(
        unreadable,
        [make(:(probe40(b::Box40) = :introduced))],
        :(probe40(Box40(1)))
    ) == :introduced

    # A receiver of another type, a where-bound receiver named like the selected
    # type and `Type{Target}` are not callable methods of the selected type.
    for (method, expected) in (
        (:((f::Scale27)(x::Box40) = 1), "callable receiver must have selected type Box40"),
        (
            :((f::Box40)(x) where {Box40} = 1),
            "callable receiver must have selected type Box40"
        ),
        (:((::Type{Box40})(x::String) = 1), "unsupported callable receiver"),
        (:((::Type{Box40{T}})(x::T) where {T} = 1), "unsupported callable receiver")
    )
        message = collision(nothing, make(method))
        @test message isa String
        @test occursin(expected, message)
    end
end

@testset "Introduced constructors check source Type{T} call methods" begin
    prelude = quote
        struct Box122
            x::Int
            y::Int
        end
        struct Cell122{T}
            value::T
            tag::Int
        end
    end
    make(name, methods...) =
        Introduction(PC(:struct; pattern = name), _ -> collect(methods))
    function woven(source, introductions, call)
        try
            Core.eval(
                Module(gensym(:TypeCall122)),
                weave(Expr(:block, prelude, source, call), Aspect[]; introductions)
            )
        catch err
            err isa ArgumentError || rethrow()
            sprint(showerror, err)
        end
    end
    native(source, methods, call) = Core.eval(
        Module(gensym(:TypeCall122)),
        Expr(:block, prelude, source, methods..., call)
    )
    # A call of `Type{T}` or `Type{T{P}}` is the method that the constructor
    # definition `T(...)` or `T{P}(...)` with the same arguments defines, so an
    # introduced constructor replaces it as natively, and is rejected.
    for (name, source, method, call) in (
        (
            :Box122,
            :((::Type{Box122})(x::Int) = Box122(x, 0)),
            :(Box122(x::Int) = Box122(x, 1)),
            :(Box122, (Int,))
        ),
        (
            :Box122,
            :((t::Type{Box122})(x::Int) = Box122(x, 0)),
            :(Box122(x::Int) = Box122(x, 1)),
            :(Box122, (Int,))
        ),
        (
            :Cell122,
            :((::Type{Cell122{T}})(x::T) where {T} = Cell122{T}(x, 0)),
            :(Cell122{S}(x::S) where {S} = Cell122{S}(x, 1)),
            :(Cell122{Int}, (Int,))
        ),
        (
            :Cell122,
            :((::Type{Cell122{Int}})(x::String) = Cell122{Int}(1, 0)),
            :(Cell122{Int}(x::String) = Cell122{Int}(1, 1)),
            :(Cell122{Int}, (String,))
        )
    )
        type, types = call.args
        count = :(length(methods($type, $types)))
        @test native(source, [], count) == native(source, [method], count) == 1
        message = woven(source, [make(name, method)], count)
        @test message isa String
        @test occursin("method collides with supported source signature", message)
    end
    # The same in a module.
    message = woven(
        :(module Inner122
        struct Box122
            x::Int
            y::Int
        end
        (::Type{Box122})(x::String) = Box122(1, 0)
        end),
        [make(:Box122, :(Box122(x::String) = Box122(1, 1)))],
        nothing
    )
    @test message isa String
    @test occursin("method collides with supported source signature", message)
    # Calls of other `Type`s are other methods, which natively stay; so do other
    # arguments and other parameters.
    for (name, source, method, call) in (
        (
            :Box122,
            :((::Type{T})(x::String) where {T <: Box122} = 1),
            :(Box122(x::String) = 2),
            :((Box122("a"), length(methods(Box122))))
        ),
        (
            :Box122,
            :((::Type{<:Box122})(x::String) = 1),
            :(Box122(x::String) = 2),
            :((Box122("a"), length(methods(Box122))))
        ),
        (
            :Box122,
            :((::Type{Box122})(x::String) = 1),
            :(Box122(x::Symbol) = 2),
            :((Box122("a"), Box122(:a), length(methods(Box122))))
        ),
        (
            :Cell122,
            :((::Type{Cell122{Int}})(x::String) = 1),
            :(Cell122{Float64}(x::String) = 2),
            :((Cell122{Int}("a"), Cell122{Float64}("a")))
        )
    )
        expected = native(source, [method], call)
        @test woven(source, [make(name, method)], call) == expected
    end
    # Introduced fields give an automatic constructor that such a source method
    # replaces, as the constructor definition does.
    single = :(struct Single122
        x::Int
    end)
    field = Introduction(@PointcutStruct(:Single122), _ -> [IntroducedField(:(y = 0))])
    for source in (
        :(Single122(x, y) = Single122(x + y)),
        :((::Type{Single122})(x, y) = Single122(x + y))
    )
        message = woven(Expr(:block, single, source), [field], nothing)
        @test message isa String
        @test occursin("which a source constructor replaces", message)
    end
    # A source method of these calls whose signature cannot be read leaves the
    # constructors unclassified, as such a constructor definition does.
    for source in (
        :(Box122(xs::Vararg{Int, N}) where {N} = Box122(1, 2)),
        :((::Type{Box122})(xs::Vararg{Int, N}) where {N} = Box122(1, 2))
    )
        message = woven(source, [make(:Box122, :(Box122(x::Int) = Box122(x, 1)))], nothing)
        @test message isa String
        @test occursin("cannot classify existing constructors for Box122", message)
    end
end

@testset "Qualified Type receivers are source constructors" begin
    for head in (:Type, :(Core.Type), :(Base.Type))
        source = quote
            struct QualifiedTypeBox
                x::Int
                y::Int
            end
            (::$head{QualifiedTypeBox})(x::String) = QualifiedTypeBox(1, 0)
        end
        replacing = Introduction(
            PC(:struct; pattern = :QualifiedTypeBox),
            _ -> [:(QualifiedTypeBox(x::String) = QualifiedTypeBox(2, 1))]
        )
        @test_throws ArgumentError weave(source, Aspect[]; introductions = [replacing])
        other = Introduction(
            PC(:struct; pattern = :QualifiedTypeBox),
            _ -> [:(QualifiedTypeBox(x::Symbol) = QualifiedTypeBox(2, 1))]
        )
        @test weave(source, Aspect[]; introductions = [other]) isa Expr
        receiver = Introduction(
            PC(:struct; pattern = :QualifiedTypeBox),
            _ -> [:((::$head{QualifiedTypeBox})(x::Symbol) = QualifiedTypeBox(3, 3))]
        )
        err = try
            weave(source.args[2], Aspect[]; introductions = [receiver])
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("unsupported callable receiver", sprint(showerror, err))
    end
end

@testset "Inner constructors keep a hygienic type receiver" begin
    extra = Introduction(
        @PointcutStruct(:Box),
        _ -> IntroducedField(:(extra::Int = (push!(events, :default); value + 1)))
    )
    definitions = [
        :(struct Box
            value::Int
            Box(Box) = new(Box)
        end),
        :(struct Box
            value::Int
            Box(x) = (Box = x; new(Box))
        end),
        :(struct Box{T}
            value::T
            Box{T}(Box) where T = new{T}(Box)
        end),
        :(struct Box{T}
            value::T
            Box{T}(x) where T = (Box = x; new{T}(Box))
        end),
        :(struct Box{T}
            value::T
            Box(Box) = new{Int}(Box)
        end)
    ]
    for (i, definition) in enumerate(definitions), value in (7, 7.0, 7.5)
        call = i in (3, 4) ? :(Box{Int}($value)) : :(Box($value))
        code = quote
            events = Symbol[]
            $definition
            try
                obj = $call
                (obj.value, nothing, copy(events))
            catch err
                (nothing, typeof(err), copy(events))
            end
        end
        native = Core.eval(Module(), code)
        woven = type_introduction_eval(code, [extra])
        @test native[1:2] == woven[1:2]
        @test woven[3] == (isnothing(native[2]) ? [:default] : Symbol[])
    end
    converted = quote
        events = Symbol[]
        struct Input end
        Base.convert(::Type{Int}, ::Input) = (push!(events, :convert); 7)
        struct Box
            value::Int
            Box(Box) = new(Box)
        end
        obj = Box(Input())
        (obj.value, obj.extra, events)
    end
    @test type_introduction_eval(converted, [extra]) == (7, 8, [:convert, :default])
end

@testset "Only Base kwdef and builtin Type syntax receive special handling" begin
    w = AspectWeaver.Weaving
    reexported = Module(:ReexportedKwdef)
    @test w.kwdef_macro_name(GlobalRef(reexported, Symbol("@kwdef")))
    custom = Module(:CustomKwdef, false)
    Core.eval(custom, :(macro kwdef(ex)
        ;ex;
    end))
    @test all(
        w.kwdef_macro_name,
        (Symbol("@kwdef"), :(Base.@kwdef).args[1], GlobalRef(Base, Symbol("@kwdef")))
    )
    @test !w.kwdef_macro_name(:(Helpers.@kwdef).args[1])
    @test !w.kwdef_macro_name(GlobalRef(custom, Symbol("@kwdef")))
    code = quote
        module Helpers
        macro kwdef(ex)
            esc(ex)
        end
        end
        Helpers.@kwdef struct Box
            value::Int
        end
        Box(7).value
    end
    intro = Introduction(@PointcutStruct(:Box), _ -> IntroducedField(:(extra::Int = 0)))
    @test_throws "nested in unsupported syntax" weave(
        code,
        Aspect[];
        introductions = [intro]
    )
    for annotation in (:(Core.Type{Box}), :(Base.Type{Box}))
        method = :(probe(::$annotation) = :ok)
        intro = Introduction(@PointcutStruct(:Box), _ -> method)
        @test type_introduction_eval(:(
            begin
                struct Box end
                probe(Box)
            end
        ), [intro]) == :ok
    end
end

@testset "Implicit new parameters survive a shadowed constructor name" begin
    extra = Introduction(@PointcutStruct(:Box), _ -> IntroducedField(:(extra::Int = 0)))
    code = quote
        struct Box{T}
            value::T
            Box{T}(Box) where T = new(Box)
        end
        Box{Float64}(7).value
    end
    @test type_introduction_eval(code, [extra]) === Core.eval(Module(), code) === 7.0
end

@testset "Dependent where bounds normalize explicit Any" begin
    pc = PC(:struct; pattern = :Box)
    plain = :(probe(::Box{T}, x::S) where {T, S <: T} = :first)
    bounded = :(probe(::Box{T}, x::S) where {T <: Any, S <: T} = :second)
    intro = Introduction(pc, _ -> bounded)
    code = :(
        begin
            struct Box{T} end
            $plain
        end
    )
    @test_throws ArgumentError weave(code, Aspect[]; introductions = [intro])
    @test_throws ArgumentError weave(
        :(struct Box{T} end),
        Aspect[];
        introductions = [Introduction(pc, _ -> plain), intro]
    )
    kwdef = :(Base.@kwdef struct Box{T <: Any, S <: T}
        x::S = zero(S)
    end)
    replacement = Introduction(pc, _ -> :(Box{T, S}() where {T, S <: T} = :replaced))
    @test_throws ArgumentError weave(kwdef, Aspect[]; introductions = [replacement])
end

@testset "Generated inner constructors reject added fields" begin
    source = quote
        struct Box
            x::Int
            Box(x::Int, ::Val{:raw}) = new(x)
            @generated function Box(x::Int)
                Expr(:new, :Box, :x)
            end
        end
        Box(3).x
    end
    @test Core.eval(Module(), source) == 3
    pc = PC(:struct; pattern = :Box)
    field = Introduction(pc, _ -> IntroducedField(:(extra::Any = :added)))
    @test_throws ArgumentError weave(source, Aspect[]; introductions = [field])
    method = Introduction(pc, _ -> :(probe(x::Box) = x.x))
    @test Core.eval(Module(), weave(source, Aspect[]; introductions = [method])) == 3
end

@testset "Wrapped generated constructors retain the field rejection" begin
    constructor = :(@generated function Box(x::Int)
        Expr(:new, :Box, :x)
    end)
    for wrapped in (:(@inline $constructor), :(Base.@inline $constructor))
        source = quote
            struct Box
                x::Int
                $wrapped
            end
            Box(2).x
        end
        @test Core.eval(Module(), source) == 2
        intro = Introduction(
            PC(:struct; pattern = :Box),
            _ -> IntroducedField(:(extra = :added))
        )
        @test_throws ArgumentError weave(source, Aspect[]; introductions = [intro])
    end
end

@testset "Disabled constructors do not remove original arity" begin
    intro =
        Introduction(PC(:struct; pattern = :Box), _ -> IntroducedField(:(extra::Int = 7)))
    for branch in (:(
        if false
            ;Box(x) = error("disabled");
        end
    ), :(@static if false
        ;Box(x) = error("disabled");
    end))
        source = quote
            struct Box
                x
            end
            $branch
            Box(1)
        end
        @test Core.eval(Module(), source).x == 1
        result = Core.eval(Module(), weave(source, Aspect[]; introductions = [intro]))
        @test (result.x, result.extra) == (1, 7)
    end
end

@testset "Constructor availability is resolved without evaluating conditions" begin
    intro =
        Introduction(PC(:struct; pattern = :Box), _ -> IntroducedField(:(extra::Int = 7)))
    for (i, branch) in enumerate((
        :(
            if true
                ;Box(x) = Box(x, 9);
            end
        ),
        :(
            if false
                ;error("disabled");
            else
                ;Box(x) = Box(x, 9);
            end
        ),
        :(
            if true
                ;if false
                    Box(x) = error("disabled")
                end;
            end
        )
    ))
        source = quote
            struct Box
                x
            end
            $branch
            Box(1)
        end
        result = Core.eval(Module(), weave(source, Aspect[]; introductions = [intro]))
        @test result.x == 1
        @test result.extra == (i == 3 ? 7 : 9)
    end
    for branch in (:(
        if enabled
            ;Box(x) = Box(x, 9);
        end
    ), :(@static if VERSION >= v"1.0"
        ;Box(x) = Box(x, 9);
    end))
        source = quote
            struct Box
                x
            end
            $branch
        end
        @test_throws ArgumentError weave(source, Aspect[]; introductions = [intro])
        method = Introduction(PC(:struct; pattern = :Box), _ -> :(probe(::Box) = 1))
        @test weave(source, Aspect[]; introductions = [method]) isa Expr
    end
    mktempdir() do dir
        path = joinpath(dir, "conditional.jl")
        for branch in (
            "if false; Box(x) = error(\"disabled\"); end",
            "@static if false; Box(x) = error(\"disabled\"); end"
        )
            write(path, "@useasp\nstruct Box; x; end\n" * branch * "\nBox(1)\n")
            scope = Module()
            Core.eval(scope, :(using AspectWeaver))
            setupasp(Aspect[]; scope, introductions = [intro])
            result = include_weaved(scope, path)
            @test (result.x, result.extra) == (1, 7)
        end
        write(path, "@useasp\nstruct Box; x; end\nif enabled; Box(x) = Box(x, 9); end\n")
        scope = Module()
        Core.eval(scope, :(using AspectWeaver))
        setupasp(Aspect[]; scope, introductions = [intro])
        @test_throws LoadError include_weaved(scope, path)
        @test !isdefined(scope, :Box)
    end
end

@testset "Introduction copies preserve embedded modules" begin
    source = quote
        struct Box
            value::Module
            Box() = new($(QuoteNode(Base)))
        end
        Box().value
    end
    intro = Introduction(PC(:struct; pattern = :Box), _ -> :(probe(::Box) = 1))
    @test Core.eval(Module(), weave(source, Aspect[])) === Base
    @test Core.eval(Module(), weave(source, Aspect[]; introductions = [intro])) === Base
end

@testset "Introduction generator copies retain aliasing without mutating input" begin
    shared = Any[Base, Expr(:call, :identity, 1)]
    embedded = Dict(:left => shared, :right => shared)
    source = quote
        struct CopiedBox
            payload
            CopiedBox() = new($embedded)
        end
        CopiedBox().payload
    end
    seen = Ref(false)
    intro = Introduction(
        PC(:struct; pattern = :CopiedBox),
        target -> begin
            function visit(x)
                if x isa Dict
                    @test x[:left] === x[:right]
                    @test x[:left] !== shared
                    @test first(x[:left]) === Base
                    x[:left][2].args[end] = 99
                    seen[] = true
                elseif x isa Expr
                    foreach(visit, x.args)
                end
            end
            visit(target.originalstruct)
            :(probe(::CopiedBox) = 1)
        end
    )
    woven = weave(source, Aspect[]; introductions = [intro])
    @test seen[]
    @test shared[2].args[end] == 1
    value = Core.eval(Module(), woven)
    @test value[:left] === value[:right]
    @test value[:left][2].args[end] == 1
    @test first(value[:left]) === Base
end

@testset "Unknown callable receivers unwrap local UnionAll syntax" begin
    W = AspectWeaver.Weaving
    intro =
        Introduction(PC(:struct; pattern = :Box), _ -> :((self::Box)(x::Int) = :introduced))
    method = :((self::(Box{T} where T))(x::Int) = :source)
    @test W.introduction_function_name(method) == (:callable, (:Box,))
    @test W.introduction_function_name(
        :((self::((Box{T, S} where S) where T))(x::Int) = x)
    ) == (:callable, (:Box,))
    for method in (
        :((self::(T where T))(x::Int) = x),
        :((self::(Box{T} where {T, Box}))(x::Int) = x),
        :((self::(Type{Box{T}} where T))(x::Int) = x)
    )
        @test isnothing(W.introduction_function_name(method))
    end
    for method in (method, :((self::(Box{T} where T <: Number))(x::Int) = :source))
        source = Expr(:block, :(struct Box{T} end), method)
        @test occursin(
            "cannot be checked",
            something(type_introduction_error(source, [intro]), "")
        )
    end
end

@testset "Introduced member attributes are normalized without copying payloads" begin
    W = AspectWeaver.Weaving
    for macro_name in
        (Symbol("@attr"), :(AspectWeaver.var"@attr"), GlobalRef(W, Symbol("@attr")))
        sink = Symbol[]
        payload = Ref(0)
        tagged = Expr(
            :macrocall,
            macro_name,
            LineNumberNode(1),
            :tracked,
            :(identity((b.value, $payload)))
        )
        member = Expr(:(=), :(probe(b::Box)), tagged)
        original = W.copy_introduction_syntax(member)
        intro = Introduction(PC(:struct; pattern = :Box), _ -> member)
        advice = @AdviceBefore(_ -> :(() -> push!($sink, :tracked)))
        pc = PC(:call_function; pattern = :identity) & Tagged(:tracked)
        source = quote
            struct Box
                value::Int
            end
            probe(Box(3))
        end
        output = weave(source, [Aspect(pc, advice)]; introductions = [intro])
        result = Core.eval(Module(gensym(:IntroducedAttribute)), output)
        @test result[1] == 3
        @test result[2] === payload
        @test sink == [:tracked]
        @test member == original
        quoted = Expr(:quote, tagged)
        @test W.introduction_member_syntax(quoted) == quoted
    end
end

@testset "Collision tables keep names and signature-only first declarations" begin
    W = AspectWeaver.Weaving
    context = W.IntroductionCollisionContext()
    definition = :(
        probe(b::Box, x::T = one(T); option = 1)::Int where {T <: Real} = begin
            $(Expr(:block, [:(identity($i)) for i = 1:1000]...))
            1
        end
    )
    keys = W.introduction_signature(definition).keys
    record = W.introduction_signature_record(definition)
    for key in keys
        W.record_introduction_key!(context.generated, (), key, record)
        conflict = W.introduction_conflict(context.generated, (), key)
        @test conflict.declaration === record
        @test conflict.declaration.args[2] === nothing
        @test W.introduction_arity_parts(conflict.declaration, conflict.arity) ==
              W.introduction_arity_parts(definition, conflict.arity)
    end
    @test length(context.generated.names) == 1
    @test all(value -> value === record, values(first(context.generated.declarations)))
    @test Base.summarysize(record) < Base.summarysize(definition) ÷ 10
    replacement = :(probe(b::Box, x::T = zero(T); option = 2)::Int where {T <: Real} = 2)
    for key in keys
        W.record_introduction_key!(context.generated, (), key, replacement)
        @test W.introduction_conflict(context.generated, (), key).declaration === record
    end
    unknown = :(probe(x::Int, ys::Vararg{Int, N}) where N = x)
    @test_throws ArgumentError W.record_unknown_function!(context, unknown, ())
    W.record_unknown_function!(context, unknown, ((:M, 1),))
    @test (((:M, 1),), (:probe,)) in context.unknown_functions
    W.record_unknown_function!(
        context,
        :(other(x::Int, ys::Vararg{Int, N}) where N = x),
        ()
    )
    @test ((), (:other,)) in context.unknown_functions
end

@testset "Automatic constructor signature-only generation preserves keys" begin
    W = AspectWeaver.Weaving
    introduced = [IntroducedField(:(tag::Int = 0))]
    cases = (
        (:Cell, Any[]),
        (:Cell, Any[:x, :y]),
        (:Cell, Any[:(x::Int), :(y::Any)]),
        (:Cell, Any[:(Cell::Int), :_, :__]),
        (:(Cell{T}), Any[:(x::T)]),
        (:(Cell{T, S <: T}), Any[:(T::S), :(Cell::T)]),
        (:(Cell{T >: Int}), Any[:(x::T)]),
        (:(Cell{T, S}), Any[:(x::T)]),
        (:(Cell{T} <: AbstractVector{T}), Any[:(x::Vector{T})])
    )
    for (head, fields) in cases, kwdef in (false, true)
        full = W.introduction_arity_constructors(head, fields, introduced; kwdef)
        keys = W.introduction_arity_constructors(
            head,
            fields,
            introduced;
            kwdef,
            definitions = false
        )
        @test length(keys) == length(full)
        @test all(ex -> ex.args[2] == Expr(:block), keys)
        key(ex) = W.introduction_signature(W.arity_constructor_method(ex)).keys
        @test key.(keys) == key.(full)
    end
end

@testset "Automatic error keys overlap without temporary tables" begin
    W = AspectWeaver.Weaving
    definitions = [
        :(Cell() = 0),
        :(Cell(x) = x),
        :(Cell(x::Int) = x),
        :(Cell(xs...) = xs),
        :(Cell(xs::T...) where T = xs),
        :(Cell(x::Int, xs::T...) where T = xs),
        :(Cell{T}(xs::T...) where T = xs),
        :(Cell(x::T, xs::S...) where {T, S <: T} = xs),
        :(Other(x) = x),
        :(Cell(x::Vararg{Int, 2}) = x)
    ]
    keys = vcat([W.introduction_signature(ex).keys for ex in definitions]...)
    for recorded in keys, query in keys
        table = W.IntroductionKeyTable()
        W.record_introduction_key!(table, (), recorded)
        expected = !isnothing(W.introduction_conflict(table, (), query))
        @test W.introduction_keys_overlap(recorded, W.introduction_key_forms(query)) ==
              expected
    end
end

@testset "Constructor bound shortcuts require an earlier unshadowed parameter" begin
    W = AspectWeaver.Weaving
    field = IntroducedField(:(tag = 0))
    for (params, k, direct) in (
        ((:P1, :(P2 <: P1)), 2, true),
        ((:P1, :(P2 >: P1)), 2, true),
        ((:(P1 <: P2), :P2), 1, false),
        ((:(P1 <: P1),), 1, false),
        ((:P1, :(P2 <: Real)), 2, false),
        ((:P1, :(P2 <: Vector{P1})), 2, false),
        ((:P1, :(P1 <: P1)), 2, false),
        ((:Chain, :(P2 <: Chain)), 2, false)
    )
        head = Expr(:curly, :Chain, params...)
        saved = deepcopy(head)
        definitions =
            W.introduction_arity_constructors(head, [:(value::Any)], [field]; kwdef = false)
        signature = first(definitions).definition.args[1].args[1]
        resolved = signature.args[2].args[2:end]
        bound = resolved[k].args[2]
        @test (bound isa Symbol) == direct
        if direct
            @test bound === params[k].args[2]
        else
            @test Meta.isexpr(bound, :call)
            @test bound.args[1] == GlobalRef(Core, :getfield)
        end
        keys = W.introduction_arity_constructors(
            head,
            [:(value::Any)],
            [field];
            kwdef = false,
            definitions = false
        )
        @test first(keys) isa Expr
        @test first(keys).args[2] == Expr(:block)
        @test head == saved
    end
    intro = Introduction(PC(:struct; pattern = :Chain), _ -> [field])
    for n in (4, 16)
        head = Expr(
            :curly,
            :Chain,
            :P1,
            (Expr(:(<:), Symbol(:P, i), Symbol(:P, i - 1)) for i = 2:n)...
        )
        source =
            Expr(:struct, false, head, Expr(:block, Expr(:(::), :value, Symbol(:P, n))))
        code =
            Expr(:toplevel, source, Expr(:call, Expr(:curly, :Chain, fill(Int, n)...), 7))
        native = Core.eval(Module(gensym(:NativeBoundChain)), code)
        woven = type_introduction_eval(code, [intro])
        @test Tuple(typeof(woven).parameters) == Tuple(typeof(native).parameters)
        @test woven.value == native.value == 7
        @test woven.tag == 0
    end
end

@testset "Unmatched single-object introductions return the source without analysis" begin
    W = AspectWeaver.Weaving
    statements(code) = W.top_statements(code; value = true)
    unused = _ -> error("the generator must not run")
    code = quote
        struct Alpha
            x::Int
        end
        mutable struct Beta
            y::Int
        end
        marker = :(struct Quoted end)
        g(a::Alpha) = 1
        g(a::Alpha) = 2
    end
    original = statements(deepcopy(code))
    for pc in (
        @PointcutStruct(:Missing),
        @PointcutStruct("Missing"),
        @PointcutStruct(:Alpha, true),
        @PointcutStruct(:Beta),
        @PointcutStruct(:Quoted)
    )
        @test W.introduce(original, [Introduction(pc, unused)]) === original
    end
    composite = Introduction(PC(:struct) & NamePrefix("Missing"), unused)
    @test W.introduce(
        original,
        [Introduction(@PointcutStruct(:Missing), unused), composite]
    ) === original
    # A collision context records the source for later statements.
    context = W.IntroductionCollisionContext()
    W.introduce(
        original,
        [Introduction(@PointcutStruct(:Missing), unused)];
        collision_context = context
    )
    @test !isempty(context.source.declared)
    # A selected struct in unsupported syntax still reaches its error.
    nested = statements(quote
        function wrapper()
            struct Alpha end
        end
    end)
    @test_throws "nested in unsupported syntax" W.introduce(
        nested,
        [Introduction(@PointcutStruct(:Alpha), unused)]
    )
    # One match keeps the output and the collision checks of the full path.
    seen = Ref(0)
    added = Introduction(
        @PointcutStruct(:Alpha),
        target -> (seen[] += 1; :(tag(a::$(target.name)) = 7))
    )
    @test W.introduce(
        original,
        [added, Introduction(@PointcutStruct(:Missing), unused)]
    ) !== original
    @test seen[] == 1
    @test_throws "collides" W.introduce(
        original,
        [Introduction(@PointcutStruct(:Alpha), _ -> :(g(a::Alpha) = 3))]
    )
end

@testset "Type receiver constructors see through a where binder named Type" begin
    W = AspectWeaver.Weaving
    for receiver in (:(Core.Type), :(Base.Type))
        method = :((::$receiver{Box})(x::Type) where {Type <: Real} = Box(Int(x), 0))
        constructor = W.introduction_type_call_constructor(method)
        @test !isnothing(constructor)
        @test W.introduction_constructor_callee(constructor) == :Box
        source = Expr(:block, :(struct Box
            x::Int
            y::Int
        end), method)
        renamed = Introduction(
            @PointcutStruct(:Box),
            _ -> :(Box(x::T) where {T <: Real} = Box(Int(x), 1))
        )
        @test_throws "collides with supported source signature" weave(
            source,
            Aspect[];
            introductions = [renamed]
        )
        same = Introduction(
            @PointcutStruct(:Box),
            _ -> :(Box(x::Type) where {Type <: Real} = Box(Int(x), 1))
        )
        @test_throws "collides with supported source signature" weave(
            source,
            Aspect[];
            introductions = [same]
        )
        other = Introduction(@PointcutStruct(:Box), _ -> :(Box(x::String) = Box(0, 1)))
        @test weave(source, Aspect[]; introductions = [other]) isa Expr
    end
    # A plain `Type` that the binder really shadows is not the builtin.
    shadowed = :((::Type{Box})(x) where {Type} = x)
    @test isnothing(W.introduction_type_call_constructor(shadowed))
    # A binder named like the constructed type still shadows it.
    @test isnothing(
        W.introduction_type_call_constructor(:((::Core.Type{Box})(x) where {Box} = x))
    )
    @test !isnothing(
        W.introduction_type_call_constructor(:((::Core.Type{Box})(x) where {T} = x))
    )
end

@testset "Bare new reads the constructor receiver, not a shadowing local" begin
    tag = Introduction(PC(:struct; pattern = :Cell), _ -> IntroducedField(:(extra = 0)))
    single = quote
        struct Cell{T}
            value::T
            function Cell{T}(x) where {T}
                let T = Int
                    new(x)
                end
            end
        end
        c = Cell{Float64}(1.5)
        (c.value, typeof(c.value), c.extra)
    end
    @test type_introduction_eval(single, [tag]) == (1.5, Float64, 0)
    # An explicit `new{T}` evaluates `T` where it is written, as natively.
    explicit = quote
        struct Cell{T}
            value::T
            function Cell{T}(x) where {T}
                let T = Int
                    new{T}(x)
                end
            end
        end
        c = Cell{Float64}(2.0)
        (typeof(c).parameters[1], c.extra)
    end
    @test type_introduction_eval(explicit, [tag]) == (Int, 0)
    # Several parameters, nested lets and several `new`, with conversions in order.
    several = quote
        const log = Symbol[]
        struct Conv
            name::Symbol
        end
        Base.convert(::Type{Float64}, c::Conv) = (push!(log, c.name); 1.0)
        struct Cell{A, B}
            a::A
            b::B
            function Cell{A, B}(first, second, flag) where {A, B}
                let A = Int
                    let B = Int
                        flag ? new(first, second) : new(second, first)
                    end
                end
            end
        end
        one = Cell{Float64, Float64}(Conv(:a), Conv(:b), true)
        two = Cell{Float64, Float64}(Conv(:c), Conv(:d), false)
        (one.a, one.b, one.extra, two.a, two.extra, log)
    end
    @test type_introduction_eval(several, [tag]) == (1.0, 1.0, 0, 1.0, 0, [:a, :b, :d, :c])
    # A non-parametric constructor and a shadowed type name keep their behaviour.
    plain = quote
        struct Cell
            value::Int
            Cell(x) =
                let Cell = 1
                    new(x)
                end
        end
        (Cell(3).value, Cell(3).extra)
    end
    @test type_introduction_eval(plain, [tag]) == (3, 0)
end

@testset "Literal elseif conditions decide conditional constructor availability" begin
    field = Introduction(PC(:struct; pattern = :Box), _ -> IntroducedField(:(extra = 7)))
    run(body) = type_introduction_eval(quote
        struct Box
            value
        end
        $body
        (Box(1).value, Box(1).extra)
    end, [field])
    dead = :(Box(value) = error("this branch never executes"))
    # A parsed `elseif` wraps its condition in a block with a line node.
    @test run(Meta.parse("""
    if false
        nothing
    elseif false
        Box(value) = error("dead")
    end
    """)) == (1, 7)
    @test run(Meta.parse("""
    if false
        nothing
    elseif false
        Box(value) = error("dead")
    elseif false
        Box(value) = error("dead")
    else
        nothing
    end
    """)) == (1, 7)
    # Without a line node the block is the same literal.
    @test run(Expr(:if, false, nothing, Expr(:elseif, Expr(:block, false), dead))) == (1, 7)
    # A taken `elseif true` defines its constructor; the later branches are dead.
    @test type_introduction_eval(Meta.parse("""
                                 begin
                                     struct Box
                                         value
                                     end
                                     if false
                                         nothing
                                     elseif true
                                         Box(value) = new_box(value)
                                     else
                                         Box(value) = error("dead")
                                     end
                                     new_box(value) = Box(value, 3)
                                     (Box(1).value, Box(1).extra)
                                 end
                                 """), [field]) == (1, 3)
    # Other conditions, also inside a block, are not evaluated and stay conservative.
    for condition in
        (:unknown, Expr(:block, :(push!(log, 1)), false), Expr(:block, true, false))
        conditional = Expr(:if, false, nothing, Expr(:elseif, condition, dead))
        source = quote
            struct Box
                value
            end
            $conditional
        end
        @test_throws "conditionally defined" weave(
            source,
            Aspect[];
            introductions = [field]
        )
    end
    @test run(Meta.parse("""
    @static if false
        nothing
    elseif false
        Box(value) = error("dead")
    end
    """)) == (1, 7)
end

@testset "Field defaults are normalized as introduced members are" begin
    W = AspectWeaver.Weaving
    plain() = quote
        struct Box
            x
        end
        Box(2).extra
    end
    inner() = quote
        struct Box
            x
            Box(x) = new(x)
        end
        Box(2).extra
    end
    for macro_name in
        (Symbol("@attr"), :(AspectWeaver.var"@attr"), GlobalRef(W, Symbol("@attr")))
        tagged = Expr(:macrocall, macro_name, LineNumberNode(1), :tracked, :(identity(1)))
        field = IntroducedField(Expr(:(=), :extra, tagged))
        saved = W.copy_introduction_syntax(field.expr)
        intro = Introduction(PC(:struct; pattern = :Box), _ -> field)
        pc = PC(:call_function; pattern = :identity) & Tagged(:tracked)
        for source in (plain(), inner())
            seen = Symbol[]
            advice = @AdviceBefore(_ -> :(() -> push!($seen, :tracked)))
            output = weave(source, [Aspect(pc, advice)]; introductions = [intro])
            @test Core.eval(Module(gensym(:DefaultAttribute)), output) == 1
            @test seen == [:tracked]
            untagged = Symbol[]
            advice = @AdviceBefore(_ -> :(() -> push!($untagged, :any)))
            output = weave(
                source,
                [Aspect(PC(:call_function; pattern = :identity), advice)];
                introductions = [intro]
            )
            @test Core.eval(Module(gensym(:DefaultAttribute)), output) == 1
            @test untagged == [:any]
        end
        @test field.expr == saved
    end
    # Embedded objects stay the same objects and quoted data keeps its syntax.
    payload = Ref(0)
    quoted = :(@attr tracked identity(1))
    kept = IntroducedField(Expr(:(=), :extra, :(($payload, $(Expr(:quote, quoted))))))
    intro = Introduction(PC(:struct; pattern = :Box), _ -> kept)
    result = type_introduction_eval(plain(), [intro])
    @test result[1] === payload
    @test result[2] == quoted
    # A default inside `Base.@kwdef` needs no `@attr` binding in the target module.
    keyworded = quote
        Base.@kwdef struct Box
            x
        end
        (Box(2).extra, Box(x = 2).extra)
    end
    attribute = IntroducedField(:(extra = @attr tracked identity(1)))
    @test type_introduction_eval(
        keyworded,
        [Introduction(PC(:struct; pattern = :Box), _ -> attribute)]
    ) == (1, 1)
    # The body of a function in a default is selected as in source.
    handler = quote
        struct Box
            x
        end
        Box(2).handler(3)
    end
    for body in (:(identity(z)), Expr(:block, :(identity(z))))
        for closure in (Expr(:(->), :z, body), Expr(:function, Expr(:tuple, :z), body))
            field = IntroducedField(Expr(:(=), :handler, closure))
            preview = preview_weave(
                handler,
                [Aspect(PC(:call_function; pattern = :identity), @AdviceNothing())];
                introductions = [Introduction(PC(:struct; pattern = :Box), _ -> field)]
            )
            @test length(only(preview.selections).occurrences) == 1
        end
    end
end

@testset "Independent parameter bounds are read without applying earlier parameters" begin
    tag = Introduction(PC(:struct; pattern = :Many), _ -> IntroducedField(:(extra = 0)))
    many(n, parameter) = Expr(
        :struct,
        false,
        Expr(:curly, :Many, (parameter(i) for i = 1:n)...),
        Expr(:block, Expr(:(::), :value, Symbol(:P, n)))
    )
    size(n, parameter) = length(
        string(weave(Expr(:toplevel, many(n, parameter)), Aspect[]; introductions = [tag]))
    )
    upper(i) = Expr(:(<:), Symbol(:P, i), :Real)
    lower(i) = Expr(:(>:), Symbol(:P, i), :Int)
    # Doubling gives about 1.9 times the text when linear, and 2.5 with quadratic prefixes.
    for parameter in (upper, lower)
        @test size(32, parameter) < 2.25 * size(16, parameter)
    end
    # Dispatch and bounds match the native struct.
    cases = (
        (
            :(Many{A <: Real, B <: AbstractString, C <: Number}),
            [:(value::C)],
            :(Many{Int, String, Float64}(1.5))
        ),
        (
            :(Many{A >: Int, B >: String, C <: Number}),
            [:(value::C)],
            :(Many{Any, Any, Float64}(1.5))
        ),
        (
            :(Many{A <: Real, B <: Vector{A}, C <: Number}),
            [:(value::C)],
            :(Many{Int, Vector{Int}, Float64}(1.5))
        ),
        (
            :(Many{A <: Real, B <: AbstractString}),
            [:(a::A), :(b::B)],
            :(Many{Int, String}(1, "a"))
        )
    )
    for (head, fields, call) in cases
        code = Expr(:toplevel, Expr(:struct, false, head, Expr(:block, fields...)), call)
        native = Core.eval(Module(gensym(:NativeBounds)), deepcopy(code))
        woven = type_introduction_eval(code, [tag])
        @test Tuple(typeof(woven).parameters) == Tuple(typeof(native).parameters)
        @test woven.extra == 0
    end
    # A bound with side effects is still evaluated only by the struct definition.
    counted = quote
        const evaluated = Ref(0)
        count_bound() = (evaluated[] += 1; Real)
        struct Many{A <: count_bound(), B <: AbstractString}
            value::B
        end
        Many{Int, String}("a")
        evaluated[]
    end
    native = Core.eval(Module(gensym(:NativeCount)), deepcopy(counted))
    @test type_introduction_eval(counted, [tag]) == native
end

@testset "Runtime literal includes join the collision checks of their module" begin
    mktempdir() do dir
        write(joinpath(dir, "mark.jl"), "mark(x::Cell) = 2\n")
        write(joinpath(dir, "make.jl"), "Cell(x::Int, y::Int) = Cell(x + y)\n")
        write(joinpath(dir, "outer.jl"), "inner = include(\"mark.jl\")\n")
        write(joinpath(dir, "fine.jl"), "other(x::Cell) = 2\n11\n")
        path(file) = repr(joinpath(dir, file))
        method = Introduction(@PointcutStruct(:Cell), _ -> :(mark(x::Cell) = 1))
        field =
            Introduction(@PointcutStruct(:Cell), _ -> IntroducedField(:(extra::Int = 0)))
        wrap(statement) = Meta.parseall("""
        module Example
        struct Cell
            x::Int
        end
        $statement
        end
        """)
        positions(file) = (
            "include($(path(file)))",
            "loaded = include($(path(file)))",
            "(loaded = include($(path(file))); loaded)",
            "function run_it() include($(path(file))) end",
            "let; include($(path(file))); end",
            "if unknown; include($(path(file))); end",
            "try; include($(path(file))); catch; end",
            "run_it = () -> include($(path(file)))"
        )
        for statement in positions("mark.jl")
            @test_throws "collides with supported source signature" weave(
                wrap(statement);
                dir,
                introductions = [method]
            )
        end
        for statement in positions("make.jl")
            @test_throws "which a source constructor replaces" weave(
                wrap(statement);
                dir,
                introductions = [field]
            )
        end
        # A nested runtime include in the child is checked too.
        @test_throws "collides with supported source signature" weave(
            wrap("loaded = include($(path("outer.jl")))");
            dir,
            introductions = [method]
        )
        # A literally dead branch never runs, and a module has its own collision space.
        for statement in (
            "loaded = if false; include($(path("mark.jl"))); else; 0; end",
            "module Other\nloaded = include($(path("mark.jl")))\nend"
        )
            @test weave(wrap(statement); dir, introductions = [method]) isa Expr
        end
        # An included child that does not collide keeps its value and global definitions.
        value = Core.eval(
            Module(gensym(:IncludedChild)),
            weave(
                Meta.parseall("""
                module Example
                struct Cell end
                loaded = include($(path("fine.jl")))
                answer = (loaded, other(Cell()), mark(Cell()))
                end
                Example.answer
                """);
                dir,
                introductions = [method]
            )
        )
        @test value == (11, 2, 1)
    end
end

@testset "Expression-based bracket syntax keeps its native container" begin
    literal = :(Vector{UInt8}[item(), rest()...])
    original = deepcopy(literal)
    index = AspectWeaver.Weaving.structure_index(literal)
    @test isempty(AspectWeaver.Weaving.selected_occurrences(index, "//ref"))
    @test length(AspectWeaver.Weaving.selected_occurrences(index, @PCCallFunc(:item))) == 1
    @test length(AspectWeaver.Weaving.selected_occurrences(index, @PCCallFunc(:rest))) == 1
    @test literal == original
    # A computed base is one reference without a name; `T{...}` keeps the container.
    computed = AspectWeaver.Weaving.structure_index(:(makebase()[item()]))
    @test isnothing(
        only(AspectWeaver.Weaving.selected_occurrences(computed, "//ref"))[2].name
    )
    @test length(
        AspectWeaver.Weaving.selected_occurrences(computed, "//ref/call[@name='makebase']")
    ) == 1
    for source in (
        "Vector{UInt8}[]",
        "Vector{UInt8}[UInt8[]]",
        "Vector{Int}[item() for i in xs]",
        "Int[item() item()]",
        "Int[item(); item()]"
    )
        ex = Meta.parse(source)
        indexed = AspectWeaver.Weaving.structure_index(ex)
        @test isempty(AspectWeaver.Weaving.selected_occurrences(indexed, "//ref"))
        expected = length(collect(eachmatch(r"item\(\)", source)))
        @test length(
            AspectWeaver.Weaving.selected_occurrences(indexed, @PCCallFunc(:item))
        ) == expected
    end
    # A Symbol is a surface name; it may denote either a type or an array at
    # runtime. No capitalization/type heuristic changes the existing contract.
    for name in (:T, :t, :A, :a)
        ex = Expr(:ref, name, 1)
        nodes = AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(ex),
            "//ref"
        )
        @test length(nodes) == 1
        @test only(nodes)[2].name == name
        @test only(nodes)[2].full_expr == ex
    end
    nested = AspectWeaver.Weaving.structure_index(:(Vector{Int}[a[item()]]))
    @test length(AspectWeaver.Weaving.selected_occurrences(nested, "//ref[@name='a']")) == 1
    @test length(AspectWeaver.Weaving.selected_occurrences(nested, @PCCallFunc(:item))) == 1

    fixture = (
        init = quote
            events = Any[]
            mark(tag, value) = (push!(events, tag); value)
            make_type() = (push!(events, :type); Vector{UInt8})
        end,
        body = quote
            function buffers()
                value = Vector{UInt8}[
                    mark(:first, UInt8[]),
                    mark(:splat, [UInt8[2], UInt8[3]])...
                ]
                nested = Vector{Vector{UInt8}}[value]
                computed = make_type()[mark(:item, UInt8[4])]
                computed_splat = make_type()[
                    mark(:splat_item, UInt8[8]),
                    mark(:splat_rest, [UInt8[9]])...
                ]
                (
                    value,
                    nested,
                    computed,
                    computed_splat,
                    UInt8[],
                    UInt8[mark(:int, 5)],
                    Int[mark(:cat1, 6) mark(:cat2, 7)],
                    Int[i for i = 1:2]
                )
            end
            buffers()
        end,
        observe = :(copy(events))
    )
    native = run_fixture(fixture)
    @test native.exception === nothing
    # Native no-splat indexing syntax evaluates the base first; typed splat
    # construction evaluates its elements before the type expression instead.
    @test native.observation == [
        :first,
        :splat,
        :type,
        :item,
        :splat_item,
        :splat_rest,
        :type,
        :int,
        :cat1,
        :cat2
    ]
    for strict in (true, false)
        generated = Ref(0)
        advice = @AdviceBefore(jp -> begin
            generated[] += 1
            @test jp.name == :buffers
            :(() -> push!(events, :advice))
        end)
        diagnostics = WeaveDiagnostic[]
        woven = run_fixture(
            fixture;
            transform = ex ->
                weave(ex, [Aspect(@PCExecFunc(:buffers), advice)]; strict, diagnostics)
        )
        @test woven.exception === nothing
        @test woven.value == native.value
        @test woven.observation == [:advice; native.observation]
        @test woven.input_unchanged
        @test generated[] == 1
        @test all(d -> d.kind != :unsupported, diagnostics)
        @test sum(d.applied_count for d in diagnostics) == 1
    end
    # Indexing a computed type constructs the same typed arrays in the same order.
    refs = @AdviceBeforeWithArgs(:mutable, jp -> :(refs -> push!(events, :refs)))
    woven = run_fixture(
        fixture;
        transform = ex -> weave(ex, [Aspect(@PointcutReference(nothing), refs)])
    )
    @test woven.exception === nothing
    @test woven.value == native.value
    @test filter(!=(:refs), woven.observation) == native.observation
    @test count(==(:refs), woven.observation) == 8 # two computed bases, six `UInt8[x]`
end

@testset "Sole varargs anonymous execution retains declarations" begin
    cases = (
        ("function(x...) x end", VAAny(:x), :((1, 2)), (1, 2)),
        ("function(x::T...) where T; sum(x); end", VAType(:T, :x), :((2, 3)), 5),
        ("function(x=2) x+1 end", AAny(:x; hasdefault = true), :(()), 3)
    )
    for (source, condition, args, expected) in cases
        definition = Meta.parse(source)
        index = AspectWeaver.Weaving.structure_index(definition)
        pc = @PCExecAnonFunc([condition])
        selected = AspectWeaver.Weaving.selected_occurrences(index, pc)
        @test length(selected) == 1
        node = only(selected)[2]
        @test node.name === nothing
        @test node.syntax == "anonymous-function"
        metadata = AspectWeaver.to_xml(node)
        variadic = occursin("...", source)
        @test metadata["argcount"] == "1"
        @test metadata["arg1_name"] == "x"
        @test metadata["arg1_variadic"] == string(variadic)
        @test metadata["arg1_default"] == string(condition.hasdefault)
        @test metadata["arg1_type"] == (condition.type === :T ? "s:T" : "")
        @test isempty(AspectWeaver.Weaving.selected_occurrences(index, @PCExecFunc(:x)))
        input = Expr(:block, Expr(:(=), :f, definition), Expr(:call, :f, args.args...))
        fixture = (init = :(events=Any[]), body = input, observe = :(copy(events)))
        native = run_fixture(fixture)
        @test native.exception === nothing
        @test native.value == expected
        for strict in (true, false), layout in (:typed, :mutable)
            generated = Ref(0)
            generator = jp -> begin
                generated[] += 1
                @test jp.name === nothing
                @test jp.original_full_expr == definition
                @test jp.original_arg_exprs == node.arg_exprs
                :(info -> push!(events, info.args[1]))
            end
            advice =
                layout == :typed ? @AdviceBeforeWithArgs(:typed, generator) :
                @AdviceBeforeWithArgs(:mutable, generator)
            woven = run_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(pc, advice)]; strict)
            )
            @test woven.exception === nothing
            @test woven.value == native.value
            @test woven.observation == [variadic ? Tuple(args.args) : 2]
            @test woven.input_unchanged
            @test generated[] == 1
        end
    end
    fixture = (
        init = :(events=Any[]),
        body = quote
            function assert_vector(fun)
                return function (x...)
                    val = fun(x...)
                    val isa AbstractVector || error("vector required")
                    return val
                end
            end
            callback = assert_vector((xs...) -> collect(xs))
            nested = function (x...)
                inner = function (y...)
                    sum(y)
                end
                inner(x...)
            end
            mapped = map([1, 2], [3, 4]) do xs...
                sum(xs)
            end
            (callback(1, 2), nested(3, 4), mapped)
        end,
        observe = :(copy(events))
    )
    native = run_fixture(fixture)
    @test native.exception === nothing
    @test native.value == ([1, 2], 7, [4, 6])
    for strict in (true, false),
        (pc, count, executions) in (
            (@PCExecFunc(:assert_vector), 1, 1),
            (@PCExecAnonFunc(), 3, 3),
            (@PCExecDoBlock([VAAny(:xs)]), 1, 2)
        )

        generated = Ref(0)
        advice = @AdviceBefore(jp -> begin
            generated[] += 1
            :(() -> push!(events, :execution))
        end)
        woven =
            run_fixture(fixture; transform = ex -> weave(ex, [Aspect(pc, advice)]; strict))
        @test woven.exception === nothing
        @test woven.value == native.value
        @test woven.observation == fill(:execution, executions)
        @test generated[] == count
    end
    # Preserve native version limits, including rejection of return-typed tuple
    # signatures at lowering on versions where the parser admits that syntax.
    source = "function(x...)::Int length(x) end"
    parsed = Meta.parse(source)
    fixture = (
        init = :(events=Any[]),
        body = Expr(:block, Expr(:(=), :f, parsed), :(f(1, 2))),
        observe = :(copy(events))
    )
    original = run_fixture(fixture)
    woven = run_fixture(
        fixture;
        transform = ex -> weave(
            ex,
            [Aspect(@PCExecAnonFunc(), @AdviceBefore(jp -> :(() -> nothing)))]
        )
    )
    @test original.exception !== nothing
    @test woven.exception_type === original.exception_type
end

@testset "Macro-valued assignment targets remain raw" begin
    raw = Meta.parse("@. @view(Id[idxs]) = scale * true")
    original = deepcopy(raw)
    index = AspectWeaver.Weaving.structure_index(raw)
    @test isempty(AspectWeaver.Weaving.selected_occurrences(index, "//assign"))
    @test length(AspectWeaver.Weaving.selected_occurrences(index, "//macrocall")) == 2
    @test length(AspectWeaver.Weaving.selected_occurrences(index, "//ref[@name='Id']")) == 1
    @test raw == original
    @test isempty(
        AspectWeaver.Weaving.selected_occurrences(
            AspectWeaver.Weaving.structure_index(Meta.parse("@view(Id[idxs]) = value")),
            "//assign"
        )
    )
    @test_throws ArgumentError AspectWeaver.Weaving.structure_index(Expr(:(=), 1, 2))
    fixture = (
        init = quote
            events = Any[]
            tag(tag, value) = (push!(events, tag); value)
        end,
        body = quote
            function identity_matrix(x::AbstractArray{T}, scale::T = T(1)) where T
                x_ = reshape(x, :)
                Id = x_ .* x_' .* false
                idxs = [1 + (i-1)*(length(x_)+1) for i = 1:length(x_)]
                @. @view(Id[idxs]) = scale * true
                return Id
            end
            identity_matrix(tag(:x, [2.0, 3.0]), tag(:scale, 4.0))
        end,
        observe = :(copy(events))
    )
    native = run_fixture(fixture)
    @test native.exception === nothing
    @test native.value == [4.0 0.0; 0.0 4.0]
    for strict in (true, false)
        generated = Ref(0)
        advice = @AdviceBefore(jp -> begin
            generated[] += 1
            :(() -> push!(events, :advice))
        end)
        woven = run_fixture(
            fixture;
            transform = ex ->
                weave(ex, [Aspect(@PCExecFunc(:identity_matrix), advice)]; strict)
        )
        @test woven.exception === nothing
        @test woven.value == native.value
        @test woven.observation == [:x, :scale, :advice]
        @test generated[] == 1
        @test woven.input_unchanged
        for inner in (@PCCallFunc(:*), @PCXPath("//ref[@name='Id']"))
            generated[] = 0
            @test_throws ArgumentError weave(
                fixture.body,
                [Aspect(@PCExecFunc(:identity_matrix), advice), Aspect(inner, advice)];
                strict
            )
            @test generated[] == 0
        end
        for pc in (@PCXPath("//ref[@name='Id']"), @PCAssign(:absent))
            result = compare_fixture(
                fixture;
                transform = ex -> weave(ex, [Aspect(pc, @AdviceNothing())]; strict)
            )
            @test result.transformed.exception === nothing
            @test result.transformed.input_unchanged
        end
    end
    # Shadowed macros must resolve in the evaluation module. Analysis does not
    # invoke them or replace the raw surface spelling with Base's implementation.
    shadow = (
        init = quote
            events = Any[]
            macro __dot__(ex)
                :(push!(events, :shadow_dot))
            end
            macro view(ex)
                error("shadow view must not expand")
            end
        end,
        body = quote
            function shadowed()
                @. @view(Id[idxs]) = scale * true
                :ok
            end
            shadowed()
        end,
        observe = :(copy(events))
    )
    compared = compare_fixture(
        shadow;
        transform = ex -> weave(
            ex,
            [Aspect(@PCExecFunc(:shadowed), @AdviceBefore(jp -> :(() -> nothing)))]
        )
    )
    @test compared.transformed.exception === nothing
    @test compared.transformed.value == :ok
    @test compared.transformed.observation == [:shadow_dot]
end
